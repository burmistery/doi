// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// OCI Distribution API без сети: поддельный транспорт отвечает по путям, а
/// тесты проверяют поведение, а не «компилируется».
final class RegistryClientTests: XCTestCase {
    private var root: URL!
    private var transport: FakeRegistryTransport!
    private var layout: ImageLayout!

    private let reference = "registry.example.test/nginx:alpine"
    private let manifestPath = "/v2/nginx/manifests/alpine"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-registry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        transport = FakeRegistryTransport()
        layout = ImageLayout(root: root)
        transport.routes["/v2/"] = RegistryResponse(
            status: 401,
            headers: [
                "WWW-Authenticate": #"Bearer realm="https://auth.example.test/token",service="registry.example.test""#,
            ],
            body: Data()
        )
        transport.routes["/token"] = RegistryResponse(
            status: 200,
            headers: [:],
            body: Data(#"{"token":"secret"}"#.utf8)
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeClient() -> RegistryClient {
        RegistryClient(transport: transport)
    }

    /// Клиент с движущимся временем: каждый вызов `now` — следующая секунда.
    /// Так проверяется, что скорость и остаток доезжают до снимков прогресса,
    /// не дожидаясь настоящих секунд.
    private final class TickingClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ start: Date) { current = start }

        func tick() -> Date {
            lock.lock()
            defer { lock.unlock() }
            let value = current
            current = current.addingTimeInterval(1)
            return value
        }
    }

    /// Одиночный манифест под `linux/arm64` (или другую архитектуру).
    @discardableResult
    private func serveImage(architecture: String = "arm64", layer: Data = Data(repeating: 0xAB, count: 64)) -> String {
        let config = ImageLayoutTests.configJSON(architecture: architecture)
        let configDigest = SHA256.digest(of: config)
        let layerDigest = SHA256.digest(of: layer)
        let manifest = ImageLayoutTests.manifestJSON(
            config: (configDigest, Int64(config.count)),
            layers: [(layerDigest, Int64(layer.count))]
        )
        transport.blobs[configDigest] = config
        transport.blobs[layerDigest] = layer
        transport.routes[manifestPath] = RegistryResponse(
            status: 200,
            headers: [
                "Content-Type": "application/vnd.oci.image.manifest.v1+json",
                "Docker-Content-Digest": SHA256.digest(of: manifest),
            ],
            body: manifest
        )
        return layerDigest
    }

    func testUnauthorizedBecomesTokenAndRetry() async throws {
        let image = serveImage()
        let box = SnapshotBox()
        let stored = try await makeClient().pull(reference: reference, into: layout) { snapshot in
            box.append(snapshot)
        }

        // Токен запросили с нужной областью, манифест — уже с ним.
        let tokenRequest = try XCTUnwrap(transport.requests.first { $0.url.path == "/token" })
        XCTAssertTrue(tokenRequest.url.query?.contains("scope=repository:nginx:pull") == true)
        let manifestRequest = try XCTUnwrap(transport.requests.first { $0.url.path == manifestPath })
        XCTAssertEqual(manifestRequest.headers["Authorization"], "Bearer secret")

        // Образ лёг в хранилище, слой и конфиг — на месте.
        XCTAssertEqual(stored.reference, reference)
        XCTAssertTrue(layout.hasBlob(image))
        XCTAssertEqual(try layout.images().count, 1)
        XCTAssertEqual(try layout.image(reference: reference)?.platform?.text, "linux/arm64")

        // Прогресс доходит до конца: видно и байты, и завершение.
        let snapshots = box.snapshots
        XCTAssertTrue(snapshots.contains { $0.downloadedBytes > 0 })
        XCTAssertEqual(snapshots.last?.fraction, 1)
    }

