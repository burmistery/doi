// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

public struct DockerRequest: Hashable, Sendable {
    public var method: String
    public var path: String
    public var query: [String: String]
    public var body: Data?
    public var headers: [String: String]
    /// Жёсткий срок ответа в секундах. `nil` — общий предел сессии (десять
    /// минут): он нужен скачиванию крупных образов, а не остановке.
    ///
    /// Срок ставится и в самом запросе (транспорт закроет соединение), и гонкой
    /// в ``DockerClient``: зависший демон не должен держать кнопку минутами
    /// (`t_94b07ddc`).
    public var deadline: TimeInterval?

    public init(
        method: String,
        path: String,
        query: [String: String] = [:],
        body: Data? = nil,
        headers: [String: String] = [:],
        deadline: TimeInterval? = nil
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.body = body
        self.headers = headers
        self.deadline = deadline
    }
}

/// Сроки коротких вызовов демона (`t_d90b115c`): зависший `create` не должен
/// держать карточку минутами, а опрос статуса — стоять за ним в очереди.
public enum DockerCallLimits {
    /// `POST /containers/create`: обычно секунды; 20 с — уже зависание.
    public static let create: TimeInterval = 20
    /// `GET /images/{name}/json` (inspect образа и контейнера).
    public static let inspect: TimeInterval = 10
    /// `GET /containers/json` и прочие списки.
    public static let list: TimeInterval = 10
    /// `GET /images/json`: перечисление слоёв и манифестов под TCI бывает
    /// дольше обычного списка контейнеров, 20 с — с запасом.
    public static let imageList: TimeInterval = 20
    /// `POST /containers/{id}/start`.
    public static let start: TimeInterval = 20
    /// Короткая проба во время диагностики (`/info`, `/system/df`) и `/version`.
    public static let probe: TimeInterval = 5
    /// `GET /version` — проба готовности демона.
    public static let version: TimeInterval = probe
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

