// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Список образов из хранилища: читается без движка, пустое хранилище — не
/// ошибка, битый индекс — ошибка, слияние с движком не двоит строки.
final class ImageCatalogTests: XCTestCase {
    private var root: URL!
    private var catalog: ImageCatalog!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        catalog = ImageCatalog(storeRoot: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Кладёт в хранилище образ так, как это делает `RegistryClient`.
    private func addImage(reference: String, architecture: String = "arm64") throws -> StoredImage {
        let layout = catalog.layout
        let config = ImageLayoutTests.configJSON(architecture: architecture)
        let configDigest = try layout.storeBlob(config)
        let layer = Data(repeating: UInt8(truncatingIfNeeded: reference.hashValue), count: 512)
        let layerDigest = try layout.storeBlob(layer)
        let manifest = ImageLayoutTests.manifestJSON(
            config: (configDigest, Int64(config.count)),
            layers: [(layerDigest, Int64(layer.count))]
        )
        let digest = try layout.storeBlob(manifest)
        let descriptor = OCIDescriptor(
            mediaType: "application/vnd.oci.image.manifest.v1+json",
            digest: digest,
            size: Int64(manifest.count),
            platform: OCIPlatform(architecture: architecture, os: "linux", variant: nil),
            annotations: [
                ImageLayout.referenceAnnotation: reference,
                ImageLayout.downloadedAtAnnotation: "2026-12-13T12:00:00Z",
                ImageLayout.registryAnnotation: "registry-1.docker.io",
            ]
        )
        try layout.addImage(descriptor)
        return StoredImage(
            reference: reference,
            digest: digest,
            sizeBytes: layout.imageSize(digest: digest),
            platform: "\(architecture)/linux",
            downloadedAt: Date(timeIntervalSince1970: 0),
            sourceRegistry: "registry-1.docker.io"
        )
    }

    func testEmptyStoreIsNotAnError() throws {
        // Ни каталога, ни индекса — просто пусто, движок тут не нужен.
        XCTAssertEqual(try catalog.load(), [])
    }

    func testListReadsWithoutEngine() throws {
        let stored = try addImage(reference: "nginx:alpine")
        let loaded = try catalog.load()

        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.reference, "nginx:alpine")
        XCTAssertEqual(loaded.first?.digest, stored.digest)
        XCTAssertEqual(loaded.first?.platform, "linux/arm64")
        XCTAssertEqual(loaded.first?.sourceRegistry, "registry-1.docker.io")
        XCTAssertGreaterThan(loaded.first?.sizeBytes ?? 0, 0)
    }

    /// `images.json` — плоская копия для интерфейса; в ней обязаны быть digest и
    /// размер (по ним проверяют приёмку на устройстве).
    func testCatalogFileContainsDigestAndSize() throws {
        _ = try addImage(reference: "redis:7")
        _ = try catalog.load()

        let data = try Data(contentsOf: catalog.catalogURL)
        let rows = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertNotNil(rows.first?["digest"] as? String)
        XCTAssertGreaterThan(rows.first?["sizeBytes"] as? Int64 ?? 0, 0)
        XCTAssertEqual(rows.first?["platform"] as? String, "linux/arm64")
    }

    func testCorruptedIndexIsAnErrorNotEmptyList() throws {
        _ = try addImage(reference: "nginx:alpine")
        try Data(#"{"schemaVersion":2,"manifests":["#.utf8).write(to: catalog.layout.indexURL)

        XCTAssertThrowsError(try catalog.load()) { error in
            // Пустой список здесь соврал бы «образов нет» и предложил бы качать
            // заново то, что уже лежит на диске.
            guard case ImageLayoutError.indexCorrupted = error else {
                return XCTFail("ожидали indexCorrupted, получили \(error)")
            }
        }
    }

    func testMergeKeepsEngineRowsAndAddsStored() throws {
        _ = try addImage(reference: "nginx:alpine")
        _ = try addImage(reference: "redis:7")
        let stored = try catalog.load()

        // Движок знает про redis (он в нём) и про образ, скачанный docker build
        // раньше, — оба остаются его строками.
        let engine = [
            ImageSummary(id: "sha256:aaaa", repoTags: ["redis:7"], sizeBytes: 5_000),
            ImageSummary(id: "sha256:bbbb", repoTags: ["legacy:1"], sizeBytes: 7_000),
        ]
        let merged = ImageCatalog.merge(stored: stored, engine: engine)

        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged.filter { $0.repoTags.contains("redis:7") }.count, 1)
        XCTAssertEqual(merged.first { $0.repoTags.contains("redis:7") }?.id, "sha256:aaaa")
        XCTAssertEqual(merged.first { $0.repoTags.contains("nginx:alpine") }?.id, "oci:\(stored.first { $0.reference == "nginx:alpine" }?.digest ?? "")")
        XCTAssertTrue(ImageCatalog.isStoredID(merged.first { $0.repoTags.contains("nginx:alpine") }?.id ?? ""))
        XCTAssertFalse(ImageCatalog.isStoredID("sha256:bbbb"))
    }

    /// Отметка «отдан движку» живёт только в `images.json`, а `load()`
    /// пересобирает список из OCI-индекса. Без переноса поля отметка стиралась
    /// бы при каждом чтении, и образ грузился бы в движок снова и снова.
    func testLoadedMarkSurvivesReload() throws {
        _ = try addImage(reference: "nginx:alpine")
        _ = try catalog.load()

        let loadedAt = Date(timeIntervalSince1970: 1_797_000_000)
        try catalog.markLoaded(reference: "nginx:alpine", at: loadedAt)

        let rows = try catalog.load()
        XCTAssertEqual(rows.first?.loadedIntoEngineAt, loadedAt)

        // Снятие отметки — тоже рабочее состояние: образ удалили из движка.
        try catalog.markLoaded(reference: "nginx:alpine", at: nil)
        XCTAssertNil(try catalog.load().first?.loadedIntoEngineAt)
    }

    /// Старый `images.json` без нового поля читается: обновление приложения не
    /// должно превращать список образов в ошибку.
    func testOldCatalogWithoutLoadedMarkStillReads() throws {
        _ = try addImage(reference: "redis:7")
        _ = try catalog.load()
        let old = """
        [{"digest":"sha256:\(String(repeating: "a", count: 64))","downloadedAt":"2026-12-13T12:00:00Z",\
        "platform":"linux/arm64","reference":"redis:7","sizeBytes":1000,\
        "sourceRegistry":"registry-1.docker.io"}]
        """
        try Data(old.utf8).write(to: catalog.catalogURL)

        let rows = try catalog.load()
        XCTAssertEqual(rows.count, 1)
        XCTAssertNil(rows.first?.loadedIntoEngineAt)
    }
}