    /// Честный прогресс скачивания из реестра (`t_9f343b4c`, п.3): первый
    /// снимок приходит сразу после старта (а не через минуту), байты растут,
    /// сумма «скачано X из Y» сходится к объёму, а конец назван фазой
    /// «сохранение», а не зависшим процентом.
    func testProgressAppearsAtOnceAndEndsWithSavingPhase() async throws {
        serveImage(layer: Data(repeating: 0x5A, count: 4096))
        let box = SnapshotBox()
        _ = try await makeClient().pull(reference: reference, into: layout) { box.append($0) }

        let snapshots = box.snapshots
        XCTAssertEqual(snapshots.first?.phase, .starting, "первый снимок — сразу после старта")
        XCTAssertEqual(snapshots.first?.downloadedBytes, 0)
        XCTAssertTrue(snapshots.contains { $0.phase == .downloading })
        XCTAssertEqual(snapshots.last?.phase, .registering)
        XCTAssertEqual(
            snapshots.last?.downloadedBytes,
            snapshots.last?.totalBytes,
            "«скачано X из Y» — один и тот же объём, без 27 из 28"
        )
        for (earlier, later) in zip(snapshots, snapshots.dropFirst()) {
            XCTAssertGreaterThanOrEqual(later.downloadedBytes, earlier.downloadedBytes, "байты не убывают")
            XCTAssertGreaterThanOrEqual(later.fraction, earlier.fraction, "проценты не убывают")
        }
    }

    /// Этапы названы, а не спрятаны за процентом (`t_6d0e7bb4`): после слоёв
    /// приходит «проверка digest», и только потом «скачано».
    func testVerifyingStageComesBeforeDone() async throws {
        serveImage(layer: Data(repeating: 0x5A, count: 4096))
        let box = SnapshotBox()
        _ = try await makeClient().pull(reference: reference, into: layout) { box.append($0) }

        let phases = box.snapshots.map(\.phase)
        XCTAssertTrue(phases.contains(.verifying), "этап проверки digest должен быть назван")
        XCTAssertEqual(phases.last, .registering)
        let verifying = phases.firstIndex(of: .verifying) ?? Int.max
        let done = phases.firstIndex(of: .registering) ?? Int.min
        XCTAssertLessThan(verifying, done, "проверка — до «скачано», а не после")
    }

    /// Скорость и остаток доезжают до снимков прогресса. Время подменено:
    /// каждый тик — секунда, поэтому оценка детерминирована.
    func testProgressCarriesSpeedAndRemainingTime() async throws {
        let layer = Data(repeating: 0x33, count: 8192)
        serveImage(layer: layer)
        let clock = TickingClock(Date(timeIntervalSince1970: 1_700_000_000))
        let client = RegistryClient(transport: transport, now: clock.tick)
        let box = SnapshotBox()
        _ = try await client.pull(reference: reference, into: layout) { box.append($0) }

        let estimated = box.snapshots.filter(\.hasEstimate)
        XCTAssertFalse(estimated.isEmpty, "у прогресса должна быть скорость и остаток")
        XCTAssertGreaterThan(estimated.last?.bytesPerSecond ?? 0, 0)
        XCTAssertNotNil(estimated.last?.secondsRemaining)
        // Проценты по-прежнему только вверх, даже с оценками внутри.
        for (earlier, later) in zip(box.snapshots, box.snapshots.dropFirst()) {
            XCTAssertGreaterThanOrEqual(later.fraction, earlier.fraction)
        }
    }

    func testManifestListChoosesArm64() async throws {
        let armLayer = Data(repeating: 0x11, count: 32)
        let amdLayer = Data(repeating: 0x22, count: 32)
        let arm = manifestDocument(layer: armLayer)
        let amd = manifestDocument(layer: amdLayer)

        let index = Self.indexJSON(children: [
            (digest: amd.digest, size: amd.size, architecture: "amd64"),
            (digest: arm.digest, size: arm.size, architecture: "arm64"),
        ])
        transport.routes[manifestPath] = RegistryResponse(
            status: 200,
            headers: ["Content-Type": "application/vnd.oci.image.index.v1+json"],
            body: index
        )
        transport.routes["/v2/nginx/manifests/\(arm.digest)"] = RegistryResponse(
            status: 200,
            headers: ["Content-Type": "application/vnd.oci.image.manifest.v1+json"],
            body: arm.body
        )
        transport.routes["/v2/nginx/manifests/\(amd.digest)"] = RegistryResponse(
            status: 200,
            headers: ["Content-Type": "application/vnd.oci.image.manifest.v1+json"],
            body: amd.body
        )

        _ = try await makeClient().pull(reference: reference, into: layout)

        XCTAssertTrue(layout.hasBlob(arm.layerDigest), "слой arm64 должен быть скачан")
        XCTAssertFalse(layout.hasBlob(amd.layerDigest), "слой amd64 качать незачем")
    }

