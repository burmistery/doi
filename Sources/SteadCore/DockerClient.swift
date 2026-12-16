import Foundation

/// Запрос к Docker Engine API через loopback-порт QEMU.
public struct DockerRequest: Hashable, Sendable {
    public var method: String
    public var path: String
    public var query: [String: String]
    public var body: Data?
    public var headers: [String: String]

    public init(
        method: String,
        path: String,
        query: [String: String] = [:],
        body: Data? = nil,
        headers: [String: String] = [:]
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.body = body
        self.headers = headers
    }
}

public struct DockerResponse: Equatable, Sendable {
    public var status: Int
    public var body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

/// Транспорт Docker API. В приложении — `LoopbackDockerTransport` на loopback
/// порту QEMU; в тестах на Linux — поддельный транспорт без сети.
public protocol DockerTransport: Sendable {
    func send(_ request: DockerRequest) async throws -> DockerResponse

    /// Отправка с телом из файла: образ для `POST /images/load` весит десятки и
    /// сотни мегабайт, поэтому его нельзя читать в память целиком.
    func sendFile(_ request: DockerRequest, fileAt url: URL) async throws -> DockerResponse

    /// Потоковая отправка: `onChunk` вызывается по мере прихода данных.
    /// Нужна для прогресса скачивания образа: Docker пишет строки JSON по мере
    /// загрузки слоёв.
    func stream(
        _ request: DockerRequest,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> DockerResponse
}

public extension DockerTransport {
    func sendFile(_ request: DockerRequest, fileAt url: URL) async throws -> DockerResponse {
        var withBody = request
        withBody.body = try Data(contentsOf: url)
        return try await send(withBody)
    }

    func stream(
        _ request: DockerRequest,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> DockerResponse {
        let response = try await send(request)
        onChunk(response.body)
        return response
    }
}

public enum DockerClientError: Error, Equatable, CustomStringConvertible {
    case unexpectedStatus(code: Int, message: String)
    case decoding(String)
    case emptyResponse

    public var description: String {
        switch self {
        case .unexpectedStatus(let code, let message):
            let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? "Docker ответил \(code)" : "Docker ответил \(code): \(clean)"
        case .decoding(let message):
            return "не удалось разобрать ответ Docker: \(message)"
        case .emptyResponse:
            return "Docker вернул пустой ответ"
        }
    }
}

/// Порт контейнера из `GET /containers/json`.
public struct DockerPort: Equatable, Sendable {
    public var privatePort: Int
    public var publicPort: Int?
    public var type: String

    public init(privatePort: Int, publicPort: Int? = nil, type: String = "tcp") {
        self.privatePort = privatePort
        self.publicPort = publicPort
        self.type = type
    }
}

/// Контейнер из `GET /containers/json?all=1`.
public struct DockerContainer: Equatable, Sendable {
    public var id: String
    public var names: [String]
    public var image: String
    public var state: String
    public var status: String
    public var ports: [DockerPort]

    public init(
        id: String,
        names: [String],
        image: String,
        state: String,
        status: String = "",
        ports: [DockerPort] = []
    ) {
        self.id = id
        self.names = names
        self.image = image
        self.state = state
        self.status = status
        self.ports = ports
    }

    public var displayName: String {
        names.first.map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 } ?? String(id.prefix(12))
    }

    public var isRunning: Bool { state == "running" || state == "restarting" }

    public var publicPorts: [Int] {
        ports.compactMap(\.publicPort)
    }

    public var portSummary: String {
        let published = ports.compactMap { port -> String? in
            guard let publicPort = port.publicPort else { return nil }
            return "\(publicPort)→\(port.privatePort)/\(port.type)"
        }
        return published.joined(separator: ", ")
    }
}

/// Тело `POST /containers/create`.
public struct DockerCreateContainerRequest: Codable, Equatable, Sendable {
    public struct PortBinding: Codable, Equatable, Sendable {
        public var hostIP: String
        public var hostPort: String

        public init(hostIP: String = "0.0.0.0", hostPort: String) {
            self.hostIP = hostIP
            self.hostPort = hostPort
        }

