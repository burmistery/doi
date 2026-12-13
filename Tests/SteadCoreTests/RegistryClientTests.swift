// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Поддельный реестр OCI Distribution API: без сети, с токеном, обрывом и
/// испорченным блобом — то, что нужно доказать до выхода на устройство.
final class FakeRegistry: RegistryTransport, @unchecked Sendable {
    struct ManifestEntry {
        var data: Data
        var mediaType: String
    }

    private let lock = NSLock()
    private var manifests: [String: ManifestEntry] = [:]
    private var blobs: [String: Data] = [:]
    private var corrupt: Set<String> = []
    private var failOnce: Set<String> = []
    private var alreadyFailed: Set<String> = []

    private(set) var requestedPaths: [String] = []
    private(set) var tokenRequests = 0
    private(set) var blobRequests: [String: Int] = [:]
    private(set) var ranges: [String] = []

    var requireAuth = true
    var manifestStatusOverride: Int?
    var available = true
    var token = "test-token"
    var authRealm = "https://auth.example/token"
    var service = "registry.example"

    // MARK: - Наполнение реестра

    func addConfig(_ data: Data) -> OCIDescriptor {
        let digest = "sha256:" + SHA256.hex(of: data)
        lock.withLock { blobs[digest] = data }
        return OCIDescriptor(mediaType: "application/vnd.oci.image.config.v1+json", digest: digest, size: Int64(data.count))
    }

    func addLayer(_ data: Data) -> OCIDescriptor {
        let digest = "sha256:" + SHA256.hex(of: data)
        lock.withLock { blobs[digest] = data }
        return OCIDescriptor(mediaType: "application/vnd.oci.image.layer.v1.tar+gzip", digest: digest, size: Int64(data.count))
    }

    /// Кладёт манифест образа; возвращает его digest и сам манифест.
    func addImage(repo: String, tag: String, config: OCIDescriptor, layers: [OCIDescriptor]) -> (digest: String, size: Int64) {
        let manifest: [String: Any] = [
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "config": [
                "mediaType": config.mediaType,
                "digest": config.digest,
                "size": config.size,
            ],
            "layers": layers.map {
                ["mediaType": $0.mediaType, "digest": $0.digest, "size": $0.size]
            },
        ]
        let data = try! JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        let digest = "sha256:" + SHA256.hex(of: data)
        lock.withLock {
            manifests["\(repo):\(tag)"] = ManifestEntry(data: data, mediaType: "application/vnd.oci.image.manifest.v1+json")
            manifests["\(repo)@\(digest)"] = ManifestEntry(data: data, mediaType: "application/vnd.oci.image.manifest.v1+json")
        }
        return (digest, Int64(data.count))
    }

    /// Кладёт список платформ и возвращает его digest.
    func addIndex(repo: String, tag: String, entries: [(digest: String, size: Int64, platform: OCIPlatform)]) -> String {
        let manifestsJSON: [[String: Any]] = entries.map { entry in
            [
                "mediaType": "application/vnd.oci.image.manifest.v1+json",
                "digest": entry.digest,
                "size": entry.size,
                "platform": [
                    "os": entry.platform.os,
                    "architecture": entry.platform.architecture,
                ],
            ]
        }
        let index: [String: Any] = [
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.index.v1+json",
            "manifests": manifestsJSON,
        ]
        let data = try! JSONSerialization.data(withJSONObject: index, options: [.sortedKeys])
        let digest = "sha256:" + SHA256.hex(of: data)
        lock.withLock {
            manifests["\(repo):\(tag)"] = ManifestEntry(data: data, mediaType: "application/vnd.oci.image.index.v1+json")
            manifests["\(repo)@\(digest)"] = ManifestEntry(data: data, mediaType: "application/vnd.oci.image.index.v1+json")
        }
        return digest
    }

    func corruptBlob(_ digest: String) {
        lock.withLock { _ = corrupt.insert(digest) }
    }

    func failOnceBlob(_ digest: String) {
        lock.withLock { _ = failOnce.insert(digest) }
    }

    func blobData(_ digest: String) -> Data? {
        lock.withLock { blobs[digest] }
    }

    // MARK: - RegistryTransport

