// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

private struct FakeTransport: DockerTransport {
    var responses: [DockerRequest: DockerResponse]
    var recorded: [DockerRequest] = []

    func send(_ request: DockerRequest) async throws -> DockerResponse {
        guard let response = responses[request] else {
            return DockerResponse(status: 404, body: Data("not found".utf8))
        }
        return response
    }
}

final class DockerClientTests: XCTestCase {
    func testContainerListDecoding() async throws {
        let json = """
        [{"Id":"abc123","Names":["/web"],"Image":"nginx:alpine","State":"running","Status":"Up 5 minutes","Labels":{"stead.project":"shop"}}]
        """
        let request = DockerRequest(method: "GET", path: "/containers/json", query: ["all": "1"])
        let transport = FakeTransport(
            responses: [request: DockerResponse(status: 200, body: Data(json.utf8))]
        )
        let client = DockerClient(transport: transport)
        let containers = try await client.listContainers()
        XCTAssertEqual(containers.count, 1)
        XCTAssertEqual(containers.first?.displayName, "web")
        XCTAssertEqual(containers.first?.state, .running)
        XCTAssertEqual(containers.first?.labels["stead.project"], "shop")
    }

    func testStatsDecodingComputesCPUPercent() throws {
        let json = """
        {
          "id": "abc",
          "memory_stats": {"usage": 52428800, "limit": 268435456},
          "cpu_stats": {"cpu_usage": {"total_usage": 200000000}, "system_cpu_usage": 2000000000},
          "precpu_stats": {"cpu_usage": {"total_usage": 100000000}, "system_cpu_usage": 1000000000}
        }
        """
        let stats = try JSONDecoder().decode(ContainerStats.self, from: Data(json.utf8))
        XCTAssertEqual(stats.containerID, "abc")
        XCTAssertEqual(stats.memoryUsageBytes, 52_428_800)
        XCTAssertEqual(stats.memoryLimitBytes, 268_435_456)
        XCTAssertEqual(stats.cpuPercent, 10, accuracy: 0.001)
    }

    func testLogsDemultiplexing() {
        var data = Data()
        for text in ["hello\n", "world\n"] {
            let payload = Data(text.utf8)
            data.append(contentsOf: [1, 0, 0, 0])
            let size = UInt32(payload.count)
            data.append(contentsOf: [
                UInt8((size >> 24) & 0xff), UInt8((size >> 16) & 0xff),
                UInt8((size >> 8) & 0xff), UInt8(size & 0xff)
            ])
            data.append(payload)
        }
        XCTAssertEqual(DockerClient.demultiplexLogs(data), "hello\nworld\n")
    }

