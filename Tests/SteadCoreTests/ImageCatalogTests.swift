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

    /// Один образ под разными написаниями — одна строка списка (`t_322a4e89`):
    /// `nginx` в движке и `docker.io/library/nginx:latest` в хранилище не дают
    /// двух записей.
    func testMergeCountsDifferentSpellingsAsOneImage() throws {
        let stored = [
            StoredImage(
                reference: "docker.io/library/nginx:latest",
                digest: "sha256:1111111111111111111111111111111111111111111111111111111111111111",
                sizeBytes: 1_000,
                platform: "linux/arm64",
                downloadedAt: Date(timeIntervalSince1970: 0),
                sourceRegistry: "registry-1.docker.io"
            )
        ]
        let engine = [ImageSummary(id: "sha256:aaaa", repoTags: ["nginx"], sizeBytes: 1_000)]
        let merged = ImageCatalog.merge(stored: stored, engine: engine)

        XCTAssertEqual(merged.count, 1, "одно имя — одна строка")
        XCTAssertTrue(merged[0].inDocker)
        XCTAssertTrue(merged[0].inStore)
        XCTAssertEqual(merged[0].repoTags.count, 1, "двух разных строк у одного образа нет")
    }

    /// Тот же манифест под другим написанием — тоже одна строка: сводим по
    /// digest, даже если теги не совпадают.
    func testMergeJoinsByDigest() throws {
        let digest = "sha256:2222222222222222222222222222222222222222222222222222222222222222"
        let stored = [
            StoredImage(
                reference: "nginx:alpine",
                digest: digest,
                sizeBytes: 1_000,
                platform: "linux/arm64",
                downloadedAt: Date(timeIntervalSince1970: 0),
                sourceRegistry: "registry-1.docker.io"
            )
        ]
        let engine = [
            ImageSummary(
                id: "sha256:cccc",
                repoTags: ["nginx:1.27"],
                sizeBytes: 1_000,
                repoDigests: ["nginx@\(digest)"]
            )
        ]
        let merged = ImageCatalog.merge(stored: stored, engine: engine)

        XCTAssertEqual(merged.count, 1)
        XCTAssertTrue(merged[0].inStore)
    }
}