    func get(_ request: RegistryRequest) async throws -> RegistryResponse {
        lock.withLock { requestedPaths.append(request.url.path) }

        if request.url.host == "auth.example" {
            lock.withLock { tokenRequests += 1 }
            let body = try! JSONSerialization.data(withJSONObject: ["token": token])
            return RegistryResponse(status: 200, body: body)
        }

        if request.url.path == "/v2/" || request.url.path == "/v2" {
            if requireAuth, request.headers["Authorization"] == nil {
                return RegistryResponse(
                    status: 401,
                    headers: ["www-authenticate": "Bearer realm=\"\(authRealm)\",service=\"\(service)\",scope=\"repository:library/alpine:pull\""],
                    body: Data()
                )
            }
            return RegistryResponse(status: 200)
        }

        if let override = lock.withLock({ manifestStatusOverride }) {
            return RegistryResponse(status: override, body: Data("{\"errors\":[]}".utf8))
        }

        if requireAuth, request.headers["Authorization"] != "Bearer \(token)" {
            return RegistryResponse(status: 401, body: Data())
        }

        // /v2/<repo>/manifests/<selector>; репозиторий может содержать слэш.
        guard let range = request.url.path.range(of: "/manifests/") else {
            return RegistryResponse(status: 404, body: Data())
        }
        let prefixes = request.url.path[..<range.lowerBound]
        let repository = prefixes.dropFirst("/v2/".count)
        let selector = String(request.url.path[range.upperBound...])
        let key = selector.hasPrefix("sha256:") ? "\(repository)@\(selector)" : "\(repository):\(selector)"
        guard let entry = lock.withLock({ manifests[key] }) else {
            return RegistryResponse(status: 404, body: Data())
        }
        return RegistryResponse(
            status: 200,
            headers: ["content-type": entry.mediaType],
            body: entry.data
        )
    }

    func download(
        _ request: RegistryRequest,
        to file: URL,
        append: Bool,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) async throws -> RegistryResponse {
        guard available else { throw RegistryError.network("сеть выключена") }

        guard let digest = request.url.path.range(of: "/blobs/").map({ String(request.url.path[$0.upperBound...]) }) else {
            return RegistryResponse(status: 404)
        }
        lock.withLock {
            blobRequests[digest, default: 0] += 1
            if let from = request.rangeFrom {
                ranges.append("bytes=\(from)-")
            }
        }
        if requireAuth, request.headers["Authorization"] != "Bearer \(token)" {
            return RegistryResponse(status: 401)
        }
        guard let stored = blobData(digest) else {
            return RegistryResponse(status: 404)
        }

        let payload: Data
        if lock.withLock({ corrupt.contains(digest) }) {
            payload = Data(stored.reversed())
        } else {
            payload = stored
        }

        let offset = append ? Int(request.rangeFrom ?? 0) : 0
        if append, request.rangeFrom == nil {
            try? FileManager.default.removeItem(at: file)
        }
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()

        // Обрыв на середине: половина уходит в файл, потом «сеть пропала».
        let shouldFail = lock.withLock { () -> Bool in
            guard failOnce.contains(digest), !alreadyFailed.contains(digest) else { return false }
            _ = alreadyFailed.insert(digest)
            return true
        }
        let start = min(offset, payload.count)
        if shouldFail {
            let half = start + (payload.count - start) / 2
            let part = payload[start..<half]
            try handle.write(contentsOf: part)
            onBytes(Int64(half))
            throw RegistryError.network("обрыв соединения")
        }

        var written = start
        var index = start
        let chunkSize = max(1, payload.count / 4)
        while index < payload.count {
            let end = min(index + chunkSize, payload.count)
            let chunk = payload[index..<end]
            try handle.write(contentsOf: chunk)
            written = end
            onBytes(Int64(written))
            index = end
        }
        if payload.isEmpty { onBytes(0) }
        return RegistryResponse(status: append && start > 0 ? 206 : 200)
    }
}

