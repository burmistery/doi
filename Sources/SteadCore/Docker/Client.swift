// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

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

/// Where the Docker API actually lives: over the app's `hostfwd` loopback port,
/// or over a unix socket if the transport supports it.
public protocol DockerTransport: Sendable {
    func send(_ request: DockerRequest) async throws -> DockerResponse

    /// Потоковая отправка: `onChunk` вызывается по мере прихода данных.
    /// Нужна там, где важен прогресс (скачивание образа), — Docker пишет
    /// прогресс строками JSON по мере загрузки слоёв.
    func stream(
        _ request: DockerRequest,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> DockerResponse
}

public extension DockerTransport {
    /// По умолчанию — обычный запрос одним куском.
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
    /// Демон ответил «скачано», а образа у него нет (или он не распаковался).
    case imageNotUsable(String)

    public var description: String {
        switch self {
        case .unexpectedStatus(let code, let message):
            return "движок ответил \(code): \(message)"
        case .decoding(let message):
            return "не удалось разобрать ответ движка: \(message)"
        case .emptyResponse:
            return "движок вернул пустой ответ"
        case .imageNotUsable(let reference):
            return "образ «\(reference)» скачался не полностью: Docker его не видит. "
                + "Нажмите «Перезагрузить образ» — он скачается заново"
        }
    }
}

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

    public func listContainers(all: Bool = true) async throws -> [ContainerSummary] {
        let response = try await transport.send(
            DockerRequest(method: "GET", path: "/containers/json", query: ["all": all ? "1" : "0"])
        )
        return try decode([ContainerSummary].self, from: response)
    }

    public func listImages() async throws -> [ImageSummary] {
        let response = try await transport.send(DockerRequest(method: "GET", path: "/images/json"))
        return try decode([ImageSummary].self, from: response)
    }

    /// Архитектура образа, о которой знает реестр, — без скачивания слоёв.
    ///
    /// `GET /distribution/{name}/json` (docker `distribution inspect`) ходит в
    /// реестр сам демон: авторизацию он берёт из своей конфигурации, а ответ —
    /// пара килобайт вместо сотен мегабайт слоёв. `nil` — спросить не удалось
    /// (старый API, закрытый реестр, нет образа): тогда проверять нечем, и
    /// скачивание не останавливаем.
    public func imagePlatform(reference: String) async throws -> ImagePlatformInfo? {
        let response = try await transport.send(
            DockerRequest(method: "GET", path: "/distribution/\(reference)/json")
        )
        guard response.status == 200 else { return nil }
        return ImagePlatformInfo.parse(response.body)
    }

    /// Есть ли образ в демоне.
    ///
    /// `/images/{name}/json` — 200 с описанием или 404, если образа нет. Нужен
    /// именно после скачивания: демон отвечает 200 на `/images/create`, даже
    /// если образ не распаковался (Docker 28 с containerd-хранилищем пишет
    /// `Error unpacking image …` в поток и не отменяет загрузку). Такой образ
    /// в списке есть, а контейнер из него создаётся и падает на старте
    /// `RWLayer of container … is unexpectedly nil`.
    public func hasImage(_ reference: String) async -> Bool {
        (try? await imagePresence(reference)) ?? false
    }

    /// То же, но с честной ошибкой: транспорт не ответил — исключение, а не
    /// «образа нет». Нужно там, где «нет образа» ведёт к скачиванию: обрыв
    /// связи не должен выглядеть как отсутствующий образ.
    public func imagePresence(_ reference: String) async throws -> Bool {
        // `:` и `/` — часть имени образа (`busybox:latest`,
        // `registry.example.test/nginx:alpine`), и Docker ждёт их в пути как
        // есть. Процентное кодирование превращало имя в `busybox%3Alatest` и
        // получало 404 на живой образ — то есть проверка молча говорила «нет».
        var allowed = CharacterSet.urlPathAllowed
        allowed.insert(charactersIn: ":/")
        let path = reference.addingPercentEncoding(withAllowedCharacters: allowed) ?? reference
        let response = try await transport.send(
            DockerRequest(method: "GET", path: "/images/\(path)/json")
        )
        return response.status == 200
    }