        enum CodingKeys: String, CodingKey {
            case hostIP = "HostIp"
            case hostPort = "HostPort"
        }
    }

    public struct RestartPolicy: Codable, Equatable, Sendable {
        public var name: String
        public var maximumRetryCount: Int

        public init(name: String, maximumRetryCount: Int = 0) {
            self.name = name
            self.maximumRetryCount = maximumRetryCount
        }

        enum CodingKeys: String, CodingKey {
            case name = "Name"
            case maximumRetryCount = "MaximumRetryCount"
        }
    }

    public struct HostConfig: Codable, Equatable, Sendable {
        public var portBindings: [String: [PortBinding]]?
        public var restartPolicy: RestartPolicy?

        public init(
            portBindings: [String: [PortBinding]]? = nil,
            restartPolicy: RestartPolicy? = nil
        ) {
            self.portBindings = portBindings
            self.restartPolicy = restartPolicy
        }

        enum CodingKeys: String, CodingKey {
            case portBindings = "PortBindings"
            case restartPolicy = "RestartPolicy"
        }
    }

    public var image: String
    public var cmd: [String]?
    public var entrypoint: [String]?
    public var exposedPorts: [String: [String: String]]?
    public var hostConfig: HostConfig?

    public init(
        image: String,
        cmd: [String]? = nil,
        entrypoint: [String]? = nil,
        exposedPorts: [String: [String: String]]? = nil,
        hostConfig: HostConfig? = nil
    ) {
        self.image = image
        self.cmd = cmd
        self.entrypoint = entrypoint
        self.exposedPorts = exposedPorts
        self.hostConfig = hostConfig
    }

    enum CodingKeys: String, CodingKey {
        case image = "Image"
        case cmd = "Cmd"
        case entrypoint = "Entrypoint"
        case exposedPorts = "ExposedPorts"
        case hostConfig = "HostConfig"
    }
}

/// Прогресс `POST /images/create`.
public struct DockerPullProgress: Equatable, Sendable {
    public var downloadedBytes: Int64
    public var totalBytes: Int64
    public var fraction: Double
    public var layersDone: Int
    public var layersKnown: Int
    public var statusText: String

    public init(
        downloadedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        fraction: Double = 0,
        layersDone: Int = 0,
        layersKnown: Int = 0,
        statusText: String = ""
    ) {
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.fraction = fraction
        self.layersDone = layersDone
        self.layersKnown = layersKnown
        self.statusText = statusText
    }
}

/// Клиент Docker Engine API: образы, скачивание, контейнеры.
public struct DockerClient: Sendable {
    private let transport: DockerTransport

    public init(transport: DockerTransport) {
        self.transport = transport
    }

    public func ping() async throws {
        let response = try await transport.send(DockerRequest(method: "GET", path: "/_ping"))
        guard response.status == 200 else {
            throw DockerClientError.unexpectedStatus(
                code: response.status,
                message: String(data: response.body, encoding: .utf8) ?? ""
            )
        }
    }

    public func listImages() async throws -> [DockerImage] {
        let response = try await transport.send(DockerRequest(method: "GET", path: "/images/json"))
        try expectSuccess(response)
        guard let images = DockerProbe.parseImages(String(decoding: response.body, as: UTF8.self)) else {
            throw DockerClientError.decoding("список образов")
        }
        return images
    }

    /// Скачать образ. Демон пишет NDJSON-строки прогресса; ошибки приходят
    /// внутри потока даже при HTTP 200, поэтому строки разбираются на лету.
    public func pullImage(
        reference: String,
        platform: String = "linux/arm64",
        progress: (@Sendable (DockerPullProgress) -> Void)? = nil
    ) async throws {
        var lastError: Error?
        for attempt in 1...3 {
            do {
                try await pullOnce(
                    reference: reference,
                    platform: platform,
                    attempt: attempt,
                    progress: progress
                )
                return
            } catch {
                guard Self.isInterruptedTransfer(error), attempt < 3 else { throw error }
                lastError = error
                progress?(DockerPullProgress(statusText: "повтор \(attempt + 1) из 3"))
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
            }
        }
        throw lastError ?? DockerClientError.emptyResponse
    }