    func testAmd64OnlyIsRejectedBeforeDownload() async throws {
        let amd = manifestDocument(layer: Data(repeating: 0x33, count: 32))
        let index = Self.indexJSON(children: [(digest: amd.digest, size: amd.size, architecture: "amd64")])
        transport.routes[manifestPath] = RegistryResponse(
            status: 200,
            headers: ["Content-Type": "application/vnd.oci.image.index.v1+json"],
            body: index
        )

        do {
            _ = try await makeClient().pull(reference: reference, into: layout)
            XCTFail("образ только под amd64 должен быть отклонён")
        } catch {
            // Отказ словами, а не сырым JSON: видно архитектуру и что делать.
            let failure = try XCTUnwrap(error as? ServiceDraftError)
            XCTAssertEqual(failure.message.key, "service.draft.architecture")
            XCTAssertEqual(failure.message.values.last, .text("amd64"))
            XCTAssertTrue(try XCTUnwrap(failure.message.values.first?.placeholder).contains(reference))
        }
        XCTAssertTrue(transport.downloads.isEmpty, "до скачивания слоёв дело доходить не должно")
        XCTAssertTrue(try layout.images().isEmpty)
    }

    func testDigestMismatchRemovesPartialBlob() async throws {
        let good = Data(repeating: 0x44, count: 64)
        let layerDigest = serveImage(layer: good)
        // Реестр отдал не то, что обещал в манифесте.
        transport.blobs[layerDigest] = Data(repeating: 0x45, count: 64)

        do {
            _ = try await makeClient().pull(reference: reference, into: layout)
            XCTFail("несовпадение digest должно быть ошибкой")
        } catch let error as RegistryError {
            guard case .digestMismatch = error else {
                return XCTFail("ожидали digestMismatch, получили \(error)")
            }
        }
        XCTAssertFalse(layout.hasBlob(layerDigest))
        let temporary = try FileManager.default.contentsOfDirectory(atPath: layout.temporaryDirectory.path)
        XCTAssertTrue(temporary.isEmpty, "недокачанный слой остался: \(temporary)")
        // Образ в индекс не попал: битый слой не должен выглядеть скачанным.
        XCTAssertTrue(try layout.images().isEmpty)
    }

    func testRateLimitIsAHumanText() async throws {
        transport.routes["/v2/"] = RegistryResponse(status: 429, headers: [:], body: Data())
        do {
            _ = try await makeClient().pull(reference: reference, into: layout)
            XCTFail("429 должен быть ошибкой")
        } catch let error as RegistryError {
            let text = error.message.text(
                using: StringsCatalog.bundled(),
                language: StringsCatalog.sourceLanguage
            )
            XCTAssertEqual(
                text,
                "реестр «registry.example.test» ограничил скачивания — войдите в него или попробуйте позже"
            )
        }
    }

    func testInterruptedLayerIsRetried() async throws {
        let layer = Data(repeating: 0x55, count: 96)
        let layerDigest = serveImage(layer: layer)
        transport.interrupts[layerDigest] = 1

        _ = try await makeClient().pull(reference: reference, into: layout)

        XCTAssertTrue(layout.hasBlob(layerDigest))
        let attempts = transport.downloads.filter { $0.url.path.hasSuffix(layerDigest) }
        XCTAssertEqual(attempts.count, 2, "после обрыва должен быть повтор")
    }

    // MARK: - Сборка манифестов

    private struct Document {
        let body: Data
        let digest: String
        let size: Int64
        let layerDigest: String
    }