    /// Скачивает образ, если его нет. `docker create` сам этого не делает: он
    /// отвечает 404 на отсутствующий образ, в отличие от CLI.
    ///
    /// Прогресс приходит потоком JSON-строк; здесь он читается целиком — на
    /// телефоне образ в десятки мегабайт идёт секунды-минуты, а разбирать
    /// поток по кадрам ради индикатора пока не нужно.
    public func pullImage(
        reference: String,
        progress: (@Sendable (PullProgress) -> Void)? = nil
    ) async throws {
        // Образ в десятки мегабайт под эмуляцией идёт минутами, и hostfwd
        // обрывает поток раньше, чем демон закончит. Повтор дешевле, чем
        // «скачивание не удалось»: уже распакованные слои демон не качает
        // заново, так что каждый следующий заход ближе к финишу.
        var lastError: Error?
        for attempt in 1...3 {
            do {
                try await pullOnce(reference: reference, attempt: attempt, progress: progress)
                // Демон ответил 200 — но это не значит, что образ есть. Docker 28
                // с containerd-хранилищем пишет `Error unpacking image …` в поток
                // и загрузку не отменяет: образ числится в списке, а слоёв нет,
                // и контейнер из него падает на старте
                // `RWLayer of container … is unexpectedly nil`. Поэтому «скачано»
                // подтверждает сам движок (`GET /images/{name}/json`), а не код
                // ответа на `/images/create`.
                guard await hasImage(reference) else {
                    throw DockerClientError.imageNotUsable(reference)
                }
                return
            } catch {
                guard Self.isInterruptedTransfer(error), attempt < 3 else { throw error }
                lastError = error
                // Повтор — новое состояние, а не откат: вторая попытка
                // начинается честно с нуля и называет себя словами.
                progress?(PullProgress(attempt: attempt + 1))
                try? await Task.sleep(for: .seconds(attempt * 2))
            }
        }
        throw lastError ?? DockerClientError.emptyResponse
    }

    /// Оборвалась передача, а не пришёл отказ: таймаут или потеря связи.
    /// Отмену пользователем и ошибки демона не повторяем.
    static func isInterruptedTransfer(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        return ns.code == NSURLErrorTimedOut
            || ns.code == NSURLErrorNetworkConnectionLost
            || ns.code == NSURLErrorCannotConnectToHost
    }

    private func pullOnce(
        reference: String,
        attempt: Int,
        progress: (@Sendable (PullProgress) -> Void)?
    ) async throws {
        let parts = ImageReference.split(reference)
        let tracker = PullProgressTracker(attempt: attempt)
        // Вариант из манифест-списка выбирает демон, но только когда знает, что
        // нам нужен arm64. Без `platform` он брал сборку по своей конфигурации,
        // и на телефоне оказывался amd64-образ — он падал на старте с
        // `exec /bin/sh: exec format error`.
        let query = [
            "fromImage": parts.repository,
            "tag": parts.tag,
            "platform": ImagePlatformInfo.phone
        ]
        let response: DockerResponse
        if let progress {
            response = try await transport.stream(
                DockerRequest(method: "POST", path: "/images/create", query: query)
            ) { chunk in
                tracker.consume(chunk)
                if let snapshot = tracker.snapshot { progress(snapshot) }
            }
        } else {
            response = try await transport.send(
                DockerRequest(method: "POST", path: "/images/create", query: query)
            )
        }
        guard (200..<300).contains(response.status) else {
            throw DockerClientError.unexpectedStatus(
                code: response.status,
                message: String(decoding: response.body, as: UTF8.self)
            )
        }
        // Ответ вида «образ не распаковался» приходит строкой потока, а не
        // ошибкой HTTP: переводим его в человеческий текст сразу, иначе
        // приложение покажет 500 и предложит повторить то же самое.
        let body = String(decoding: response.body, as: UTF8.self)
        if ContainerDiagnosis.isBrokenImage(body) {
            throw DockerClientError.imageNotUsable(reference)
        }
        if body.contains("\"error\"") {
            throw DockerClientError.unexpectedStatus(code: response.status, message: body)
        }
    }

    /// Разбирает `nginx:alpine` на репозиторий и тег.
    public enum ImageReference {
        public static func split(_ reference: String) -> (repository: String, tag: String) {
            // Тег — после последнего двоеточия, но только если оно правее
            // последнего слэша: `registry:5000/app` — это репозиторий без тега.
            let slash = reference.lastIndex(of: "/") ?? reference.startIndex
            if let colon = reference.lastIndex(of: ":"), colon > slash {
                let repository = String(reference[..<colon])
                let tag = String(reference[reference.index(after: colon)...])
                return (repository, tag.isEmpty ? "latest" : tag)
            }
            return (reference, "latest")
        }
    }