final class RegistryClientTests: XCTestCase {
    private var root: URL!
    private var layout: ImageLayout!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("stead-oci-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        layout = ImageLayout(directory: root)
        try layout.prepare()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeClient(_ registry: FakeRegistry) -> RegistryClient {
        RegistryClient(transport: registry, layout: layout)
    }

    func testChallengeParsing() {
        let header = "Bearer realm=\"https://auth.example/token\",service=\"registry.example\",scope=\"repository:library/alpine:pull\""
        let challenge = RegistryClient.parseChallenge(header)
        XCTAssertEqual(challenge?.realm?.absoluteString, "https://auth.example/token")
        XCTAssertEqual(challenge?.service, "registry.example")
        XCTAssertEqual(challenge?.scope, "repository:library/alpine:pull")
        let ping = RegistryClient.endpoint(URL(string: "https://registry-1.docker.io")!, "v2/")
        XCTAssertEqual(ping.absoluteString, "https://registry-1.docker.io/v2/")
    }

    /// Маленький образ: конфиг + один-два слоя.
    private func seedImage(
        _ registry: FakeRegistry,
        repo: String = "library/alpine",
        tag: String = "3.20",
        layers: [Data] = [Data("layer-one".utf8)]
    ) -> (config: OCIDescriptor, layers: [OCIDescriptor], manifest: String) {
        let config = registry.addConfig(Data(#"{"architecture":"arm64","os":"linux"}"#.utf8))
        let layerDescriptors = layers.map { registry.addLayer($0) }
        let manifest = registry.addImage(repo: repo, tag: tag, config: config, layers: layerDescriptors)
        return (config, layerDescriptors, manifest.digest)
    }

    /// 401 → токен → повтор: без токена манифест не отдаётся.
    func testUnauthorizedGetsTokenAndRetries() async throws {
        let registry = FakeRegistry()
        let seed = seedImage(registry)
        let client = makeClient(registry)

        let image = try await client.pull("alpine:3.20")

        XCTAssertEqual(image.reference, "alpine:3.20")
        XCTAssertEqual(image.digest, seed.manifest)
        XCTAssertEqual(registry.tokenRequests, 1)
        XCTAssertEqual(layout.blobSize(seed.config.digest), seed.config.size)
    }

    /// Мультиархитектурный манифест: выбирается linux/arm64, чужой слой не качается.
    func testManifestListSelectsArm64() async throws {
        let registry = FakeRegistry()
        let amd64Layer = registry.addLayer(Data("amd64-layer".utf8))
        let amd64Config = registry.addConfig(Data(#"{"architecture":"amd64","os":"linux"}"#.utf8))
        let amd64 = registry.addImage(repo: "library/nginx", tag: "alpine-amd64", config: amd64Config, layers: [amd64Layer])

        let armLayer = registry.addLayer(Data("arm64-layer".utf8))
        let armConfig = registry.addConfig(Data(#"{"architecture":"arm64","os":"linux"}"#.utf8))
        let arm = registry.addImage(repo: "library/nginx", tag: "alpine-arm64", config: armConfig, layers: [armLayer])
        _ = registry.addIndex(
            repo: "library/nginx",
            tag: "alpine",
            entries: [
                (amd64.digest, amd64.size, OCIPlatform(os: "linux", architecture: "amd64")),
                (arm.digest, arm.size, OCIPlatform(os: "linux", architecture: "arm64")),
            ]
        )

        let client = makeClient(registry)
        let image = try await client.pull("nginx:alpine")

        XCTAssertEqual(image.platform, "linux/arm64")
        XCTAssertNotNil(layout.blobSize(armLayer.digest))
        XCTAssertNil(layout.blobSize(amd64Layer.digest), "слой amd64 качаться не должен")
    }

    /// Образ только под amd64 отклоняется до скачивания слоёв.
    func testAmd64OnlyImageRejectedBeforeDownload() async throws {
        let registry = FakeRegistry()
        let layer = registry.addLayer(Data("amd64".utf8))
        let config = registry.addConfig(Data(#"{"architecture":"amd64","os":"linux"}"#.utf8))
        let amd64 = registry.addImage(repo: "library/legacy", tag: "1.0", config: config, layers: [layer])
        _ = registry.addIndex(
            repo: "library/legacy",
            tag: "1.0",
            entries: [(amd64.digest, amd64.size, OCIPlatform(os: "linux", architecture: "amd64"))]
        )

        let client = makeClient(registry)
        do {
            _ = try await client.pull("legacy:1.0")
            XCTFail("amd64-образ должен быть отклонён")
        } catch let error as RegistryError {
            guard case .unsupportedPlatform(_, let wanted) = error else {
                return XCTFail("ожидали unsupportedPlatform, получили \(error)")
            }
            XCTAssertEqual(wanted, "linux/arm64")
        }
        XCTAssertTrue(registry.blobRequests.isEmpty, "слои не должны качаться")
    }

    /// Испорченный блоб: ошибка digest и никакого мусора в хранилище.
    func testDigestMismatchRemovesPartialBlob() async throws {
        let registry = FakeRegistry()
        let layer = registry.addLayer(Data("good-layer".utf8))
        let config = registry.addConfig(Data(#"{"architecture":"arm64","os":"linux"}"#.utf8))
        _ = registry.addImage(repo: "library/alpine", tag: "3.20", config: config, layers: [layer])
        registry.corruptBlob(layer.digest)

        let client = makeClient(registry)
        do {
            _ = try await client.pull("alpine:3.20")
            XCTFail("испорченный блоб должен дать ошибку")
        } catch let error as RegistryError {
            guard case .digestMismatch = error else {
                return XCTFail("ожидали digestMismatch, получили \(error)")
            }
        }
        XCTAssertNil(layout.blobSize(layer.digest))
        XCTAssertEqual(try layout.images().count, 0)
        let temporary = try FileManager.default.contentsOfDirectory(atPath: layout.temporaryDirectory.path)
        XCTAssertTrue(temporary.isEmpty, "временный файл должен быть убран")
    }

    /// Лимит реестра: человеческий текст, а не «нет доступа к движку».
    func testRateLimitHasHumanText() async throws {
        let registry = FakeRegistry()
        seedImage(registry)
        registry.manifestStatusOverride = 429

        let client = makeClient(registry)
        do {
            _ = try await client.pull("alpine:3.20")
            XCTFail("429 должен стать ошибкой")
        } catch let error as RegistryError {
            XCTAssertTrue(error.description.contains("ограничил"), error.description)
        }
    }

    /// Обрыв на середине слоя: повтор с Range, файл докачивается, временный убран.
    func testInterruptedLayerResumesWithRange() async throws {
        let registry = FakeRegistry()
        let bigLayer = Data((0..<4096).map { UInt8($0 % 251) })
        let seed = seedImage(registry, layers: [bigLayer])
        registry.failOnceBlob(seed.layers[0].digest)

        let client = makeClient(registry)
        let image = try await client.pull("alpine:3.20")

        XCTAssertEqual(image.digest, seed.manifest)
        XCTAssertFalse(registry.ranges.isEmpty, "повтор должен идти с Range")
        XCTAssertEqual(registry.blobRequests[seed.layers[0].digest], 2)
        XCTAssertNotNil(layout.blobSize(seed.layers[0].digest))
        let temporary = try FileManager.default.contentsOfDirectory(atPath: layout.temporaryDirectory.path)
        XCTAssertTrue(temporary.isEmpty)
    }

    /// Повторное скачивание того же образа не качает блобы заново.
    func testSecondPullReusesStoredBlobs() async throws {
        let registry = FakeRegistry()
        let seed = seedImage(registry)
        let client = makeClient(registry)

        _ = try await client.pull("alpine:3.20")
        let first = registry.blobRequests
        _ = try await client.pull("alpine:3.20")

        XCTAssertEqual(registry.blobRequests, first, "блобы уже в хранилище")
        XCTAssertNotNil(layout.blobSize(seed.layers[0].digest))
    }

    /// Нет места: честный отказ до скачивания.
    func testOutOfSpaceRefusedBeforeDownload() async throws {
        let registry = FakeRegistry()
        seedImage(registry)
        let client = makeClient(registry)

        do {
            _ = try await client.pull("alpine:3.20", availableBytes: 10)
            XCTFail("должен быть отказ по месту")
        } catch let error as RegistryError {
            XCTAssertEqual(error, .outOfSpace)
        }
        XCTAssertTrue(registry.blobRequests.isEmpty)
    }

    /// Нет сети: текст про сеть, повтор возможен (блобы не тронуты).
    func testNoNetworkGivesNetworkText() async throws {
        let registry = FakeRegistry()
        registry.available = false
        seedImage(registry)
        let client = makeClient(registry)

        do {
            _ = try await client.pull("alpine:3.20")
            XCTFail("без сети скачивание не проходит")
        } catch let error as RegistryError {
            XCTAssertTrue(error.description.contains("нет сети"), error.description)
        }
    }

    /// Проценты только вверх и заканчиваются единицей.
    func testProgressIsMonotone() async throws {
        let registry = FakeRegistry()
        seedImage(registry, layers: [Data(repeating: 1, count: 1024), Data(repeating: 2, count: 2048)])
        let client = makeClient(registry)

        let collector = ProgressCollector()
        _ = try await client.pull("alpine:3.20") { snapshot in
            collector.append(snapshot)
        }

        let fractions = collector.fractions
        XCTAssertGreaterThan(fractions.count, 2)
        for (lhs, rhs) in zip(fractions, fractions.dropFirst()) {
            XCTAssertGreaterThanOrEqual(rhs, lhs, "доля не должна убывать: \(fractions)")
        }
        XCTAssertEqual(fractions.last ?? -1, 1, accuracy: 0.0001)
    }

    /// 404 на манифест — «образ не найден», а не «нет доступа к движку».
    func testMissingImageSaysNotFound() async throws {
        let registry = FakeRegistry()
        registry.requireAuth = false
        let client = makeClient(registry)

        do {
            _ = try await client.pull("nosuch/image:9.9")
            XCTFail("должен быть отказ")
        } catch let error as RegistryError {
            XCTAssertTrue(error.description.contains("не найден"), error.description)
        }
    }
}

final class ProgressCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PullProgress] = []

    func append(_ progress: PullProgress) {
        lock.lock()
        storage.append(progress)
        lock.unlock()
    }

    var fractions: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return storage.map(\.fraction)
    }
}
