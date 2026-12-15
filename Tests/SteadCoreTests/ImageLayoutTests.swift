// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// `Store/oci`: блобы по digest, атомарный индекс, удаление без потери общих
/// слоёв. Тесты идут на Linux: каталог — обычная папка, сети нет.
final class ImageLayoutTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-layout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeLayout() -> ImageLayout {
        ImageLayout(root: root)
    }

    func testBlobIsWrittenAndRead() throws {
        let layout = makeLayout()
        let data = Data("hello".utf8)
        let digest = try layout.storeBlob(data)

        // Известная сумма: заодно проверяет свой SHA-256, без которого чистота
        // скачанного слоя ничего не доказывает.
        XCTAssertEqual(digest, "sha256:2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
        XCTAssertTrue(layout.hasBlob(digest))
        XCTAssertEqual(try layout.blob(digest), data)
        XCTAssertEqual(layout.blobSize(digest), Int64(data.count))

        // И то же самое через файл: так блоб попадает на место после скачивания.
        let other = Data(repeating: 0x42, count: 1024)
        let otherDigest = SHA256.digest(of: other)
        let temporary = try layout.makeTemporaryFile()
        try other.write(to: temporary)
        try layout.adopt(fileAt: temporary, digest: otherDigest)
        XCTAssertEqual(try layout.blob(otherDigest), other)
    }

    func testSameDigestDoesNotDuplicateFile() throws {
        let layout = makeLayout()
        let data = Data(repeating: 7, count: 4096)

        try layout.storeBlob(data)
        try layout.storeBlob(data)

        let files = try FileManager.default.contentsOfDirectory(atPath: layout.blobDirectory.path)
        XCTAssertEqual(files.count, 1)
    }

    func testMismatchedDigestIsRejected() throws {
        let layout = makeLayout()
        let expected = "sha256:" + String(repeating: "0", count: 64)
        XCTAssertThrowsError(try layout.storeBlob(Data("x".utf8), expecting: expected)) { error in
            guard case ImageLayoutError.digestMismatch = error else {
                return XCTFail("ожидали digestMismatch, получили \(error)")
            }
        }
        XCTAssertFalse(layout.hasBlob(expected))
    }

    func testLayoutErrorsAreCatalogMessages() {
        let mismatch = ImageLayoutError.digestMismatch(expected: "sha256:a", actual: "sha256:b")
        XCTAssertEqual(mismatch.message.key, "image.layout.error.digest.mismatch")
        XCTAssertEqual(mismatch.message.placeholders, ["sha256:a", "sha256:b"])

        let corrupted = ImageLayoutError.indexCorrupted(.text("image.layout.error.index.empty"))
        let catalog = StringsCatalog.bundled()
        XCTAssertEqual(
            corrupted.message.text(using: catalog, language: "ru"),
            "index.json испорчен (файл пуст); скачанные блобы на месте, чинить нужно индекс"
        )
        XCTAssertEqual(
            corrupted.message.text(using: catalog, language: "en"),
            "index.json is corrupted (the file is empty); the downloaded blobs are intact; the index needs fixing"
        )
    }

    /// Главная страховка от сбоя на телефоне: испорченный `index.json` не
    /// стирает скачанные блобы и не перезаписывается «с нуля».
    func testCorruptedIndexKeepsDownloadedBlobs() throws {
        let layout = makeLayout()
        let layer = Data(repeating: 3, count: 256)
        let layerDigest = try layout.storeBlob(layer)
        let manifest = Self.manifestJSON(
            config: (digest: try layout.storeBlob(Self.configJSON(architecture: "arm64")), size: 40),
            layers: [(digest: layerDigest, size: 256)]
        )
        let manifestDigest = try layout.storeBlob(manifest)
        try layout.addImage(Self.descriptor(reference: "nginx:alpine", digest: manifestDigest, size: Int64(manifest.count)))

        // Индекс обрезали — как будто приложение убили посреди записи.
        let broken = Data(#"{"schemaVersion":2,"manifests":["#.utf8)
        try broken.write(to: layout.indexURL)

        XCTAssertThrowsError(try layout.images()) { error in
            guard case ImageLayoutError.indexCorrupted = error else {
                return XCTFail("ожидали indexCorrupted, получили \(error)")
            }
        }
        // Данные целы: слой на месте, файл индекса не переписан.
        XCTAssertTrue(layout.hasBlob(layerDigest))
        XCTAssertTrue(layout.hasBlob(manifestDigest))
        XCTAssertEqual(try Data(contentsOf: layout.indexURL), broken)

        // Новая запись поверх битого индекса запрещена: иначе прежние образы
        // исчезли бы из списка молча.
        XCTAssertThrowsError(
            try layout.addImage(Self.descriptor(reference: "redis:7", digest: manifestDigest, size: Int64(manifest.count)))
        )
        XCTAssertEqual(try Data(contentsOf: layout.indexURL), broken)
    }

    func testRemovingImageKeepsSharedBlob() throws {
        let layout = makeLayout()
        let shared = Data(repeating: 1, count: 128)
        let sharedDigest = try layout.storeBlob(shared)
        let configA = try layout.storeBlob(Self.configJSON(architecture: "arm64"))
        let configB = try layout.storeBlob(Self.configJSON(architecture: "arm64", extra: "b"))
        let layerA = try layout.storeBlob(Data(repeating: 2, count: 64))
        let layerB = try layout.storeBlob(Data(repeating: 3, count: 64))

        let manifestA = Self.manifestJSON(config: (configA, 40), layers: [(sharedDigest, 128), (layerA, 64)])
        let manifestB = Self.manifestJSON(config: (configB, 48), layers: [(sharedDigest, 128), (layerB, 64)])
        let digestA = try layout.storeBlob(manifestA)
        let digestB = try layout.storeBlob(manifestB)
        try layout.addImage(Self.descriptor(reference: "app:a", digest: digestA, size: Int64(manifestA.count)))
        try layout.addImage(Self.descriptor(reference: "app:b", digest: digestB, size: Int64(manifestB.count)))

        try layout.removeImage(reference: "app:a")

        XCTAssertNil(try layout.image(reference: "app:a"))
        XCTAssertNotNil(try layout.image(reference: "app:b"))
        // Общий слой остался — он нужен второму образу.
        XCTAssertTrue(layout.hasBlob(sharedDigest))
        XCTAssertTrue(layout.hasBlob(layerB))
        // А слой и манифест удалённого образа — нет.
        XCTAssertFalse(layout.hasBlob(layerA))
        XCTAssertFalse(layout.hasBlob(digestA))
    }

    func testIndexIsWrittenAtomically() throws {
        let layout = makeLayout()
        let config = try layout.storeBlob(Self.configJSON(architecture: "arm64"))
        let manifest = Self.manifestJSON(config: (config, 40), layers: [])
        let digest = try layout.storeBlob(manifest)

        try layout.addImage(Self.descriptor(reference: "nginx:alpine", digest: digest, size: Int64(manifest.count)))

        // Временных файлов от записи индекса не осталось, а сам индекс читается.
        let temporary = try FileManager.default.contentsOfDirectory(atPath: layout.temporaryDirectory.path)
        XCTAssertTrue(temporary.isEmpty, "в tmp остались \(temporary)")
        XCTAssertEqual(try layout.images().count, 1)
        XCTAssertEqual(try layout.images().first?.reference, "nginx:alpine")
        XCTAssertEqual(try layout.images().first?.platform?.text, "linux/arm64")
    }

    func testImageSizeCountsReachableBlobs() throws {
        let layout = makeLayout()
        let config = try layout.storeBlob(Self.configJSON(architecture: "arm64"))
        let layer = try layout.storeBlob(Data(repeating: 5, count: 1000))
        let manifest = Self.manifestJSON(config: (config, 40), layers: [(layer, 1000)])
        let digest = try layout.storeBlob(manifest)

        XCTAssertEqual(
            layout.imageSize(digest: digest),
            Int64(Self.configJSON(architecture: "arm64").count) + 1000 + Int64(manifest.count)
        )
    }

    func testTwoImagesWithSharedLayerStoreOneBlobFile() throws {
        let layout = makeLayout()
        let shared = Data(repeating: 9, count: 256)
        let sharedDigest = try layout.storeBlob(shared)
        let configA = try layout.storeBlob(Self.configJSON(architecture: "arm64"))
        let configB = try layout.storeBlob(Self.configJSON(architecture: "arm64", extra: "b"))
        let layerA = try layout.storeBlob(Data(repeating: 4, count: 128))
        let layerB = try layout.storeBlob(Data(repeating: 6, count: 128))
        let manifestA = Self.manifestJSON(config: (configA, 40), layers: [(sharedDigest, 256), (layerA, 128)])
        let manifestB = Self.manifestJSON(config: (configB, 48), layers: [(sharedDigest, 256), (layerB, 128)])
        let digestA = try layout.storeBlob(manifestA)
        let digestB = try layout.storeBlob(manifestB)
        try layout.addImage(Self.descriptor(reference: "app:a", digest: digestA, size: Int64(manifestA.count)))
        try layout.addImage(Self.descriptor(reference: "app:b", digest: digestB, size: Int64(manifestB.count)))

        // Два образа с общим слоем: в blobs/sha256 общий слой один файл, а
        // сумма размеров двух образов больше суммы файлов на его размер.
        let files = try FileManager.default.contentsOfDirectory(atPath: layout.blobDirectory.path)
        XCTAssertEqual(Set(files).count, 7)
        let sumImages = layout.imageSize(digest: digestA) + layout.imageSize(digest: digestB)
        let sumFiles = try files.map { name in
            Int64(try FileManager.default.attributesOfItem(
                atPath: layout.blobDirectory.appendingPathComponent(name).path
            )[.size] as? NSNumber ?? 0)
        }.reduce(0, +)
        XCTAssertEqual(sumImages - sumFiles, Int64(shared.count))

        // Блобы — канонический склад: список образов их не удаляет.
        let catalog = ImageCatalog(storeRoot: rootishStore(for: layout))
        _ = try catalog.load()
        XCTAssertTrue(layout.hasBlob(sharedDigest))
        XCTAssertTrue(layout.hasBlob(digestA))
        XCTAssertTrue(layout.hasBlob(digestB))
    }

    // MARK: - Образы на ro-диске (`t_9505747d`)

    /// Образ целиком лежит в OCI-раскладке шары → в очередь `docker load` не встаёт.
    func testSharedImageOnLayoutIsNotQueuedForDockerLoad() throws {
        let layout = makeLayout()
        try layout.prepare()
        let config = try layout.storeBlob(Self.configJSON(architecture: "arm64"))
        let layer = Data(repeating: 7, count: 512)
        let layerDigest = try layout.storeBlob(layer)
        let manifest = Self.manifestJSON(
            config: (config, 40),
            layers: [(layerDigest, Int64(layer.count))]
        )
        let digest = try layout.storeBlob(manifest)
        try layout.addImage(Self.descriptor(
            reference: "nginx:alpine",
            digest: digest,
            size: Int64(manifest.count)
        ))

        let shared = ImageImport.sharedKeys(in: layout)
        XCTAssertEqual(shared, [ImageName.key("nginx:alpine")])
        let queue = ImageImport.queuedForEngineStart(
            references: ["nginx:alpine"],
            engine: [],
            shared: shared
        )
        XCTAssertTrue(queue.isEmpty)
    }

    /// Шары нет или образа на ней нет → очередь `docker load` как раньше.
    func testMissingShareOrImageQueuesDockerLoad() throws {
        let missing = ImageLayout(root: root.appendingPathComponent("no-share", isDirectory: true))
        XCTAssertTrue(ImageImport.sharedKeys(in: missing).isEmpty)

        let layout = makeLayout()
        try layout.prepare()
        let shared = ImageImport.sharedKeys(in: layout)
        XCTAssertTrue(shared.isEmpty)
        let queue = ImageImport.queuedForEngineStart(
            references: ["nginx:alpine"],
            engine: [],
            shared: shared
        )
        XCTAssertEqual(queue, ["nginx:alpine"])
    }

    /// На шаре только запись без слоя → гость её не подхватит, очередь как раньше.
    func testIncompleteSharedImageQueuesDockerLoad() throws {
        let layout = makeLayout()
        try layout.prepare()
        let config = try layout.storeBlob(Self.configJSON(architecture: "arm64"))
        let layerDigest = SHA256.digest(of: Data(repeating: 8, count: 512))
        let manifest = Self.manifestJSON(
            config: (config, 40),
            layers: [(layerDigest, 512)]
        )
        let digest = try layout.storeBlob(manifest)
        try layout.addImage(Self.descriptor(
            reference: "nginx:alpine",
            digest: digest,
            size: Int64(manifest.count)
        ))

        let shared = ImageImport.sharedKeys(in: layout)
        XCTAssertTrue(shared.isEmpty)
        let queue = ImageImport.queuedForEngineStart(
            references: ["nginx:alpine"],
            engine: [],
            shared: shared
        )
        XCTAssertEqual(queue, ["nginx:alpine"])
    }

    private func rootishStore(for layout: ImageLayout) -> URL {
        // ImageCatalog ждёт Store/oci; здесь раскладка уже в root, поэтому
        // кладём рядом временный Store с симлинком на oci.
        let store = root.appendingPathComponent("store", isDirectory: true)
        let oci = store.appendingPathComponent("oci", isDirectory: true)
        let manager = FileManager.default
        if !manager.fileExists(atPath: oci.path) {
            try? manager.createDirectory(at: store, withIntermediateDirectories: true)
            try? manager.createSymbolicLink(at: oci, withDestinationURL: layout.root)
        }
        return store
    }

    // MARK: - Сборка тестовых блобов

    static func configJSON(architecture: String, os: String = "linux", extra: String? = nil) -> Data {
        var object: [String: Any] = ["architecture": architecture, "os": os, "rootfs": ["type": "layers", "diff_ids": []]]
        if let extra { object["variant"] = extra }
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    static func manifestJSON(
        config: (digest: String, size: Int64),
        layers: [(digest: String, size: Int64)],
        mediaType: String = "application/vnd.oci.image.manifest.v1+json"
    ) -> Data {
        let object: [String: Any] = [
            "schemaVersion": 2,
            "mediaType": mediaType,
            "config": ["mediaType": "application/vnd.oci.image.config.v1+json", "digest": config.digest, "size": config.size],
            "layers": layers.map { ["mediaType": "application/vnd.oci.image.layer.v1.tar+gzip", "digest": $0.digest, "size": $0.size] },
        ]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    static func descriptor(reference: String, digest: String, size: Int64) -> OCIDescriptor {
        OCIDescriptor(
            mediaType: "application/vnd.oci.image.manifest.v1+json",
            digest: digest,
            size: size,
            platform: OCIPlatform(architecture: "arm64", os: "linux", variant: nil),
            annotations: [ImageLayout.referenceAnnotation: reference]
        )
    }
}