    public func createContainer(_ request: CreateContainerRequest, name: String? = nil) async throws -> String {
        var query: [String: String] = [:]
        if let name { query["name"] = name }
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
        let created = try decode(CreateContainerResponse.self, from: response)
        return created.id
    }

    public func startContainer(id: String) async throws {
        try await expectNoContent(DockerRequest(method: "POST", path: "/containers/\(id)/start"))
    }

    public func stopContainer(id: String, timeoutSeconds: Int = 10) async throws {
        try await expectNoContent(
            DockerRequest(
                method: "POST",
                path: "/containers/\(id)/stop",
                query: ["t": String(timeoutSeconds)]
            )
        )
    }

    /// Список томов демона.
    public func listVolumes() async throws -> [VolumeSummary] {
        let response = try await transport.send(DockerRequest(method: "GET", path: "/volumes"))
        return try decode(VolumeListResponse.self, from: response).volumes
    }

    /// Создаёт том.
    public func createVolume(name: String) async throws -> VolumeSummary {
        let body = try JSONEncoder().encode(["Name": name])
        let response = try await transport.send(
            DockerRequest(
                method: "POST",
                path: "/volumes/create",
                body: body,
                headers: ["Content-Type": "application/json"]
            )
        )
        return try decode(VolumeSummary.self, from: response)
    }

    /// Удаляет том. `force` позволяет снять его, даже если он ещё числится
    /// занятым: docker иногда держит ссылку после остановки контейнера.
    public func removeVolume(name: String, force: Bool = true) async throws {
        try await expectNoContent(
            DockerRequest(
                method: "DELETE",
                path: "/volumes/\(name)",
                query: ["force": force ? "1" : "0"]
            )
        )
    }

    /// Убивает контейнер сразу (SIGKILL), без ожидания завершения процессов.
    public func killContainer(id: String) async throws {
        try await expectNoContent(
            DockerRequest(method: "POST", path: "/containers/\(id)/kill")
        )
    }

    /// Удаляет контейнер. `volumes` сносит и анонимные тома контейнера — это
    /// и есть «сбросить данные».
    public func removeContainer(id: String, force: Bool = false, volumes: Bool = false) async throws {
        try await expectNoContent(
            DockerRequest(
                method: "DELETE",
                path: "/containers/\(id)",
                query: ["force": force ? "1" : "0", "v": volumes ? "1" : "0"]
            )
        )
    }

    /// Выполняет команду в работающем контейнере и возвращает её вывод.
    ///
    /// Без TTY: полноценный интерактивный шелл требует hijack-соединения
    /// (`Upgrade: tcp`), а наш транспорт — обычный HTTP. Одна команда, её
    /// stdout+stderr и код возврата — этого достаточно, чтобы посмотреть, что
    /// внутри, и что-то поправить.
    public func exec(containerID: String, command: [String]) async throws -> (output: String, exitCode: Int) {
        let created = try await transport.send(
            DockerRequest(
                method: "POST",
                path: "/containers/\(containerID)/exec",
                body: try JSONEncoder().encode(
                    ExecCreateRequest(cmd: command, attachStdout: true, attachStderr: true)
                )
            )
        )
        let execID = try decode(ExecCreated.self, from: created).id

        let started = try await transport.send(
            DockerRequest(
                method: "POST",
                path: "/exec/\(execID)/start",
                body: try JSONEncoder().encode(ExecStartRequest(detach: false, tty: false))
            )
        )
        let output = Self.demultiplexLogs(started.body)

        let inspected = try await transport.send(
            DockerRequest(method: "GET", path: "/exec/\(execID)/json")
        )
        let exitCode = (try? decode(ExecInspect.self, from: inspected))?.exitCode ?? 0
        return (output, exitCode)
    }

    /// Удаляет образ. `force` снимает зависимость от контейнеров, созданных из него.
    public func removeImage(id: String, force: Bool = true) async throws {
        try await expectNoContent(
            DockerRequest(
                method: "DELETE",
                path: "/images/\(id)",
                query: ["force": force ? "1" : "0"]
            )
        )
    }

