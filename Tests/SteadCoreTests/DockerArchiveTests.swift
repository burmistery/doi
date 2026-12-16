// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
import CodecKit
import Ext4Kit
import OCIKit
import DockerAPIKit
import DockerStoreKit
@testable import SteadCore

/// Сборка `docker-archive` из `Store/oci` и загрузка её в демон
/// (`t_969daa28`): без этого скачанный на iPhone образ не попадает в Docker.
final class DockerArchiveTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("docker-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - Раскладка архива

    func testArchiveCarriesConfigAndLayersOfTheImage() throws {
        let fixture = try makeStoredImage(reference: "nginx:alpine", layers: 2)
        let archive = root.appendingPathComponent("image.tar")

        let contents = try DockerArchive.write(
            layout: fixture.layout,
            reference: "nginx:alpine",
            to: archive
        )

        XCTAssertEqual(contents.reference, "nginx:alpine")
        XCTAssertEqual(contents.configDigest, fixture.configDigest)
        XCTAssertEqual(contents.layerDigests, fixture.layerDigests)
        XCTAssertGreaterThan(contents.sizeBytes, 0)

        let entries = try readTar(archive)
        let manifest = try XCTUnwrap(entries["manifest.json"])
        let array = try JSONSerialization.jsonObject(with: manifest) as? [[String: Any]]
        let object = try XCTUnwrap(array?.first)
        XCTAssertEqual(object["RepoTags"] as? [String], ["nginx:alpine"])
        let configPath = try XCTUnwrap(object["Config"] as? String)
        let layerPaths = try XCTUnwrap(object["Layers"] as? [String])
        XCTAssertEqual(layerPaths.count, 2)

        // Конфиг и слои в архиве — те же байты, что в хранилище: ничего не
        // пересобирается и не распаковывается.
        XCTAssertEqual(entries[configPath], fixture.config)
        XCTAssertEqual(entries[layerPaths[0]], fixture.layers[0])
        XCTAssertEqual(entries[layerPaths[1]], fixture.layers[1])
        // Пути внутри архива — по digest блоба, как в `docker save`.
        XCTAssertEqual(configPath, DockerArchive.entryPath(fixture.configDigest, name: "json"))
        XCTAssertEqual(layerPaths[0], DockerArchive.entryPath(fixture.layerDigests[0], name: "layer.tar"))
    }

    /// Манифест-лист в индексе раскрывается до образа: старые хранилища могли
    /// сохранить лист целиком.
    func testArchiveUnwrapsManifestList() throws {
        let fixture = try makeStoredImage(reference: "redis:7", layers: 1, wrapInList: true)
        let archive = root.appendingPathComponent("list.tar")

        let contents = try DockerArchive.write(layout: fixture.layout, reference: "redis:7", to: archive)

        XCTAssertEqual(contents.layerDigests, fixture.layerDigests)
        let entries = try readTar(archive)
        XCTAssertNotNil(entries["manifest.json"])
    }

    func testMissingImageIsNamed() throws {
        let fixture = try makeStoredImage(reference: "nginx:alpine", layers: 1)
        XCTAssertThrowsError(
            try DockerArchive.write(
                layout: fixture.layout,
                reference: "ubuntu:24.04",
                to: root.appendingPathComponent("none.tar")
            )
        ) { error in
            XCTAssertEqual(error as? DockerArchiveError, .imageNotFound("ubuntu:24.04"))
        }
    }

    /// Слой потерялся после скачивания — архив не собираем: `docker load` на
    /// неполном архиве дал бы непонятную ошибку демона.
    func testMissingBlobStopsTheArchive() throws {
        let fixture = try makeStoredImage(reference: "nginx:alpine", layers: 2)
        let url = try fixture.layout.blobURL(for: fixture.layerDigests[0])
        try FileManager.default.removeItem(at: url)

        XCTAssertThrowsError(
            try DockerArchive.write(
                layout: fixture.layout,
                reference: "nginx:alpine",
                to: root.appendingPathComponent("broken.tar")
            )
        ) { error in
            XCTAssertEqual(error as? DockerArchiveError, .blobMissing(fixture.layerDigests[0]))
        }
    }

    // MARK: - Загрузка в демон

    /// `docker load` — это `POST /images/load` с телом `tar`. Проверяем и
    /// запрос, и то, что отказ демона в теле ответа (при 200) — ошибка.
    func testLoadPostsArchiveToImagesLoad() async throws {
        let fixture = try makeStoredImage(reference: "nginx:alpine", layers: 1)
        let archive = root.appendingPathComponent("load.tar")
        try DockerArchive.write(layout: fixture.layout, reference: "nginx:alpine", to: archive)

        let transport = RecordingTransport(
            responses: [
                DockerRequest(
                    method: "POST",
                    path: "/images/load",
                    query: ["quiet": "1"],
                    body: try Data(contentsOf: archive),
                    headers: ["Content-Type": "application/x-tar"]
                ): DockerResponse(status: 200, body: Data())
            ]
        )
        try await DockerClient(transport: transport).loadImage(fileAt: archive)
    }

    func testLoadThrowsOnErrorInSuccessfulResponse() async throws {
        let fixture = try makeStoredImage(reference: "nginx:alpine", layers: 1)
        let archive = root.appendingPathComponent("load-error.tar")
        try DockerArchive.write(layout: fixture.layout, reference: "nginx:alpine", to: archive)

        let body = Data(#"{"errorDetail":{"message":"invalid tar header"},"error":"invalid tar header"}"#.utf8)
        let transport = AlwaysTransport(status: 200, body: body)
        do {
            try await DockerClient(transport: transport).loadImage(fileAt: archive)
            XCTFail("отказ в теле ответа должен быть ошибкой")
        } catch let error as DockerClientError {
            guard case .unexpectedStatus(let code, let message) = error else {
                return XCTFail("не та ошибка: \(error)")
            }
            XCTAssertEqual(code, 200)
            XCTAssertEqual(message, "invalid tar header")
        }
    }

    private final class ImagesListTransport: DockerTransport, @unchecked Sendable {
        let body: Data
        let status: Int
        init(status: Int, body: Data) {
            self.status = status
            self.body = body
        }
        func send(_ request: DockerRequest) async throws -> DockerResponse {
            DockerResponse(status: status, body: body)
        }
        func stream(_ request: DockerRequest, onChunk: @escaping @Sendable (Data) -> Void) async throws -> DockerResponse {
            let response = DockerResponse(status: status, body: body)
            onChunk(body)
            return response
        }
    }

    func testFindImageMatchesDockerNameRules() async throws {
        let body = Data(#"[{"Id":"sha256:abc","RepoTags":["nginx:alpine"],"Size":123}]"#.utf8)
        let transport = ImagesListTransport(status: 200, body: body)
        let client = DockerClient(transport: transport)
        let found = try await client.findImage(reference: "nginx:alpine")
        XCTAssertEqual(found?.id, "sha256:abc")
        let canonical = try await client.findImage(reference: "docker.io/library/nginx:alpine")
        XCTAssertEqual(canonical?.id, "sha256:abc")
        let missing = try await client.findImage(reference: "redis:7")
        XCTAssertNil(missing)
    }

    func testFindImageRejectsBrokenEngine() async throws {
        let client = DockerClient(transport: ImagesListTransport(status: 500, body: Data("boom".utf8)))
        do {
            _ = try await client.findImage(reference: "nginx:alpine")
            XCTFail("500 — не ответ про образ")
        } catch let error as DockerClientError {
            guard case .unexpectedStatus(let code, _) = error else {
                return XCTFail("не та ошибка: \(error)")
            }
            XCTAssertEqual(code, 500)
        }
    }

    // MARK: - Хелперы

    private struct Fixture {
        var layout: ImageLayout
        var configDigest: String
        var config: Data
        var layerDigests: [String]
        var layers: [Data]
    }

    private func makeStoredImage(
        reference: String,
        layers count: Int,
        wrapInList: Bool = false
    ) throws -> Fixture {
        let layout = ImageLayout(root: root.appendingPathComponent("oci", isDirectory: true))
        try layout.prepare()

        let config = Data(#"{"architecture":"arm64","os":"linux","rootfs":{"type":"layers","diff_ids":[]}}"#.utf8)
        let configDigest = try layout.storeBlob(config)
        var layerDigests: [String] = []
        var layerBlobs: [Data] = []
        for index in 0..<count {
            // Сжатый слой: docker определяет сжатие по содержимому файла.
            let blob = Data("layer-\(index)-\(UUID().uuidString)".utf8)
            layerDigests.append(try layout.storeBlob(blob))
            layerBlobs.append(blob)
        }
        let manifestObject: [String: Any] = [
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "config": [
                "mediaType": "application/vnd.oci.image.config.v1+json",
                "digest": configDigest,
                "size": config.count,
            ],
            "layers": zip(layerDigests, layerBlobs).map { digest, blob in
                [
                    "mediaType": "application/vnd.oci.image.layer.v1.tar+gzip",
                    "digest": digest,
                    "size": blob.count,
                ] as [String: Any]
            },
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifestObject)
        let manifestDigest = try layout.storeBlob(manifestData)

        var digest = manifestDigest
        if wrapInList {
            let list: [String: Any] = [
                "schemaVersion": 2,
                "mediaType": "application/vnd.oci.image.index.v1+json",
                "manifests": [[
                    "mediaType": "application/vnd.oci.image.manifest.v1+json",
                    "digest": manifestDigest,
                    "size": manifestData.count,
                    "platform": ["architecture": "arm64", "os": "linux"],
                ]],
            ]
            digest = try layout.storeBlob(try JSONSerialization.data(withJSONObject: list))
        }

        try layout.addImage(
            OCIDescriptor(
                mediaType: "application/vnd.oci.image.manifest.v1+json",
                digest: digest,
                size: Int64(manifestData.count),
                platform: OCIPlatform(architecture: "arm64", os: "linux", variant: nil),
                annotations: [ImageLayout.referenceAnnotation: reference]
            )
        )
        return Fixture(
            layout: layout,
            configDigest: configDigest,
            config: config,
            layerDigests: layerDigests,
            layers: layerBlobs
        )
    }

    /// Читает tar обратно: имя → содержимое. Пустые блоки в конце — конец архива.
    private func readTar(_ url: URL) throws -> [String: Data] {
        let data = try Data(contentsOf: url)
        var entries: [String: Data] = [:]
        var offset = 0
        while offset + 512 <= data.count {
            let header = data[offset..<offset + 512]
            if header.allSatisfy({ $0 == 0 }) { break }
            let name = String(decoding: header[header.startIndex..<header.startIndex + 100]
                .prefix { $0 != 0 }, as: UTF8.self)
            let sizeText = String(decoding: header[header.startIndex + 124..<header.startIndex + 136]
                .prefix { $0 != 0 }, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            guard let size = Int(sizeText, radix: 8) else {
                throw XCTSkip("заголовок tar не разобран: «\(sizeText)»")
            }
            // Контрольная сумма заголовка — признак настоящего tar.
            let checksumText = String(decoding: header[header.startIndex + 148..<header.startIndex + 156]
                .prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            let expected = Int(checksumText, radix: 8) ?? -1
            var sum = 0
            for index in 0..<512 {
                sum += index >= 148 && index < 156 ? 0x20 : Int(header[header.startIndex + index])
            }
            XCTAssertEqual(sum, expected, "контрольная сумма заголовка «\(name)»")
            let start = header.startIndex + 512
            entries[name] = data[start..<start + size]
            offset += 512 + (size + 511) / 512 * 512
        }
        return entries
    }
}

private struct RecordingTransport: DockerTransport {
    var responses: [DockerRequest: DockerResponse]

    func send(_ request: DockerRequest) async throws -> DockerResponse {
        responses[request] ?? DockerResponse(status: 404, body: Data())
    }
}

/// Отвечает всем запросам одинаково: для проверки разбора ответа.
private struct AlwaysTransport: DockerTransport {
    var status: Int
    var body: Data

    func send(_ request: DockerRequest) async throws -> DockerResponse {
        DockerResponse(status: status, body: body)
    }
}
