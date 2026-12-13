// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Сборка docker-archive `tar` из OCI-layout: без сети и без движка.
///
/// Проверяем то, на чём `docker load` ломается молча: оглавление архива,
/// совпадение digest с именем файла и размер вывода. Пиковая память
/// не измеряется — вместо неё проверяется поток: архив из двух мегабайтных
/// блобов обязан быть ровно того размера, что посчитан, и приходить кусками.
final class DockerArchiveTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var layout: ImageLayout { ImageLayout(root: root) }

    /// `sha256:<hex>` → `<hex>`: в архиве имя файла — голый digest.
    private func hex(_ data: Data) -> String {
        String(SHA256.digest(of: data).dropFirst("sha256:".count))
    }

    /// Образ в хранилище: конфиг, слои и манифест — ровно как их кладёт
    /// `RegistryClient` после скачивания.
    @discardableResult
    private func storeImage(
        reference: String,
        layers: [Data],
        config: Data = Data(#"{"architecture":"arm64","os":"linux"}"#.utf8)
    ) throws -> (layout: ImageLayout, layers: [Data]) {
        let layout = self.layout
        try layout.prepare()
        let configDigest = try layout.storeBlob(config)
        var descriptors: [[String: Any]] = []
        for layer in layers {
            let digest = try layout.storeBlob(layer)
            descriptors.append(["mediaType": "application/vnd.oci.image.layer.v1.tar+gzip", "digest": digest, "size": layer.count])
        }
        let manifest: [String: Any] = [
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "config": [
                "mediaType": "application/vnd.oci.image.config.v1+json",
                "digest": configDigest,
                "size": config.count,
            ],
            "layers": descriptors,
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        let manifestDigest = try layout.storeBlob(manifestData)
        try layout.addImage(
            OCIDescriptor(
                mediaType: "application/vnd.oci.image.manifest.v1+json",
                digest: manifestDigest,
                size: Int64(manifestData.count),
                platform: OCIPlatform(architecture: "arm64", os: "linux", variant: nil),
                annotations: [ImageLayout.referenceAnnotation: reference]
            )
        )
        return (layout, layers)
    }

    /// Разбор tar: имя → данные. Достаточно для проверки оглавления; битые
    /// заголовки сразу валят тест, а не «проходят молча».
    private func untar(_ data: Data) -> [String: Data] {
        var files: [String: Data] = [:]
        var offset = 0
        let bytes = [UInt8](data)
        while offset + 512 <= bytes.count {
            let header = Array(bytes[offset..<(offset + 512)])
            if header.allSatisfy({ $0 == 0 }) { break }
            let name = String(decoding: header[0..<100].prefix { $0 != 0 }, as: UTF8.self)
            let sizeText = String(decoding: header[124..<136].prefix { $0 != 0 }, as: UTF8.self)
            let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 8) ?? -1
            XCTAssertGreaterThanOrEqual(size, 0, "размер записи \(name) не восьмеричный")
            let type = header[156]
            let start = offset + 512
            let end = start + max(size, 0)
            XCTAssertLessThanOrEqual(end, bytes.count, "запись \(name) вылезает за архив")
            if type == 0x30 {
                files[name] = Data(bytes[start..<end])
            } else {
                files[name] = Data()
            }
            offset = start + (size + 511) / 512 * 512
        }
        return files
    }

    private func collect(_ stream: DockerArchive.Stream) throws -> Data {
        var data = Data()
        while let chunk = try stream.next() {
            data.append(chunk)
        }
        return data
    }

    func testArchiveHasManifestRepositoriesAndLayers() throws {
        let layer = Data("layer-bytes".utf8)
        let image = try storeImage(reference: "nginx:alpine", layers: [layer])
        let archive = DockerArchive(layout: image.layout)

        let data = try collect(try archive.stream(for: "nginx:alpine"))
        let files = untar(data)

        XCTAssertNotNil(files["manifest.json"])
        XCTAssertNotNil(files["repositories"])

        let manifest = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(files["manifest.json"])) as? [[String: Any]]
        )
        XCTAssertEqual(manifest.count, 1)
        XCTAssertEqual(manifest[0]["RepoTags"] as? [String], ["nginx:alpine"])

        let layerHex = hex(layer)
        XCTAssertEqual(manifest[0]["Layers"] as? [String], ["\(layerHex)/layer.tar"])
        XCTAssertEqual(files["\(layerHex)/layer.tar"], layer)

        // Каталог слоя — отдельной записью: на неё рассчитывает `docker load`,
        // раскладывая архив во временный каталог.
        XCTAssertNotNil(files["\(layerHex)/"])

        let configHex = hex(Data(#"{"architecture":"arm64","os":"linux"}"#.utf8))
        XCTAssertEqual(manifest[0]["Config"] as? String, "\(configHex).json")
        XCTAssertEqual(files["\(configHex).json"], Data(#"{"architecture":"arm64","os":"linux"}"#.utf8))

        // `repositories` — старый формат, но docker читает его наравне с
        // manifest.json: репозиторий → тег → верхний слой.
        let repositories = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(files["repositories"])) as? [String: [String: String]]
        )
        XCTAssertEqual(repositories["nginx"]?["alpine"], layerHex)
    }

    func testDigestInManifestMatchesBlob() throws {
        // Имя файла в архиве — это digest его содержимого. Ошибка здесь даёт
        // «layer does not match digest» от демона уже после передачи сотни МБ.
        let layers = [Data(repeating: 1, count: 300_000), Data(repeating: 2, count: 700_000)]
        let image = try storeImage(reference: "redis:7", layers: layers)
        let data = try collect(try DockerArchive(layout: image.layout).stream(for: "redis:7"))
        let files = untar(data)
        let manifest = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(files["manifest.json"])) as? [[String: Any]]
        )
        let paths = try XCTUnwrap(manifest[0]["Layers"] as? [String])
        XCTAssertEqual(paths.count, layers.count)
        for (index, path) in paths.enumerated() {
            let payload = try XCTUnwrap(files[path])
            XCTAssertEqual(hex(payload), String(path.split(separator: "/")[0]))
            XCTAssertEqual(payload, layers[index])
        }
    }

    func testMissingImageIsAnErrorNotABrokenTar() throws {
        // Пустое хранилище: отдавать «архив» из одного хвоста нельзя — демон
        // примет его за пустой и промолчит, а человек будет ждать образа.
        let archive = DockerArchive(layout: layout)
        XCTAssertThrowsError(try archive.stream(for: "nginx:alpine")) { error in
            XCTAssertEqual(error as? DockerArchiveError, .imageNotStored("nginx:alpine"))
        }
        XCTAssertThrowsError(try archive.size(of: "nginx:alpine"))
    }

    func testSizeMatchesStreamedBytesAndIsChunked() throws {
        let mebibyte = 1024 * 1024
        let layers = [Data(repeating: 0x11, count: mebibyte), Data(repeating: 0x22, count: mebibyte)]
        let image = try storeImage(reference: "big:1", layers: layers)
        let archive = DockerArchive(layout: image.layout)
        let declared = try archive.size(of: "big:1")

        let stream = try archive.stream(for: "big:1")
        XCTAssertEqual(stream.totalBytes, declared)

        var data = Data()
        var chunks = 0
        var largest = 0
        while let chunk = try stream.next() {
            data.append(chunk)
            chunks += 1
            largest = max(largest, chunk.count)
        }
        XCTAssertEqual(Int64(data.count), declared, "объявленный размер и поток разошлись")
        // Два мегабайта уходят кусками по 64 КиБ, а не одним Data: иначе
        // «поток» был бы только словом в комментарии.
        XCTAssertGreaterThan(chunks, 32)
        XCTAssertLessThanOrEqual(largest, DockerArchive.chunkSize + 512)
    }

    func testArchiveStopsAtMissingLayer() throws {
        let image = try storeImage(reference: "nginx:alpine", layers: [Data("layer".utf8)])
        // Слой стёрли, индекс остался: молча отдать архив без слоя значит
        // получить отказ демона на середине передачи.
        let manifest = try image.layout.image(reference: "nginx:alpine")
        let digests = image.layout.reachableDigests(from: try XCTUnwrap(manifest))
        for digest in digests {
            if let url = try? image.layout.blobURL(for: digest), digest != manifest?.digest {
                try? FileManager.default.removeItem(at: url)
            }
        }
        XCTAssertThrowsError(try DockerArchive(layout: image.layout).stream(for: "nginx:alpine"))
    }
}