    private func pullOnce(
        reference: String,
        platform: String,
        attempt: Int,
        progress: (@Sendable (DockerPullProgress) -> Void)?
    ) async throws {
        let parts = Self.splitReference(reference)
        let tracker = PullTracker()
        let request = DockerRequest(
            method: "POST",
            path: "/images/create",
            query: [
                "fromImage": parts.repository,
                "tag": parts.tag,
                "platform": platform,
            ]
        )
        let response: DockerResponse
        if let progress {
            response = try await transport.stream(request) { chunk in
                if let update = tracker.consume(chunk) {
                    progress(update)
                }
            }
        } else {
            response = try await transport.send(request)
            _ = tracker.consume(response.body)
        }
        let streamError = tracker.error
        _ = tracker.finish()
        let final = tracker.snapshot()
        try expectSuccess(response)
        let finalError = streamError ?? tracker.error
        if let finalError, !finalError.isEmpty {
            throw DockerClientError.unexpectedStatus(code: response.status, message: finalError)
        }
        if let final, progress != nil {
            progress?(final)
        }
    }

    public func removeImage(id: String) async throws {
        let response = try await transport.send(
            DockerRequest(method: "DELETE", path: "/images/\(Self.pathComponent(id))")
        )
        try expectSuccess(response)
    }

    /// Импортировать образ в Docker из `docker-archive` (то же, что `docker load`).
    /// Демон может ответить HTTP 200 и прислать ошибку внутри NDJSON-потока,
    /// поэтому тело проверяется построчно.
    public func loadImage(fileAt url: URL) async throws {
        let response = try await transport.sendFile(
            DockerRequest(
                method: "POST",
                path: "/images/load",
                query: ["quiet": "1"],
                headers: ["Content-Type": "application/x-tar"]
            ),
            fileAt: url
        )
        try expectSuccess(response)
        let text = String(decoding: response.body, as: UTF8.self)
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let message = (object["error"] as? String)
                ?? (object["errorDetail"] as? [String: Any])?["message"] as? String
            if let message, !message.isEmpty {
                throw DockerClientError.unexpectedStatus(code: response.status, message: message)
            }
        }
    }

    /// Есть ли образ с такой ссылкой в Docker (сравнение по правилам docker:
    /// `nginx`, `nginx:alpine`, `docker.io/library/nginx:alpine` — один образ).
    public func findImage(reference: String) async throws -> DockerImage? {
        let images = try await listImages()
        return images.first { image in
            image.references.contains { ImageName.same($0, reference) }
        }
    }

    public func listContainers(all: Bool = true) async throws -> [DockerContainer] {
        let response = try await transport.send(
            DockerRequest(method: "GET", path: "/containers/json", query: ["all": all ? "1" : "0"])
        )
        try expectSuccess(response)
        guard let array = try? JSONSerialization.jsonObject(with: response.body) as? [[String: Any]] else {
            throw DockerClientError.decoding("список контейнеров")
        }
        return array.map { item in
            let ports = (item["Ports"] as? [[String: Any]] ?? []).map { entry in
                DockerPort(
                    privatePort: (entry["PrivatePort"] as? NSNumber)?.intValue ?? 0,
                    publicPort: (entry["PublicPort"] as? NSNumber)?.intValue,
                    type: entry["Type"] as? String ?? "tcp"
                )
            }
            return DockerContainer(
                id: item["Id"] as? String ?? "",
                names: item["Names"] as? [String] ?? [],
                image: item["Image"] as? String ?? "",
                state: item["State"] as? String ?? "",
                status: item["Status"] as? String ?? "",
                ports: ports
            )
        }
    }

    public func createContainer(name: String?, request: DockerCreateContainerRequest) async throws -> String {
        var query: [String: String] = [:]
        if let name, !name.isEmpty { query["name"] = name }
        let body = try JSONEncoder().encode(request)
        let response = try await transport.send(
            DockerRequest(
                method: "POST",
                path: "/containers/create",
                query: query,
                body: body,
                headers: ["Content-Type": "application/json"]
            )
        )
        try expectSuccess(response)
        guard let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              let id = object["Id"] as? String, !id.isEmpty else {
            throw DockerClientError.decoding("создание контейнера")
        }
        return id
    }