    func testCreateRequestEncodesHostConfig() throws {
        let request = CreateContainerRequest(
            image: "nginx:alpine",
            environment: ["A=1"],
            hostConfig: .init(
                memoryBytes: 64_000_000,
                portBindings: ["80/tcp": [.init(hostPort: "8082")]],
                restartPolicy: .init(name: "unless-stopped")
            ),
            labels: ["stead.project": "shop"]
        )
        let data = try JSONEncoder().encode(request)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["Image"] as? String, "nginx:alpine")
        XCTAssertEqual(json["Env"] as? [String], ["A=1"])
        let host = try XCTUnwrap(json["HostConfig"] as? [String: Any])
        XCTAssertEqual(host["Memory"] as? Int64, 64_000_000)
        let bindings = try XCTUnwrap(host["PortBindings"] as? [String: Any])
        XCTAssertNotNil(bindings["80/tcp"])
        let policy = try XCTUnwrap(host["RestartPolicy"] as? [String: Any])
        XCTAssertEqual(policy["Name"] as? String, "unless-stopped")
    }

    func testCreateVolumeSendsJSONContentType() async throws {
        // Демон отвечает `400 unsupported Content-Type header ... must be
        // application/json`, если тело уходит без заголовка. Транспорт в тесте
        // отвечает только на запрос с точным набором заголовков, поэтому
        // сравнение запроса и есть проверка заголовка.
        let expected = DockerRequest(
            method: "POST",
            path: "/volumes/create",
            body: Data(#"{"Name":"data"}"#.utf8),
            headers: ["Content-Type": "application/json"]
        )
        let transport = FakeTransport(
            responses: [expected: DockerResponse(status: 201, body: Data(#"{"Name":"data"}"#.utf8))]
        )
        let client = DockerClient(transport: transport)
        let volume = try await client.createVolume(name: "data")
        XCTAssertEqual(volume.name, "data")
    }

    func testImagePlatformIsAskedBeforeDownload() async throws {
        // Реестр отвечает списком вариантов: спрашиваем манифест, а не слои.
        let expected = DockerRequest(method: "GET", path: "/distribution/hello-world:latest/json")
        let body = Data(
            #"{"Platforms":[{"architecture":"amd64","os":"linux"},{"architecture":"arm64","os":"linux"}]}"#.utf8
        )
        let transport = FakeTransport(responses: [expected: DockerResponse(status: 200, body: body)])
        let client = DockerClient(transport: transport)
        let platforms = try await client.imagePlatform(reference: "hello-world:latest")
        XCTAssertEqual(platforms?.runsOnPhone, true)
    }

    func testImagePlatformIsNilWhenRegistryDoesNotAnswer() async throws {
        // Старый API, закрытый реестр, нет образа — проверять нечем, и это не
        // повод останавливать скачивание: демон ответил 404.
        let transport = FakeTransport(responses: [:])
        let client = DockerClient(transport: transport)
        let platforms = try await client.imagePlatform(reference: "nginx:alpine")
        XCTAssertNil(platforms)
    }

    func testPullAsksForARM64Variant() async throws {
        // У busybox манифест-список: без `platform` демон волен взять вариант по
        // своей сборке, и на телефоне оказывался amd64-образ — он падал с
        // `exec format error`. Вариант выбирается из манифеста, а не «первый
        // попавшийся», поэтому параметр обязан быть в запросе.
        let expected = DockerRequest(
            method: "POST",
            path: "/images/create",
            query: ["fromImage": "busybox", "tag": "latest", "platform": "linux/arm64"]
        )
        let transport = FakeTransport(
            responses: [expected: DockerResponse(status: 200, body: Data(#"{"status":"ok"}"#.utf8))]
        )
        let client = DockerClient(transport: transport)
        try await client.pullImage(reference: "busybox:latest")
    }

    func testPingFailureSurfacesStatus() async {
        let transport = FakeTransport(responses: [:])
        let client = DockerClient(transport: transport)
        do {
            try await client.ping()
            XCTFail("ожидалась ошибка")
        } catch let error as DockerClientError {
            guard case .unexpectedStatus(let code, _) = error else {
                return XCTFail("неожиданная ошибка \(error)")
            }
            XCTAssertEqual(code, 404)
        } catch {
            XCTFail("неожиданная ошибка \(error)")
        }
    }
}

final class CatalogTests: XCTestCase {
    func testBundledCatalogIsValidAndEmpty() throws {
        let catalog = try Catalog.bundled()
        // Каталог пуст намеренно: свои сервисы пользователь добавляет кнопкой «+».
        // Пустой каталог должен оставаться валидным, а не падать при загрузке.
        XCTAssertTrue(catalog.services.isEmpty)
        XCTAssertNoThrow(try catalog.validate())
    }

    func testCatalogRejectsMissingARM64() {
        let yaml = """
        services:
          - id: amd
            title: AMD only
            summary: ""
            image: amd64/only:latest
            category: web
            ports: ["8080:80"]
            memory_limit_mb: 32
            architectures: ["linux/amd64"]
        """
        XCTAssertThrowsError(try Catalog.load(yaml: yaml)) { error in
            XCTAssertEqual(error as? CatalogError, .noARM64("amd"))
        }
    }

    func testCatalogRejectsDuplicateHostPort() {
        let yaml = """
        services:
          - id: a
            title: A
            summary: ""
            image: nginx:alpine
            category: web
            ports: ["8080:80"]
            memory_limit_mb: 32
          - id: b
            title: B
            summary: ""
            image: nginx:alpine
            category: web
            ports: ["8080:81"]
            memory_limit_mb: 32
        """
        XCTAssertThrowsError(try Catalog.load(yaml: yaml)) { error in
            XCTAssertEqual(error as? CatalogError, .duplicateHostPort("b", 8080))
        }
    }

    func testFittingRespectsBudget() throws {
        let yaml = """
        services:
          - id: light
            title: Light
            summary: ""
            image: nginx:alpine
            category: web
            ports: ["8080:80"]
            memory_limit_mb: 64
          - id: heavy
            title: Heavy
            summary: ""
            image: nginx:alpine
            category: web
            ports: ["8081:80"]
            memory_limit_mb: 900
        """
        let catalog = try Catalog.load(yaml: yaml)
        let small = catalog.fitting(in: SectionBudget(guestMemoryMB: 512))
        XCTAssertEqual(small.map(\.id), ["light"])
        let roomy = catalog.fitting(in: SectionBudget(guestMemoryMB: 1024))
        XCTAssertEqual(Set(roomy.map(\.id)), ["light"])
    }
}

final class PortMappingTests: XCTestCase {
    func testForms() throws {
        XCTAssertEqual(try PortMapping.parse("80"), PortMapping(hostPort: 80, containerPort: 80))
        XCTAssertEqual(try PortMapping.parse("8080:80"), PortMapping(hostPort: 8080, containerPort: 80))
        XCTAssertEqual(
            try PortMapping.parse("127.0.0.1:8080:80/udp"),
            PortMapping(hostIP: "127.0.0.1", hostPort: 8080, containerPort: 80, proto: .udp)
        )
    }

    func testRejectsRangesAndGarbage() {
        XCTAssertThrowsError(try PortMapping.parse("8000-8010:80"))
        XCTAssertThrowsError(try PortMapping.parse("http:80"))
        XCTAssertThrowsError(try PortMapping.parse("8080:80/sctp"))
        XCTAssertThrowsError(try PortMapping.parse("0"))
    }

    func testDescriptionRoundTrip() throws {
        let mapping = try PortMapping.parse("127.0.0.1:8080:80/tcp")
        XCTAssertEqual(mapping.description, "127.0.0.1:8080:80")
    }
}

/// Транспорт, который сначала рвёт передачу, а потом отдаёт ответ: так ведёт
/// себя hostfwd под эмуляцией на крупных образах.
private final class FlakyTransport: DockerTransport, @unchecked Sendable {
    private let failures: [Error]
    private let success: DockerResponse
    private(set) var calls = 0

    init(failures: [Error], success: DockerResponse) {
        self.failures = failures
        self.success = success
    }

    func send(_ request: DockerRequest) async throws -> DockerResponse {
        calls += 1
        if calls <= failures.count { throw failures[calls - 1] }
        return success
    }

    func stream(
        _ request: DockerRequest,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> DockerResponse {
        calls += 1
        if calls <= failures.count { throw failures[calls - 1] }
        onChunk(success.body)
        return success
    }
}

/// Запоминает, с какими номерами попыток клиент просил паузу: сам `Task.sleep`
/// в проверках не нужен, а «пауза между повторами вообще была» — нужно.
private final class PauseRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Int] = []

    func record(_ attempt: Int) {
        lock.lock()
        defer { lock.unlock() }
        seen.append(attempt)
    }

    var attempts: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }
}

/// Проверки повторов не спят: пауза между попытками — параметр клиента
/// (`DockerClient(retryPause:)`), в приложении это 2 и 4 секунды, здесь ноль.
private func fastRetryClient(_ transport: DockerTransport, pauses: PauseRecorder? = nil) -> DockerClient {
    DockerClient(transport: transport) { attempt in
        pauses?.record(attempt)
        return .zero
    }
}

final class PullRetryTests: XCTestCase {
    func testPullRetriesAfterTimeout() async throws {
        let transport = FlakyTransport(
            failures: [URLError(.timedOut), URLError(.networkConnectionLost)],
            success: DockerResponse(status: 200, body: Data("{\"status\":\"done\"}".utf8))
        )
        let client = fastRetryClient(transport)
        try await client.pullImage(reference: "ubuntu:latest")
        XCTAssertEqual(transport.calls, 3, "два обрыва должны быть пережиты повтором")
    }

    func testPullPausesBeforeEveryRetry() async throws {
        let pauses = PauseRecorder()
        let transport = FlakyTransport(
            failures: [URLError(.timedOut), URLError(.networkConnectionLost)],
            success: DockerResponse(status: 200, body: Data())
        )
        try await fastRetryClient(transport, pauses: pauses).pullImage(reference: "ubuntu:latest")
        XCTAssertEqual(pauses.attempts, [1, 2], "пауза растёт: номер попытки перед каждым повтором")
    }

    func testPullGivesUpAfterThreeAttempts() async {
        let transport = FlakyTransport(
            failures: [URLError(.timedOut), URLError(.timedOut), URLError(.timedOut)],
            success: DockerResponse(status: 200, body: Data())
        )
        let client = fastRetryClient(transport)
        do {
            try await client.pullImage(reference: "ubuntu:latest")
            XCTFail("третий таймаут должен остаться ошибкой")
        } catch {
            XCTAssertEqual(transport.calls, 3)
            XCTAssertTrue(DockerClient.isInterruptedTransfer(error))
        }
    }

    func testPullDoesNotRetryRefusal() async {
        let transport = FlakyTransport(
            failures: [URLError(.cancelled)],
            success: DockerResponse(status: 200, body: Data())
        )
        let client = fastRetryClient(transport)
        do {
            try await client.pullImage(reference: "ubuntu:latest")
            XCTFail("отмена не должна превращаться в успех")
        } catch {
            XCTAssertEqual(transport.calls, 1, "отмену пользователя повторять нельзя")
        }
    }

    func testInterruptedTransferRecognisesTimeoutOnly() {
        XCTAssertTrue(DockerClient.isInterruptedTransfer(URLError(.timedOut)))
        XCTAssertTrue(DockerClient.isInterruptedTransfer(URLError(.networkConnectionLost)))
        XCTAssertFalse(DockerClient.isInterruptedTransfer(URLError(.cancelled)))
        XCTAssertFalse(DockerClient.isInterruptedTransfer(DockerClientError.emptyResponse))
    }
}

/// Источник кусков тела для тестов: забирает по одному и забывает.
private final class ChunkSource: @unchecked Sendable {
    private var chunks: [Data]

    init(_ chunks: [Data]) {
        self.chunks = chunks
    }

    func next() -> Data? {
        guard !chunks.isEmpty else { return nil }
        return chunks.removeFirst()
    }
}

/// Подделка транспорта, который умеет отправлять тело кусками: настоящий
/// `LoopbackDockerTransport` на Linux не собрать (FoundationNetworking), а
/// проверить разбор ответа и подсчёт байт нужно.
private final class FakeUploadTransport: DockerUploading, @unchecked Sendable {
    private(set) var request: DockerRequest?
    private(set) var sentBytes = 0
    private(set) var chunks = 0
    private let response: DockerResponse?

    init(response: DockerResponse?) {
        self.response = response
    }

    func send(_ request: DockerRequest) async throws -> DockerResponse {
        DockerResponse(status: 404, body: Data())
    }

    func upload(
        _ request: DockerRequest,
        body: DockerBody,
        onSent: @escaping @Sendable (Int64) -> Void
    ) async throws -> DockerResponse {
        self.request = request
        var sent: Int64 = 0
        while let chunk = try body.next() {
            chunks += 1
            sent += Int64(chunk.count)
            onSent(sent)
        }
        sentBytes = Int(sent)
        guard let response else { throw URLError(.cannotConnectToHost) }
        return response
    }
}

/// Транспорт, который не замечает отмену до конца передачи: так ведёт себя
/// URLSession, если отмена пришла, когда ответ уже собирался.
private final class SlowUploadTransport: DockerUploading, @unchecked Sendable {
    func send(_ request: DockerRequest) async throws -> DockerResponse {
        DockerResponse(status: 404, body: Data())
    }

    func upload(
        _ request: DockerRequest,
        body: DockerBody,
        onSent: @escaping @Sendable (Int64) -> Void
    ) async throws -> DockerResponse {
        _ = try body.next()
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return DockerResponse(
            status: 200,
            body: Data(#"{"stream":"Loaded image: nginx:alpine\n"}"#.utf8)
        )
    }
}

/// `POST /images/load`: тело кусками, ответ — NDJSON.
final class ImageLoadTests: XCTestCase {
    private func makeBody(_ chunks: [Data]) -> DockerBody {
        let source = ChunkSource(chunks)
        let total = chunks.reduce(Int64(0)) { $0 + Int64($1.count) }
        return DockerBody(contentLength: total, next: { source.next() })
    }

    func testLoadedImageLinesBecomeReferences() async throws {
        let ndjson = """
        {"stream":"Loading layer 1\\n"}
        {"stream":"Loaded image: nginx:alpine\\n"}
        {"stream":"Loaded image: nginx:latest\\n"}

        """
        let transport = FakeUploadTransport(
            response: DockerResponse(status: 200, body: Data(ndjson.utf8))
        )
        let client = DockerClient(transport: transport)
        let body = makeBody([Data(repeating: 0x41, count: 1000), Data(repeating: 0x42, count: 500)])

        let fractions = DoubleBox()
        let loaded = try await client.loadImage(body: body) { snapshot in
            if let fraction = snapshot.fraction { fractions.append(fraction) }
        }

        XCTAssertEqual(loaded, ["nginx:alpine", "nginx:latest"])
        XCTAssertEqual(transport.request?.path, "/images/load")
        XCTAssertEqual(transport.request?.method, "POST")
        XCTAssertEqual(transport.request?.query["quiet"], "1")
        XCTAssertEqual(transport.request?.headers["Content-Type"], "application/x-tar")
        // Оба куска ушли, и сумма — ровно длина тела: прогресс считается по ней.
        XCTAssertEqual(transport.chunks, 2)
        XCTAssertEqual(transport.sentBytes, 1500)
        XCTAssertEqual(fractions.last, 1)
    }

    func testDaemonErrorInsideNDJSONIsAnError() async throws {
        // `docker load` при битом архиве отвечает 500, а причину пишет строкой.
        let body = Data(
            #"{"errorDetail":{"message":"invalid tar header"},"error":"invalid tar header"}"#.utf8
        )
        let transport = FakeUploadTransport(response: DockerResponse(status: 500, body: body))
        let client = DockerClient(transport: transport)
        do {
            _ = try await client.loadImage(body: makeBody([Data("tar".utf8)]))
            XCTFail("отказ демона не должен выглядеть успехом")
        } catch let error as DockerClientError {
            guard case .unexpectedStatus(let code, let message) = error else {
                return XCTFail("ожидали unexpectedStatus, получили \(error)")
            }
            XCTAssertEqual(code, 500)
            XCTAssertEqual(message, "invalid tar header")
        }
    }

    func testErrorLineUnder200IsAnError() async throws {
        // Бывает и так: код 200, а в потоке — отказ. Проверять только код
        // значит записать образ в «загруженные», которого в движке нет.
        let ndjson = #"{"stream":"Loaded image: nginx:alpine\n"}"# + "\n"
            + #"{"error":"no space left on device"}"#
        let transport = FakeUploadTransport(response: DockerResponse(status: 200, body: Data(ndjson.utf8)))
        let client = DockerClient(transport: transport)
        do {
            _ = try await client.loadImage(body: makeBody([Data("tar".utf8)]))
            XCTFail("ошибка в потоке не должна теряться")
        } catch let error as DockerClientError {
            guard case .unexpectedStatus(_, let message) = error else {
                return XCTFail("ожидали unexpectedStatus, получили \(error)")
            }
            XCTAssertEqual(message, "no space left on device")
        }
    }

    func testCancelledStreamIsNotLoaded() async throws {
        let client = DockerClient(transport: SlowUploadTransport())
        let gate = AsyncGate()
        let body = DockerBody(
            contentLength: 1000,
            next: {
                if gate.isOpen { return nil }
                gate.open()
                return Data(repeating: 0x41, count: 500)
            }
        )
        let task = Task { try await client.loadImage(body: body) }
        // Дождаться, что первый кусок ушёл: иначе отмена придёт до начала.
        await gate.wait()
        task.cancel()
        do {
            let loaded = try await task.value
            XCTFail("отмена не должна оставлять «загружено»: \(loaded)")
        } catch {
            XCTAssertTrue(error is CancellationError, "ожидали отмену, получили \(error)")
        }
    }
}

/// Сборщик долей из замыкания прогресса: оно `@Sendable`, и обычный `var`
/// рядом с ним Swift 6 не пропускает.
private final class DoubleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []

    func append(_ value: Double) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var last: Double? {
        lock.lock()
        defer { lock.unlock() }
        return values.last
    }
}

/// Флажок «отдача началась»: тесту нужно знать момент, когда поток реально
/// тронулся, а не спать вслепую.
private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private let ready = DispatchSemaphore(value: 0)

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return opened
    }

    func open() {
        lock.lock()
        let first = !opened
        opened = true
        lock.unlock()
        if first { ready.signal() }
    }

    func wait() async {
        let semaphore = ready
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                semaphore.wait()
                continuation.resume()
            }
        }
    }
}
