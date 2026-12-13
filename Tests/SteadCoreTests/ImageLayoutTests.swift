// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class ImageLayoutTests: XCTestCase {
    private var root: URL!
    private var layout: ImageLayout!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("stead-layout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        layout = ImageLayout(directory: root)
        try layout.prepare()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// SHA-256 нужен свой: без него digest'ы на Linux не проверить.
    func testSHA256KnownVectors() {
        XCTAssertEqual(SHA256.hex(of: Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hex(of: Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let long = String(repeating: "a", count: 1_000_000)
        XCTAssertEqual(SHA256.hex(of: Data(long.utf8)), "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    /// Файл и память дают один digest.
    func testSHA256OfFileMatchesData() throws {
        let data = Data((0..<5000).map { UInt8($0 % 253) })
        let file = root.appendingPathComponent("blob")
        try data.write(to: file)
        XCTAssertEqual(try SHA256.hex(ofFileAt: file), SHA256.hex(of: data))
    }

    private func descriptor(for data: Data, mediaType: String = "application/vnd.oci.image.layer.v1.tar+gzip") -> OCIDescriptor {
        OCIDescriptor(mediaType: mediaType, digest: "sha256:" + SHA256.hex(of: data), size: Int64(data.count))
    }

    private func image(_ reference: String, layers: [Data], config: Data = Data(#"{"os":"linux","architecture":"arm64"}"#.utf8)) throws -> StoredImage {
        let configDescriptor = descriptor(for: config, mediaType: "application/vnd.oci.image.config.v1+json")
        let layerDescriptors = layers.map { descriptor(for: $0) }
        let manifest = OCIManifest(config: configDescriptor, layers: layerDescriptors)
        let data = try JSONEncoder().encode(manifest)
        let manifestDescriptor = OCIDescriptor(
            mediaType: "application/vnd.oci.image.manifest.v1+json",
            digest: "sha256:" + SHA256.hex(of: data),
            size: Int64(data.count)
        )
        try layout.writeBlob(digest: configDescriptor.digest, data: config)
        for (data, descriptor) in zip(layers, layerDescriptors) {
            try layout.writeBlob(digest: descriptor.digest, data: data)
        }
        try layout.writeBlob(digest: manifestDescriptor.digest, data: data)
        let stored = StoredImage(
            reference: reference,
            digest: manifestDescriptor.digest,
            sizeBytes: manifest.totalSize,
            platform: "linux/arm64",
            downloadedAt: Date(),
            sourceRegistry: "registry-1.docker.io"
        )
        try layout.addImage(stored, manifest: manifestDescriptor)
        return stored
    }

    /// Блоб пишется один раз: одинаковый слой двух образов — один файл.
    func testSameBlobIsNotDuplicated() throws {
        let shared = Data("shared-layer".utf8)
        let one = try image("alpine:3.20", layers: [shared])
        let two = try image("busybox:1.36", layers: [shared])

        let digest = "sha256:" + SHA256.hex(of: shared)
        XCTAssertNotNil(layout.blobSize(digest))
        let files = try FileManager.default.contentsOfDirectory(atPath: layout.blobsDirectory.path)
        XCTAssertEqual(files.filter { $0 == digest.replacingOccurrences(of: "sha256:", with: "") }.count, 1)

        let images = try layout.images()
        XCTAssertEqual(images.map(\.reference).sorted(), ["alpine:3.20", "busybox:1.36"])
        XCTAssertEqual(images.first(where: { $0.reference == one.reference })?.digest, one.digest)
        XCTAssertEqual(images.first(where: { $0.reference == two.reference })?.digest, two.digest)
    }

    /// Удаление образа убирает дескриптор, но общий блоб остаётся.
    func testRemoveImageKeepsBlobUsedByAnother() throws {
        let shared = Data("shared".utf8)
        _ = try image("alpine:3.20", layers: [shared])
        _ = try image("busybox:1.36", layers: [shared])
        let digest = "sha256:" + SHA256.hex(of: shared)

        XCTAssertTrue(try layout.removeImage(reference: "alpine:3.20"))
        XCTAssertEqual(try layout.images().map(\.reference), ["busybox:1.36"])
        XCTAssertNotNil(layout.blobSize(digest), "блоб нужен второму образу")

        XCTAssertTrue(try layout.removeImage(reference: "busybox:1.36"))
        XCTAssertNil(layout.blobSize(digest), "последний образ ушёл — блоб тоже")
        XCTAssertTrue(try layout.images().isEmpty)
    }

    /// Обрезанный `index.json` — ошибка, а не «образов нет»: иначе UI соврёт
    /// про потерю уже скачанного.
    func testCorruptIndexThrows() throws {
        _ = try image("alpine:3.20", layers: [Data("x".utf8)])
        XCTAssertFalse(try layout.images().isEmpty)

        let data = try Data(contentsOf: layout.indexURL)
        try data.prefix(10).write(to: layout.indexURL)

        XCTAssertThrowsError(try layout.images()) { error in
            guard case ImageLayoutError.corruptIndex = error else {
                return XCTFail("ожидали corruptIndex, получили \(error)")
            }
        }
    }

    /// Запись индекса не теряет ранее скачанные образы: tmp + rename.
    func testAddingSecondImageKeepsFirst() throws {
        _ = try image("alpine:3.20", layers: [Data("a".utf8)])
        _ = try image("nginx:alpine", layers: [Data("b".utf8)])
        let images = try layout.images()
        XCTAssertEqual(images.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: layout.catalogURL.path))
    }

    /// После убийства процесса `.part`-файлы никому не нужны.
    func testCleanupTemporaryFiles() throws {
        let file = layout.temporaryFileURL(for: "sha256:" + String(repeating: "a", count: 64))
        try Data("half".utf8).write(to: file)
        layout.cleanupTemporaryFiles()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// Пустое хранилище — пустой список, а не ошибка.
    func testEmptyStoreIsNotAnError() throws {
        XCTAssertEqual(try layout.images().count, 0)
    }
}

final class ImageCatalogTests: XCTestCase {
    private func stored(_ reference: String, size: Int64 = 100, digest: String = "sha256:aaa") -> StoredImage {
        StoredImage(reference: reference, digest: digest, sizeBytes: size, platform: "linux/arm64", sourceRegistry: "registry-1.docker.io")
    }

    /// Образ, скачанный на iPhone, виден без движка.
    func testStoredImageVisibleWithoutEngine() {
        let entries = ImageCatalog.merge(stored: [stored("alpine:3.20")], engine: [])
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].origin, .iphoneStore)
        XCTAssertTrue(entries[0].id.hasPrefix("store-"))
        XCTAssertFalse(entries[0].inEngine)
    }

    /// Тот же образ в движке и в хранилище — одна строка, оба источника.
    func testSameImageInBothIsOneRow() {
        let engine = [ImageSummary(id: "sha256:engine", repoTags: ["alpine:3.20"], sizeBytes: 120)]
        let entries = ImageCatalog.merge(stored: [stored("alpine:3.20", size: 100)], engine: engine)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].origin, .both)
        XCTAssertEqual(entries[0].id, "sha256:engine")
        XCTAssertEqual(entries[0].sizeBytes, 120)
    }

    /// Пустое хранилище и пустой движок — пустой список, без ошибки.
    func testEmptyListsGiveEmptyCatalog() {
        XCTAssertTrue(ImageCatalog.merge(stored: [], engine: []).isEmpty)
    }

    /// Образ только из движка остаётся строкой движка.
    func testEngineOnlyImageStaysEngine() {
        let engine = [ImageSummary(id: "sha256:builder", repoTags: ["myapp:dev"], sizeBytes: 42)]
        let entries = ImageCatalog.merge(stored: [], engine: engine)
        XCTAssertEqual(entries[0].origin, .engine)
        XCTAssertFalse(entries[0].inStore)
    }
}