    public func startContainer(id: String) async throws {
        let response = try await transport.send(
            DockerRequest(method: "POST", path: "/containers/\(Self.pathComponent(id))/start")
        )
        guard (200..<300).contains(response.status) || response.status == 304 else {
            throw DockerClientError.unexpectedStatus(
                code: response.status,
                message: String(decoding: response.body, as: UTF8.self)
            )
        }
    }

    public func stopContainer(id: String, timeoutSeconds: Int = 5) async throws {
        let response = try await transport.send(
            DockerRequest(
                method: "POST",
                path: "/containers/\(Self.pathComponent(id))/stop",
                query: ["t": String(timeoutSeconds)]
            )
        )
        guard (200..<300).contains(response.status) || response.status == 304 else {
            throw DockerClientError.unexpectedStatus(
                code: response.status,
                message: String(decoding: response.body, as: UTF8.self)
            )
        }
    }

    public func removeContainer(id: String, force: Bool = true, volumes: Bool = false) async throws {
        let response = try await transport.send(
            DockerRequest(
                method: "DELETE",
                path: "/containers/\(Self.pathComponent(id))",
                query: ["force": force ? "1" : "0", "v": volumes ? "1" : "0"]
            )
        )
        try expectSuccess(response)
    }

    /// Разбирает `nginx:alpine` на репозиторий и тег. Тег — после последнего
    /// двоеточия правее последнего слэша (`registry:5000/app` — без тега).
    public static func splitReference(_ raw: String) -> (repository: String, tag: String) {
        let reference = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let slash = reference.lastIndex(of: "/") ?? reference.startIndex
        if let colon = reference.lastIndex(of: ":"), colon > slash {
            let repository = String(reference[..<colon])
            let tag = String(reference[reference.index(after: colon)...])
            return (repository, tag.isEmpty ? "latest" : tag)
        }
        return (reference, "latest")
    }

    private func expectSuccess(_ response: DockerResponse) throws {
        guard (200..<300).contains(response.status) else {
            throw DockerClientError.unexpectedStatus(
                code: response.status,
                message: String(decoding: response.body, as: UTF8.self)
            )
        }
    }

    static func pathComponent(_ raw: String) -> String {
        raw.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) ?? raw
    }

    private static func isInterruptedTransfer(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain
            && [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost]
                .contains(ns.code)
    }
}

/// Разбирает NDJSON прогресса `POST /images/create`.
private final class PullTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var downloaded: [String: Int64] = [:]
    private var expected: [String: Int64] = [:]
    private var statuses: [String: String] = [:]
    private var lastFraction: Double = 0
    private var streamError: String?

    var error: String? {
        lock.lock()
        defer { lock.unlock() }
        return streamError
    }

    func consume(_ chunk: Data) -> DockerPullProgress? {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer = buffer[buffer.index(after: newline)...]
            handle(Data(line))
        }
        return snapshotLocked()
    }

    /// Обработать последнюю строку, если поток не закончился переводом строки.
    func finish() -> DockerPullProgress? {
        lock.lock()
        defer { lock.unlock() }
        if !buffer.isEmpty {
            handle(buffer)
            buffer.removeAll()
        }
        return snapshotLocked()
    }

    func snapshot() -> DockerPullProgress? {
        lock.lock()
        defer { lock.unlock() }
        return snapshotLocked()
    }

    private func handle(_ line: Data) {
        guard !line.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        else { return }
        if let message = (object["error"] as? String) ?? (object["errorDetail"] as? [String: Any])?["message"] as? String,
           !message.isEmpty {
            streamError = message
            return
        }
        let key = (object["id"] as? String) ?? "all"
        if let detail = object["progressDetail"] as? [String: Any] {
            if let current = (detail["current"] as? NSNumber)?.int64Value {
                downloaded[key] = max(downloaded[key] ?? 0, current)
            }
            if let total = (detail["total"] as? NSNumber)?.int64Value, total > 0 {
                expected[key] = max(expected[key] ?? 0, total)
            }
        }
        if let status = object["status"] as? String {
            statuses[key] = status
        }
    }

    private func snapshotLocked() -> DockerPullProgress? {
        guard !downloaded.isEmpty || !expected.isEmpty || !statuses.isEmpty || streamError != nil else {
            return nil
        }
        let bytes = downloaded.reduce(Int64(0)) { sum, pair in
            let status = statuses[pair.key] ?? ""
            let value = Self.isDone(status) ? max(pair.value, expected[pair.key] ?? pair.value) : pair.value
            return sum + value
        }
        let total = expected.values.reduce(0, +)
        if total > 0 {
            lastFraction = max(lastFraction, min(Double(bytes) / Double(total), 0.99))
        }
        let done = statuses.filter { $0.key != "all" && Self.isDone($0.value) }.count
        let active = statuses.values.first { $0 != "Pull complete" && $0 != "Already exists" } ?? ""
        let text: String
        if let streamError { text = streamError }
        else if !active.isEmpty { text = active }
        else if done > 0 { text = "слоёв готово: \(done)" }
        else { text = "подготовка" }
        return DockerPullProgress(
            downloadedBytes: bytes,
            totalBytes: total,
            fraction: lastFraction,
            layersDone: done,
            layersKnown: max(statuses.count, downloaded.count),
            statusText: text
        )
    }

    private static func isDone(_ status: String) -> Bool {
        status == "Pull complete" || status == "Already exists" || status == "Layer already exists"
    }
}