    public func stats(id: String) async throws -> ContainerStats {
        let response = try await transport.send(
            DockerRequest(
                method: "GET",
                path: "/containers/\(id)/stats",
                query: ["stream": "false", "one-shot": "true"]
            )
        )
        return try decode(ContainerStats.self, from: response)
    }

    public func logs(id: String, tail: Int = 200) async throws -> String {
        let response = try await transport.send(
            DockerRequest(
                method: "GET",
                path: "/containers/\(id)/logs",
                query: ["stdout": "1", "stderr": "1", "tail": String(tail)]
            )
        )
        // Docker multiplexes stdout/stderr with an 8-byte header per frame.
        return Self.demultiplexLogs(response.body)
    }

    /// `POST /build` with a tar context. The context is built by
    /// `ImageBuildContext` on the app side; the client only carries bytes.
    public func buildImage(contextTar: Data, tag: String, buildArgs: [String: String] = [:]) async throws -> Data {
        var headers = ["Content-Type": "application/x-tar"]
        var query: [String: String] = ["t": tag, "dockerfile": "Dockerfile"]
        // Build args travel as a JSON-encoded query parameter, as the API expects.
        if !buildArgs.isEmpty, let encoded = try? JSONEncoder().encode(buildArgs) {
            query["buildargs"] = String(data: encoded, encoding: .utf8)
        }
        headers["X-Registry-Config"] = "e30="
        let response = try await transport.send(
            DockerRequest(method: "POST", path: "/build", query: query, body: contextTar, headers: headers)
        )
        guard response.status == 200 else {
            throw DockerClientError.unexpectedStatus(
                code: response.status,
                message: String(data: response.body, encoding: .utf8) ?? ""
            )
        }
        return response.body
    }

    private func expectNoContent(_ request: DockerRequest) async throws {
        let response = try await transport.send(request)
        guard (200...299).contains(response.status) else {
            throw DockerClientError.unexpectedStatus(
                code: response.status,
                message: String(data: response.body, encoding: .utf8) ?? ""
            )
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from response: DockerResponse) throws -> T {
        guard (200...299).contains(response.status) else {
            throw DockerClientError.unexpectedStatus(
                code: response.status,
                message: String(data: response.body, encoding: .utf8) ?? ""
            )
        }
        guard !response.body.isEmpty else { throw DockerClientError.emptyResponse }
        do {
            return try JSONDecoder().decode(type, from: response.body)
        } catch {
            throw DockerClientError.decoding(String(describing: error))
        }
    }

    static func demultiplexLogs(_ data: Data) -> String {
        var output = Data()
        var index = data.startIndex
        while index < data.endIndex {
            guard data.distance(from: index, to: data.endIndex) >= 8 else {
                output.append(data[index...])
                break
            }
            let header = data[index..<data.index(index, offsetBy: 8)]
            let size = header.dropFirst(4).reduce(0) { $0 << 8 | Int($1) }
            let start = data.index(index, offsetBy: 8)
            guard let end = data.index(start, offsetBy: size, limitedBy: data.endIndex) else { break }
            output.append(data[start..<end])
            index = end
        }
        return String(data: output, encoding: .utf8) ?? ""
    }
}

/// Talks to the guest over the loopback port QEMU forwards into the VM.
///
/// Apple platforms only: on Linux the core is used for tests with a fake
/// transport, and linking FoundationNetworking there drags in a libcurl build
/// that does not match Fedora's.
#if canImport(Darwin)
public struct LoopbackDockerTransport: DockerTransport {
    private let baseURL: URL
    private let session: URLSession

    public init(port: Int, session: URLSession = LoopbackDockerTransport.makeSession()) {
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
        self.session = session
    }

    /// Таймауты под эмуляцию: `docker create` тянет образ, а гость под TCI
    /// отвечает десятками секунд. Дефолтные 60 с обрывали запуск сервиса.
    /// Десять минут на запрос — потолок для скачивания крупного образа
    /// (`ubuntu`, `debian`) без ложного таймаута; час на всю операцию.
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

    /// Читает ответ по мере прихода байт: так видно прогресс скачивания образа.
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
        var components = URLComponents(url: baseURL.appendingPathComponent(request.path), resolvingAgainstBaseURL: false)
        if !request.query.isEmpty {
            components?.queryItems = request.query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components?.url else { throw DockerClientError.emptyResponse }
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