    private func manifestDocument(layer: Data) -> Document {
        let config = ImageLayoutTests.configJSON(architecture: "arm64")
        let configDigest = SHA256.digest(of: config)
        let layerDigest = SHA256.digest(of: layer)
        let body = ImageLayoutTests.manifestJSON(
            config: (configDigest, Int64(config.count)),
            layers: [(layerDigest, Int64(layer.count))]
        )
        transport.blobs[configDigest] = config
        transport.blobs[layerDigest] = layer
        return Document(body: body, digest: SHA256.digest(of: body), size: Int64(body.count), layerDigest: layerDigest)
    }

    private static func indexJSON(children: [(digest: String, size: Int64, architecture: String)]) -> Data {
        let object: [String: Any] = [
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.index.v1+json",
            "manifests": children.map { child in
                [
                    "mediaType": "application/vnd.oci.image.manifest.v1+json",
                    "digest": child.digest,
                    "size": child.size,
                    "platform": ["os": "linux", "architecture": child.architecture],
                ]
            },
        ]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }
}

/// Снимки прогресса из `@Sendable` замыкания: собираем в один список.
final class SnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PullProgress] = []

    func append(_ snapshot: PullProgress) {
        lock.lock()
        storage.append(snapshot)
        lock.unlock()
    }

    var snapshots: [PullProgress] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// Реестр-подделка: ответы по путям, блобы по digest, обрывы по счётчику.
final class FakeRegistryTransport: RegistryTransport, @unchecked Sendable {
    var routes: [String: RegistryResponse] = [:]
    var blobs: [String: Data] = [:]
    /// digest → сколько раз оборвать передачу до полного успеха.
    var interrupts: [String: Int] = [:]
    /// путь → сколько раз оборвать запрос (обрыв связи, не ответ реестра).
    var getInterrupts: [String: Int] = [:]
    private(set) var requests: [RegistryRequest] = []
    private(set) var downloads: [RegistryRequest] = []

    /// Сколько раз спрашивали путь: по нему видно, был ли повтор. Хвостовой
    /// слэш не считается — Foundation сохраняет его по-разному.
    func requestCount(_ path: String) -> Int {
        func normalize(_ text: String) -> String {
            var value = text
            while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
            return value
        }
        return requests.filter { normalize($0.url.path) == normalize(path) }.count
    }

    func get(_ request: RegistryRequest) async throws -> RegistryResponse {
        requests.append(request)
        if let remaining = getInterrupts[request.url.path], remaining > 0 {
            getInterrupts[request.url.path] = remaining - 1
            throw RegistryTransferInterrupted(reason: "тест: связь оборвалась")
        }
        if let response = route(request.url.path) { return response }
        if let digest = Self.digest(from: request.url.path), let data = blobs[digest] {
            return RegistryResponse(status: 200, headers: [:], body: data)
        }
        return RegistryResponse(status: 404, headers: [:], body: Data())
    }

    /// `/v2/` и `/v2` — один и тот же запрос: Foundation на разных платформах
    /// сохраняет хвостовой слэш по-разному.
    private func route(_ path: String) -> RegistryResponse? {
        if let response = routes[path] { return response }
        if path.hasSuffix("/"), let response = routes[String(path.dropLast())] { return response }
        if let response = routes[path + "/"] { return response }
        return nil
    }

    func download(
        _ request: RegistryRequest,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> RegistryResponse {
        downloads.append(request)
        // Отказ по адресу слоя (401/429) — ответ реестра, а не данные.
        if let response = route(request.url.path), response.status != 200 { return response }
        guard let digest = Self.digest(from: request.url.path), let data = blobs[digest] else {
            return RegistryResponse(status: 404, headers: [:], body: Data())
        }
        if let remaining = interrupts[digest], remaining > 0 {
            interrupts[digest] = remaining - 1
            // Половина слоя доехала, потом связь пропала.
            onChunk(Data(data.prefix(max(data.count / 2, 1))))
            throw RegistryTransferInterrupted(reason: "тест: связь оборвалась")
        }
        onChunk(data)
        return RegistryResponse(status: 200, headers: [:], body: Data())
    }

    private static func digest(from path: String) -> String? {
        guard let range = path.range(of: "/blobs/") else { return nil }
        let digest = String(path[range.upperBound...])
        return digest.isEmpty ? nil : digest
    }
}