/// Сборка URL Docker API без двойного кодирования пути.
public enum DockerURL {
    public static func make(port: UInt16, path: String, query: [String: String] = [:]) -> URL? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(port)
        let encodedPath = path.hasPrefix("/") ? path : "/" + path
        components.percentEncodedPath = encodedPath
        if !query.isEmpty {
            components.queryItems = query
                .sorted { $0.key < $1.key }
                .map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return components.url
    }
}

#if canImport(Darwin)
/// Транспорт Docker API поверх URLSession на loopback-порту QEMU.
public struct LoopbackDockerTransport: DockerTransport {
    private let baseURL: URL
    private let session: URLSession

    public init(port: UInt16, session: URLSession = LoopbackDockerTransport.makeSession()) {
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
        self.session = session
    }

    /// Таймауты под эмуляцию: гость под TCG отвечает десятками секунд, а
    /// крупный образ качается минутами.
    public static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 600
        configuration.timeoutIntervalForResource = 3600
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    public func send(_ request: DockerRequest) async throws -> DockerResponse {
        let urlRequest = try makeRequest(request)
        let (data, response) = try await session.data(for: urlRequest)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return DockerResponse(status: status, body: data)
    }

    public func sendFile(_ request: DockerRequest, fileAt url: URL) async throws -> DockerResponse {
        let urlRequest = try makeRequest(request)
        let (data, response) = try await session.upload(for: urlRequest, fromFile: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return DockerResponse(status: status, body: data)
    }

    public func stream(
        _ request: DockerRequest,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> DockerResponse {
        let urlRequest = try makeRequest(request)
        let (bytes, response) = try await session.bytes(for: urlRequest)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        var body = Data()
        var chunk = Data()
        chunk.reserveCapacity(16 * 1024)
        for try await byte in bytes {
            chunk.append(byte)
            if chunk.count >= 8 * 1024 {
                body.append(chunk)
                onChunk(chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty {
            body.append(chunk)
            onChunk(chunk)
        }
        return DockerResponse(status: status, body: body)
    }

    private func makeRequest(_ request: DockerRequest) throws -> URLRequest {
        // Путь уже закодирован один раз (`DockerClient.pathComponent`), поэтому
        // подставляем его как percentEncodedPath: `appendingPathComponent`
        // закодировал бы `%` второй раз (`sha256%3A…` → `sha256%253A…`), и
        // Docker не находил бы образ при удалении.
        guard let url = DockerURL.make(port: UInt16(baseURL.port ?? 0), path: request.path, query: request.query) else {
            throw DockerClientError.emptyResponse
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        return urlRequest
    }
}
#endif