    /// Отправка файла с прогрессом байтов и кусками ответа (`docker load`).
    func sendFile(
        _ request: DockerRequest,
        from url: URL,
        onUpload: @escaping @Sendable (Int64, Int64) -> Void,
        onResponseChunk: @escaping @Sendable (Data) -> Void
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

    /// Отправка тела из файла: `docker load` несёт сотни мегабайт, и держать
    /// их в памяти на телефоне нельзя. Транспорт без потоковой загрузки (тесты)
    /// читает файл целиком — поведение то же, цена другая.
    func sendFile(_ request: DockerRequest, from url: URL) async throws -> DockerResponse {
        var request = request
        do {
            request.body = try Data(contentsOf: url)
        } catch {
            throw DockerClientError.unexpectedStatus(code: 0, message: "файл не читается: \(error.localizedDescription)")
        }
        return try await send(request)
    }

    /// Вариант с прогрессом отправки и кусками ответа: `docker load` отдаёт
    /// строки прогресса, пока демон распаковывает слои. Без потоковой загрузки
    /// (тесты) сообщаем «всё отправлено одним куском».
    func sendFile(
        _ request: DockerRequest,
        from url: URL,
        onUpload: @escaping @Sendable (Int64, Int64) -> Void,
        onResponseChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> DockerResponse {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        onUpload(size, size)
        let response = try await sendFile(request, from: url)
        onResponseChunk(response.body)
        return response
    }
}

public enum DockerClientError: Error, Equatable, CustomStringConvertible {
    case unexpectedStatus(code: Int, message: String)
    case decoding(String)
    case emptyResponse
    /// `docker load` вернул успех, а `docker image inspect` образа не нашёл.
    case imageNotLoaded(reference: String)

    public var description: String {
        switch self {
        case .unexpectedStatus(let code, let message):
            return "Docker ответил \(code): \(message)"
        case .decoding(let message):
            return "не удалось разобрать ответ Docker: \(message)"
        case .emptyResponse:
            return "Docker вернул пустой ответ"
        case .imageNotLoaded(let reference):
            return "Docker не увидел образ «\(reference)» после загрузки"
        }
    }
}

/// Демон ещё инициализируется: `/images/json` может ответить 500/503
/// «daemon is initializing». Это не «образов нет» и не поломка — понятный
/// статус вместо спама «список образов не прочитался».
public struct DockerDaemonInitializing: Error, Equatable, Sendable, CustomStringConvertible {
    public var message: String

    public init(message: String) {
        self.message = message
    }

    public var description: String {
        if message.isEmpty { return "Docker ещё запускается" }
        return "Docker ещё запускается: \(message)"
    }

    public static func detect(status: Int, body: Data) -> DockerDaemonInitializing? {
        guard status == 500 || status == 503 else { return nil }
        let text = String(decoding: body, as: UTF8.self)
        let lower = text.lowercased()
        let markers = ["initializ", "starting", "not ready", "loading"]
        guard markers.contains(where: { lower.contains($0) }) else { return nil }
        return DockerDaemonInitializing(message: text)
    }
}

public struct DockerClient: Sendable {
    private let transport: DockerTransport
    /// Пауза перед повтором прерванной передачи, в зависимости от номера
    /// попытки. В приложении — 2 и 4 секунды (номер попытки × 2): демон не
    /// качает уже распакованные слои, так что пауза даёт hostfwd остыть, а не
    /// тратит время зря. Параметром она стала ради проверок: тест на повторы
    /// не должен спать по-настоящему (`docs/dev.md`).
    private let retryPause: @Sendable (Int) -> Duration

    public init(
        transport: DockerTransport,
        retryPause: @escaping @Sendable (Int) -> Duration = { .seconds($0 * 2) }
    ) {
        self.transport = transport
        self.retryPause = retryPause
    }

    public func ping(deadline: TimeInterval? = DockerCallLimits.list) async throws {
        let request = DockerRequest(method: "GET", path: "/_ping", deadline: deadline)
        try await withDeadline(deadline) {
            let response = try await self.transport.send(request)
            guard response.status == 200 else {
                throw DockerClientError.unexpectedStatus(
                    code: response.status,
                    message: String(data: response.body, encoding: .utf8) ?? ""
                )
            }
        }
    }

    public func listContainers(all: Bool = true, deadline: TimeInterval? = DockerCallLimits.list) async throws -> [ContainerSummary] {
        let request = DockerRequest(
            method: "GET",
            path: "/containers/json",
            query: ["all": all ? "1" : "0"],
            deadline: deadline
        )
        let response = try await withDeadline(deadline) { try await self.transport.send(request) }
        return try decode([ContainerSummary].self, from: response)
    }

    public func listImages(deadline: TimeInterval? = DockerCallLimits.imageList) async throws -> [ImageSummary] {
        let request = DockerRequest(method: "GET", path: "/images/json", deadline: deadline)
        let response = try await withDeadline(deadline) { try await self.transport.send(request) }
        if let initializing = DockerDaemonInitializing.detect(status: response.status, body: response.body) {
            throw initializing
        }
        return try decode([ImageSummary].self, from: response)
    }

    /// `GET /info` (`docker info`): версия, число образов и контейнеров, память.
    public func info(deadline: TimeInterval? = DockerCallLimits.probe) async throws -> DockerResponse {
        let request = DockerRequest(method: "GET", path: "/info", deadline: deadline)
        return try await withDeadline(deadline) { try await self.transport.send(request) }
    }

    /// `GET /system/df`: размеры слоёв, образов и томов на диске гостя.
    public func systemDF(deadline: TimeInterval? = DockerCallLimits.probe) async throws -> DockerResponse {
        let request = DockerRequest(method: "GET", path: "/system/df", deadline: deadline)
        return try await withDeadline(deadline) { try await self.transport.send(request) }
    }

    /// Архитектура образа, о которой знает реестр, — без скачивания слоёв.
    ///
    /// `GET /distribution/{name}/json` (docker `distribution inspect`) ходит в
    /// реестр сам демон: авторизацию он берёт из своей конфигурации, а ответ —
    /// пара килобайт вместо сотен мегабайт слоёв. `nil` — спросить не удалось
    /// (старый API, закрытый реестр, нет образа): тогда проверять нечем, и
    /// скачивание не останавливаем.
    public func imagePlatform(
        reference: String,
        deadline: TimeInterval? = DockerCallLimits.inspect
    ) async throws -> ImagePlatformInfo? {
        let request = DockerRequest(
            method: "GET",
            path: "/distribution/\(reference)/json",
            deadline: deadline
        )
        let response = try await withDeadline(deadline) { try await self.transport.send(request) }
        guard response.status == 200 else { return nil }
        return ImagePlatformInfo.parse(response.body)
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
                return
            } catch {
                guard Self.isInterruptedTransfer(error), attempt < 3 else { throw error }
                lastError = error
                // Повтор — новое состояние, а не откат: вторая попытка
                // начинается честно с нуля и называет себя словами.
                progress?(PullProgress(attempt: attempt + 1))
                try? await Task.sleep(for: retryPause(attempt))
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
        // Имя образа — по одному правилу на всё приложение (`ImageName`):
        // `fromImage` без тега, как его ждёт демон, `tag` отдельно.
        guard let image = ImageName.parse(reference) else {
            throw DockerClientError.unexpectedStatus(
                code: 400,
                message: "непонятное имя образа «\(reference)»: нужно имя и тег, например nginx:alpine"
            )
        }
        let tracker = PullProgressTracker(attempt: attempt)
        // Вариант из манифест-списка выбирает демон, но только когда знает, что
        // нам нужен arm64. Без `platform` он брал сборку по своей конфигурации,
        // и на телефоне оказывался amd64-образ — он падал на старте с
        // `exec /bin/sh: exec format error`.
        let query = [
            "fromImage": image.name,
            "tag": image.tag,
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
        if let text = String(data: response.body, encoding: .utf8),
           text.contains("\"error\"") {
            throw DockerClientError.unexpectedStatus(code: response.status, message: text)
        }
    }

    /// Разбор `nginx:alpine` на репозиторий и тег — теперь в `ImageName`, чтобы
    /// правила docker были в одном месте (`t_322a4e89`). Здесь остался только
    /// перевод «имя из ссылки» в пару для `POST /images/create`.

    /// Загружает образ из `docker-archive` (`docker load`).
    ///
    /// Архив собирается из `Store/oci` (`DockerArchive.write`) и уходит в
    /// демон файлом: `POST /images/load` с `Content-Type: application/x-tar`.
    /// Успех демона — ещё не факт: он может ответить 200 и сказать об ошибке в
    /// теле, поэтому текст ответа проверяется, а наличие образа подтверждает
    /// отдельный ``hasImage(reference:)`` (то же, что `docker image inspect`).
    public func loadImage(
        fileAt url: URL,
        quiet: Bool = true,
        onProgress: @escaping @Sendable (ImageLoadProgressEvent) -> Void = { _ in }
    ) async throws {
        let parser = DockerLoadProgressParser()
        let response = try await transport.sendFile(
            DockerRequest(
                method: "POST",
                path: "/images/load",
                query: ["quiet": quiet ? "1" : "0"],
                headers: ["Content-Type": "application/x-tar"]
            ),
            from: url,
            onUpload: { sent, total in
                onProgress(.uploading(sentBytes: sent, totalBytes: total))
            },
            onResponseChunk: { chunk in
                for percent in parser.feed(chunk) {
                    onProgress(.daemon(percent: percent))
                }
            }
        )
        guard (200..<300).contains(response.status) else {
            throw DockerClientError.unexpectedStatus(
                code: response.status,
                message: String(decoding: response.body, as: UTF8.self)
            )
        }
        if let error = Self.loadError(in: response.body) {
            throw DockerClientError.unexpectedStatus(code: response.status, message: error)
        }
    }

    /// Есть ли образ в демоне: `GET /images/{name}/json`, то же, что
    /// `docker image inspect`. `404` — нет образа, это ответ, а не ошибка.
    public func hasImage(
        reference: String,
        deadline: TimeInterval? = DockerCallLimits.inspect
    ) async throws -> Bool {
        let response = try await inspectImageRaw(reference: reference, deadline: deadline)
        switch response.status {
        case 200:
            return true
        case 404:
            return false
        default:
            throw DockerClientError.unexpectedStatus(
                code: response.status,
                message: String(decoding: response.body, as: UTF8.self)
            )
        }
    }

    /// Сырой ответ `GET /images/{name}/json` со сроком: по нему проверяется
    /// полнота образа перед `create`, а не только наличие записи (`t_d90b115c`).
    public func inspectImage(
        reference: String,
        deadline: TimeInterval? = DockerCallLimits.inspect
    ) async throws -> DockerResponse {
        try await inspectImageRaw(reference: reference, deadline: deadline)
    }

    private func inspectImageRaw(
        reference: String,
        deadline: TimeInterval?
    ) async throws -> DockerResponse {
        let request = DockerRequest(
            method: "GET",
            path: "/images/\(reference)/json",
            deadline: deadline
        )
        return try await withDeadline(deadline) { try await self.transport.send(request) }
    }

    /// Текст отказа из потока `docker load`: `{"errorDetail":{"message":…}}`.
    /// Демон отвечает 200 и на неудачную загрузку, поэтому 200 сам по себе —
    /// не доказательство.
    static func loadError(in body: Data) -> String? {
        for line in body.split(separator: UInt8(ascii: "\n")) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                continue
            }
            if let detail = object["errorDetail"] as? [String: Any],
               let message = detail["message"] as? String, !message.isEmpty {
                return message
            }
            if let message = object["error"] as? String, !message.isEmpty {
                return message
            }
        }
        return nil
    }

    public func createContainer(
        _ request: CreateContainerRequest,
        name: String? = nil,
        deadline: TimeInterval? = DockerCallLimits.create
    ) async throws -> String {
        var query: [String: String] = [:]
        if let name { query["name"] = name }
        let body = try JSONEncoder().encode(request)
        let dockerRequest = DockerRequest(
            method: "POST",
            path: "/containers/create",
            query: query,
            body: body,
            headers: ["Content-Type": "application/json"],
            deadline: deadline
        )
        let response = try await withDeadline(deadline) {
            try await self.transport.send(dockerRequest)
        }
        let created = try decode(CreateContainerResponse.self, from: response)
        return created.id
    }

    /// Создаёт пользовательскую сеть, если её ещё нет.
    ///
    /// Идемпотентно по замыслу: повторный вызов после готовности движка ничего
    /// не меняет. Ответ «уже существует» (409) — не ошибка, а норма: сеть
    /// создаётся один раз на группу и переживает пересоздание контейнеров.
    public func ensureNetwork(name: String, deadline: TimeInterval? = DockerCallLimits.list) async throws {
        let lookup = DockerRequest(method: "GET", path: "/networks/\(name)", deadline: deadline)
        let existing = try await withDeadline(deadline) { try await self.transport.send(lookup) }
        if existing.status == 200 { return }
        guard existing.status == 404 else {
            throw DockerClientError.unexpectedStatus(
                code: existing.status,
                message: String(data: existing.body, encoding: .utf8) ?? ""
            )
        }

        let body = try JSONEncoder().encode(["Name": name, "Driver": "bridge"])
        let create = DockerRequest(
            method: "POST",
            path: "/networks/create",
            body: body,
            headers: ["Content-Type": "application/json"],
            deadline: DockerCallLimits.create
        )
        let created = try await withDeadline(DockerCallLimits.create) {
            try await self.transport.send(create)
        }
        // 409 — «сеть с таким именем уже есть»: её создали параллельно.
        guard created.status == 201 || created.status == 200 || created.status == 409 else {
            throw DockerClientError.unexpectedStatus(
                code: created.status,
                message: String(data: created.body, encoding: .utf8) ?? ""
            )
        }
    }

    /// Удаляет сеть группы, когда в ней не осталось участников.
    ///
    /// Отказ не ошибка: сеть может быть занята пересоздаваемым контейнером, и
    /// тогда она удалится при следующей уборке. Держать её живой безвредно —
    /// подключиться к ней больше некому.
    public func removeNetwork(name: String) async throws {
        let response = try await transport.send(
            DockerRequest(method: "DELETE", path: "/networks/\(name)")
        )
        // 404 — сети уже нет, 403/409 — в ней ещё есть контейнеры.
        guard response.status == 200 || response.status == 204 || response.status == 404 else {
            throw DockerClientError.unexpectedStatus(
                code: response.status,
                message: String(data: response.body, encoding: .utf8) ?? ""
            )
        }
    }

    public func startContainer(id: String, deadline: TimeInterval? = DockerCallLimits.start) async throws {
        let request = DockerRequest(method: "POST", path: "/containers/\(id)/start", deadline: deadline)
        try await withDeadline(deadline) { try await self.expectNoContent(request) }
    }

    public func stopContainer(id: String, timeoutSeconds: Int = 10, deadline: TimeInterval? = nil) async throws {
        let request = DockerRequest(
            method: "POST",
            path: "/containers/\(id)/stop",
            query: ["t": String(timeoutSeconds)],
            deadline: deadline
        )
        try await withDeadline(deadline) { try await self.expectNoContent(request) }
    }

    /// Список томов демона.
    public func listVolumes(deadline: TimeInterval? = DockerCallLimits.list) async throws -> [VolumeSummary] {
        let request = DockerRequest(method: "GET", path: "/volumes", deadline: deadline)
        let response = try await withDeadline(deadline) { try await self.transport.send(request) }
        return try decode(VolumeListResponse.self, from: response).volumes
    }

    /// Создаёт том. Метки — происхождение папки (`t_68dbd0bf`): без них потом
    /// не отличить «создал человек» от «создал образ».
    public func createVolume(name: String, labels: [String: String] = [:]) async throws -> VolumeSummary {
        var body: [String: Any] = ["Name": name]
        if !labels.isEmpty { body["Labels"] = labels }
        let data = try JSONSerialization.data(withJSONObject: body)
        let response = try await transport.send(
            DockerRequest(
                method: "POST",
                path: "/volumes/create",
                body: data,
                headers: ["Content-Type": "application/json"]
            )
        )
        return try decode(VolumeSummary.self, from: response)
    }

    /// Размеры папок с данными: `GET /system/df` (то же, что `docker system df`).
    ///
    /// Обычный `/volumes` размеров не отдаёт, а показывать «0 Б» вместо
    /// настоящего размера — врать. Отдельный запрос дороже, поэтому его
    /// спрашивают только на экране «Данные», а не в каждом обновлении списка.
    public func volumeUsage(deadline: TimeInterval? = DockerCallLimits.list) async throws -> [String: Int64] {
        let request = DockerRequest(method: "GET", path: "/system/df", deadline: deadline)
        let response = try await withDeadline(deadline) { try await self.transport.send(request) }
        let volumes = try decode(VolumeListResponse.self, from: response).volumes
        return volumes.reduce(into: [String: Int64]()) { result, volume in
            if let size = volume.sizeBytes { result[volume.name] = size }
        }
    }

    /// Пути, которые образ объявляет как `VOLUME` (`docker image inspect`).
    ///
    /// Docker создаёт на них анонимные тома с именем-хешем, если контейнер
    /// запущен без явного монтирования. Список нужен, чтобы завести вместо них
    /// папки с понятными именами.
    public func imageVolumes(
        reference: String,
        deadline: TimeInterval? = DockerCallLimits.inspect
    ) async throws -> [String] {
        let request = DockerRequest(method: "GET", path: "/images/\(reference)/json", deadline: deadline)
        let response = try await withDeadline(deadline) { try await self.transport.send(request) }
        switch response.status {
        case 200:
            return ImageInspect.volumes(from: response.body)
        case 404:
            return []
        default:
            throw DockerClientError.unexpectedStatus(
                code: response.status,
                message: String(decoding: response.body, as: UTF8.self)
            )
        }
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

    /// Посылает контейнеру сигнал, не удаляя его.
    ///
    /// `signal` — имя (`TERM`, `SIGTERM`) или номер; `nil` — SIGKILL, как у
    /// `docker kill` по умолчанию. Мягкая остановка — это `TERM` без
    /// последующего автоматического SIGKILL: `docker stop` добил бы контейнер
    /// сам через `t` секунд, а нам нужно сначала спросить человека.
    public func killContainer(id: String, signal: String? = nil, deadline: TimeInterval? = nil) async throws {
        var query: [String: String] = [:]
        if let signal { query["signal"] = signal }
        let request = DockerRequest(
            method: "POST",
            path: "/containers/\(id)/kill",
            query: query,
            deadline: deadline
        )
        try await withDeadline(deadline) { try await self.expectNoContent(request) }
    }

    /// Удаляет контейнер. `volumes` сносит и анонимные тома контейнера — это
    /// и есть «сбросить данные».
    public func removeContainer(
        id: String,
        force: Bool = false,
        volumes: Bool = false,
        deadline: TimeInterval? = nil
    ) async throws {
        let request = DockerRequest(
            method: "DELETE",
            path: "/containers/\(id)",
            query: ["force": force ? "1" : "0", "v": volumes ? "1" : "0"],
            deadline: deadline
        )
        try await withDeadline(deadline) { try await self.expectNoContent(request) }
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

    /// Вызов демона с жёстким сроком.
    ///
    /// Срок идёт в двух местах сразу: в запросе (транспорт закроет соединение)
    /// и гонкой здесь (сработает, даже если транспорт срок игнорирует). Без
    /// этого зависший демон держал запрос до общего предела сессии — десять
    /// минут, — и кнопка «Остановить принудительно» висела вместе с ним
    /// (`t_94b07ddc`).
    private func withDeadline<T: Sendable>(
        _ deadline: TimeInterval?,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard let deadline else { return try await body() }
        return try await CallDeadline.run(seconds: deadline, body)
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
    ///
    /// Это потолок сессии, а не срок конкретного вызова: короткие операции
    /// (остановка, убийство, удаление, опрос статуса) приходят со своим сроком
    /// в запросе — иначе зависший демон держал бы кнопку все десять минут.
    public static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = sessionRequestTimeout
        configuration.timeoutIntervalForResource = 3600
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    /// Предел запроса по умолчанию — для передач, где ответа ждут минутами.
    public static let sessionRequestTimeout: TimeInterval = 600

    public func send(_ request: DockerRequest) async throws -> DockerResponse {
        let urlRequest = try makeRequest(request)
        let (data, response) = try await session.data(for: urlRequest)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return DockerResponse(status: status, body: data)
    }

    /// Тело из файла уходит потоком с диска: `docker load` — сотни мегабайт, и
    /// `Data(contentsOf:)` на телефоне кончился бы падением по памяти.
    public func sendFile(_ request: DockerRequest, from url: URL) async throws -> DockerResponse {
        try await sendFile(request, from: url, onUpload: { _, _ in }, onResponseChunk: { _ in })
    }

    /// Потоковая отправка файла с прогрессом байтов и кусками ответа.
    ///
    /// Раньше здесь был только `upload(for:fromFile:)`, который отдаёт ответ
    /// целиком после конца: прогресса и секундомера не было, а отмена не
    /// закрывала соединение до возврата. Делегат `URLSession` даёт всё сразу:
    /// `didSendBodyData` — сколько архива ушло, `didReceive data` — строки
    /// прогресса распаковки, отмена задачи обрывает загрузку и соединение
    /// (то же, что Ctrl+C у `docker load`: докер бросает недогруженные слои).
    public func sendFile(
        _ request: DockerRequest,
        from url: URL,
        onUpload: @escaping @Sendable (Int64, Int64) -> Void,
        onResponseChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> DockerResponse {
        let urlRequest = try makeRequest(request)
        let delegate = UploadTaskDelegate(onUpload: onUpload, onChunk: onResponseChunk)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = request.deadline ?? Self.sessionRequestTimeout
        configuration.timeoutIntervalForResource = 3600
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let task = session.uploadTask(with: urlRequest, fromFile: url)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.attach(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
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
        // Срок вызова, если он задан: остановка и опрос статуса не должны ждать
        // ответа зависшего демона все десять минут сессии (`t_94b07ddc`).
        urlRequest.timeoutInterval = request.deadline ?? Self.sessionRequestTimeout
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        return urlRequest
    }
}

/// Делегат одной загрузки файла: байты отправки, куски ответа, итог.
private final class UploadTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let onUpload: @Sendable (Int64, Int64) -> Void
    private let onChunk: @Sendable (Data) -> Void
    private let lock = NSLock()
    private var status = 0
    private var body = Data()
    private var finished = false
    private var result: Result<DockerResponse, Error>?
    private var continuation: CheckedContinuation<DockerResponse, Error>?

    init(
        onUpload: @escaping @Sendable (Int64, Int64) -> Void,
        onChunk: @escaping @Sendable (Data) -> Void
    ) {
        self.onUpload = onUpload
        self.onChunk = onChunk
    }

    func attach(_ continuation: CheckedContinuation<DockerResponse, Error>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onUpload(totalBytesSent, totalBytesExpectedToSend)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse {
            lock.lock()
            status = http.statusCode
            lock.unlock()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        // Поток прогресса `docker load` длинный: храним только начало тела
        // (там ошибка или итог), чтобы не копить мегабайты строк прогресса.
        if body.count < 4 * 1024 * 1024 {
            body.append(data)
        }
        lock.unlock()
        onChunk(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let outcome: Result<DockerResponse, Error>
        if let error {
            outcome = .failure(error)
        } else {
            outcome = .success(DockerResponse(status: status, body: body))
        }
        let waiter = continuation
        continuation = nil
        if waiter == nil { result = outcome }
        lock.unlock()
        waiter?.resume(with: outcome)
    }
}
#endif