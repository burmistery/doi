// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// `<реестр>/<репозиторий>:<тег>` — то, что человек пишет в поле «образ».
///
/// Разбор по правилам docker: первый компонент с точкой, двоеточием или
/// `localhost` — это реестр, иначе `registry-1.docker.io`; короткое имя
/// (`nginx`) живёт в `library/`.
public struct RegistryReference: Equatable, Sendable {
    public static let defaultRegistry = "registry-1.docker.io"

    public var registry: String
    public var repository: String
    public var tag: String
    /// Образ тянут по digest (`name@sha256:…`), а не по тегу.
    public var digest: String?

    public init(registry: String, repository: String, tag: String, digest: String? = nil) {
        self.registry = registry
        self.repository = repository
        self.tag = tag
        self.digest = digest
    }

    /// Что просить у реестра: тег или digest.
    public var manifestReference: String { digest ?? tag }

    /// Как образ называется в интерфейсе: без `library/` и без реестра по
    /// умолчанию, чтобы совпадало с именами движка (`nginx:alpine`).
    ///
    /// Написание берётся у `ImageName` — одна нормализация на приложение, а не
    /// вторая рядом (`t_322a4e89`).
    public var display: String {
        ImageName(
            registry: registry == Self.defaultRegistry ? ImageName.dockerRegistry : registry,
            repository: repository,
            tag: tag,
            digest: digest
        ).display
    }

    /// Разбор ссылки — у `ImageName`: правила docker (`docker.io` по умолчанию,
    /// `library/` у официальных, `latest` без тега) живут в одном месте. Здесь
    /// только перевод имени хаба в адрес демона (`registry-1.docker.io`).
    public static func parse(_ raw: String) -> RegistryReference? {
        guard let name = ImageName.parse(raw) else { return nil }
        return RegistryReference(
            registry: name.registry == ImageName.dockerRegistry ? defaultRegistry : name.registry,
            repository: name.repository,
            tag: name.tag,
            digest: name.digest
        )
    }
}

public enum RegistryError: Error, Equatable, CustomStringConvertible {
    case badReference(String)
    /// Реестр не пустил: закрытый образ или исчерпан лимит анонимов.
    case unauthorized(String)
    case notFound(String)
    /// Репозитория нет в реестре: имя набрано с ошибкой или его удалили.
    case repositoryNotFound(String)
    /// Реестр не отдаёт список образов (`/v2/_catalog` закрыт или выключен).
    case catalogUnavailable(String)
    /// Лимит скачиваний: у Docker Hub свой текст с номером предела и «войдите».
    case rateLimited(registry: String)
    case unexpectedStatus(code: Int, message: String)
    /// В реестре нет варианта под arm64 (или только amd64): отказ словами.
    case unsupportedPlatform(String)
    case digestMismatch(expected: String, actual: String)
    case transferInterrupted(String)
    case notEnoughSpace(needed: Int64, available: Int64)
    case manifestUnreadable(String)

    /// Лечится входом в реестр: лимит анонимов или закрытый образ. Интерфейсу
    /// это нужно, чтобы показать «Войти в Docker Hub» рядом с отказом.
    public var needsRegistrySignIn: Bool {
        switch self {
        case .rateLimited, .unauthorized: return true
        default: return false
        }
    }

    /// Подпись кнопки входа: у Docker Hub она называет Hub, у прочих — реестр.
    public var signInTitle: String {
        switch self {
        case .rateLimited(let registry) where RegistryCredentials.isDockerHub(registry):
            return "Войти в Docker Hub"
        case .rateLimited, .unauthorized:
            return "Войти в реестр"
        default:
            return "Войти в реестр"
        }
    }

    public var description: String {
        switch self {
        case .badReference(let raw):
            return "непонятное имя образа «\(raw)»: нужно имя и тег, например nginx:alpine"
        case .unauthorized:
            // Без разбора «лимит или закрытый образ»: и то и другое лечится
            // входом в реестр, а гадать по телу ответа — врать человеку.
            return "Этот образ в закрытом реестре — нужны учётные данные."
        case .notFound(let reference):
            return "образа «\(reference)» нет в реестре"
        case .repositoryNotFound(let repository):
            return "в реестре нет репозитория «\(repository)» — проверь имя"
        case .catalogUnavailable(let registry):
            return "реестр «\(registry)» не отдаёт список образов — введи имя репозитория вручную"
        case .rateLimited(let registry):
            if RegistryCredentials.isDockerHub(registry) {
                return "Docker Hub: исчерпан лимит анонимных загрузок (100 за 6 часов). "
                    + "Войдите в Docker Hub или попробуйте позже."
            }
            return "реестр «\(registry)» ограничил скачивания — войдите в него или попробуйте позже"
        case .unexpectedStatus(let code, let message):
            // Тело ответа иногда повторяет запрос, а в запросе бывает токен.
            let safe = RegistrySecrets.maskBearer(in: message)
            return "реестр ответил \(code)\(safe.isEmpty ? "" : ": \(safe)")"
        case .unsupportedPlatform(let reference):
            return "образ «\(reference)»: в реестре нет варианта для arm64 — на iPhone его не запустить"
        case .digestMismatch(let expected, let actual):
            return "слой не сошёлся по контрольной сумме (ожидали \(expected), получили \(actual)) — "
                + "недокачанный файл удалён"
        case .transferInterrupted(let reason):
            return "связь с реестром оборвалась: \(reason)"
        case .notEnoughSpace(let needed, let available):
            let formatter = ByteCountFormatter()
            return "на iPhone не хватает места: нужно \(formatter.string(fromByteCount: needed)), "
                + "свободно \(formatter.string(fromByteCount: available))"
        case .manifestUnreadable(let reason):
            return "реестр прислал манифест, который не читается: \(reason)"
        }
    }
}

/// Клиент OCI Distribution API: токен, манифест, слои — без участия движка.
///
/// Это то, что делает демон по `POST /images/create`, только на стороне
/// приложения: движок может
/// быть выключен, а образ всё равно нужен. Раскладка — `ImageLayout`,
/// сеть — `RegistryTransport`.
public struct RegistryClient: Sendable {
    /// Что просим у реестра: и манифест-лист, и одиночный манифест в обеих
    /// редакциях (OCI и docker).
    public static let acceptedManifestTypes = [
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    ].joined(separator: ", ")

    public static let manifestListTypes: Set<String> = [
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
    ]

    private let transport: RegistryTransport
    /// Откуда взять логин и токен: в приложении — Keychain, в тестах — набор в
    /// памяти. `nil` — работаем анонимно, как `docker pull` без `docker login`.
    private let credentialSource: (any RegistryCredentialSource)?
    /// Сколько повторять обрыв связи. Отказ реестра не повторяется никогда.
    private let retry: RegistryRetryPolicy
    /// Сколько места на диске. `nil` — не проверять (тесты, Linux).
    private let availableBytes: (@Sendable () -> Int64?)?
    private let now: @Sendable () -> Date

    public init(
        transport: RegistryTransport,
        availableBytes: (@Sendable () -> Int64?)? = nil,
        credentials: (any RegistryCredentialSource)? = nil,
        retry: RegistryRetryPolicy = .standard,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.transport = transport
        self.availableBytes = availableBytes
        self.credentialSource = credentials
        self.retry = retry
        self.now = now
    }

    /// Что предстоит скачать: объём и число слоёв.
    ///
    /// Спрашивается **до** первой загрузки: доступ (или его отсутствие) и
    /// размер выясняются по манифесту, поэтому «нужны учётные данные»
    /// появляется сразу, а не через восемь минут ожидания (`t_0a098f2a`).
    public struct Plan: Equatable, Sendable {
        public var reference: String
        public var registry: String
        public var digest: String
        public var layers: [OCIDescriptor]
        /// Все байты образа — конфиг плюс слои.
        public var totalBytes: Int64
        /// Учётные данные, с которыми реестр согласился работать: `nil` — анонимно.
        public var login: String?

        public var layerCount: Int { layers.count }

        /// Крупный образ: больше 200 МБ. Такой стоит показать с объёмом и
        /// оценкой времени до того, как он начнёт тянуться.
        public var isLarge: Bool { totalBytes >= 200 * 1024 * 1024 }

        /// Сколько примерно ждать на скорости `bytesPerSecond`.
        public func estimatedSeconds(bytesPerSecond: Double = 5 * 1024 * 1024) -> Int {
            guard bytesPerSecond > 0 else { return 0 }
            return Int((Double(totalBytes) / bytesPerSecond).rounded())
        }

        public func estimatedText(bytesPerSecond: Double = 5 * 1024 * 1024) -> String {
            let seconds = estimatedSeconds(bytesPerSecond: bytesPerSecond)
            if seconds < 60 { return "меньше минуты" }
            let minutes = Int((Double(seconds) / 60).rounded())
            return "≈ \(minutes) мин"
        }
    }

    /// Проверка доступа и объёма без скачивания: то же, что делает `pull`
    /// первым делом, но наружу — только план.
    public func plan(reference raw: String) async throws -> Plan {
        guard let reference = RegistryReference.parse(raw) else {
            throw RegistryError.badReference(raw)
        }
        return try await resolve(reference).plan
    }

    /// Скачивает образ и кладёт его в хранилище. Возвращает запись для списка.
    ///
    /// Отмена — через `Task.checkCancellation()`: задача скачивания в приложении
    /// отменяется кнопкой, и недокачанный блоб не должен остаться на диске.
    public func pull(
        reference raw: String,
        into layout: ImageLayout,
        progress: (@Sendable (PullProgress) -> Void)? = nil
    ) async throws -> StoredImage {
        guard let reference = RegistryReference.parse(raw) else {
            throw RegistryError.badReference(raw)
        }
        try Task.checkCancellation()
        try layout.prepare()
        progress?(PullProgress(phase: .starting))

        // Один заход за доступом, манифестом и конфигом: отказ реестра
        // (429/401) выходит здесь же, до первого байта слоёв.
        let resolved = try await resolve(reference)
        let plan = resolved.plan
        let manifest = resolved.manifest
        let configData = resolved.configData
        let authorization = resolved.authorization
        // Объём известен — показываем его до скачивания, а не «получаю
        // манифест…» на два гигабайта.
        progress?(
            PullProgress(
                totalBytes: plan.totalBytes,
                layersKnown: plan.layerCount,
                phase: .starting
            )
        )

        // Манифест и конфиг — маленькие, их кладём целиком; слои — потоком.
        let manifestDigest = try layout.storeBlob(manifest.body, expecting: manifest.digest)
        try layout.storeBlob(configData, expecting: resolved.configDigest)

        let layers = manifest.layers
        let totalBytes = Int64(configData.count)
            + layers.reduce(Int64(0)) { $0 + $1.size }
        try checkSpace(layers: layers, configBytes: Int64(configData.count), layout: layout)

        // Уже лежащие блобы в счёт идут с первого же снимка: иначе знаменатель
        // включает конфиг, а числитель — нет, и «скачано X из Y» не сходится
        // даже на готовом образе. Конфиг уже на месте к этому моменту.
        let present = layers.filter { layout.hasBlob($0.digest) }
        let presentBytes = present.reduce(Int64(0)) { $0 + $1.size }
        let counter = DownloadCounter(
            bytes: Int64(configData.count) + presentBytes,
            layersDone: present.count
        )
        let known = max(layers.count, 1)

        // Скорость и остаток считаются по отсчётам байтов: знаем точный общий
        // объём из манифеста, поэтому ETA — арифметика, а не догадка. При
        // параллельной загрузке отсчёт один на все слои: сумма важнее того, кто
        // именно её принёс.
        let meter = TransferMeter()
        // Поток отдаёт куски по 64 КБ: на крупном образе это тысячи событий.
        // Экран обновляем до пяти раз в секунду, смену фазы — всегда.
        let throttle = ProgressThrottle()
        let emit: @Sendable (DownloadCounter.Snapshot, PullProgress.Phase) -> Void = {
            [totalBytes, meter, throttle, now, progress, known] snapshot, phase in
            guard throttle.shouldEmit(phase, at: now(), key: snapshot.active) else { return }
            let estimate = meter.sample(bytes: snapshot.bytes, total: totalBytes, at: now())
            progress?(
                PullProgress(
                    downloadedBytes: snapshot.bytes,
                    totalBytes: totalBytes,
                    // Байты кончились — это честные 100 %, а не 99: дальше идёт
                    // названный этап проверки, а не застывшая полоса.
                    fraction: totalBytes > 0
                        ? min(1, Double(snapshot.bytes) / Double(totalBytes))
                        : 0,
                    layersDone: min(snapshot.layersDone, known),
                    layersKnown: known,
                    phase: phase,
                    bytesPerSecond: estimate.bytesPerSecond,
                    secondsRemaining: estimate.secondsRemaining,
                    activeLayers: snapshot.active
                )
            )
        }
        emit(counter.snapshot, .downloading)

        // Параллельно, крупными блоками, без дублей: очередь решает
        // `LayerSchedule`, скользящее окно — `LayerDownloader`.
        let schedule = LayerSchedule.standard
        let queued = schedule.queued(layers, present: { layout.hasBlob($0) })
        try await LayerDownloader.run(
            queued,
            concurrency: schedule.concurrency,
            counter: counter,
            onProgress: { emit($0, .downloading) }
        ) { layer, onBytes in
            try await self.downloadBlob(
                layer,
                reference: reference,
                authorization: authorization,
                into: layout,
                onBytes: onBytes
            )
        }

        // Слои на месте — проверяем, что каждый блоб действительно лёг по своему
        // digest. Только после этого образ считается скачанным: застывших
        // процентов на «почти готово» не бывает, есть названный этап.
        emit(counter.snapshot, .verifying)
        for layer in layers where !layout.hasBlob(layer.digest) {
            throw RegistryError.digestMismatch(expected: layer.digest, actual: "блоба нет в хранилище")
        }
        emit(
            DownloadCounter.Snapshot(
                bytes: totalBytes,
                layersDone: layers.count,
                active: 0,
                peakActive: counter.snapshot.peakActive
            ),
            .registering
        )

        let platform = OCIPlatform(architecture: "arm64", os: "linux", variant: nil)
        let descriptor = OCIDescriptor(
            mediaType: manifest.mediaType,
            digest: manifestDigest,
            size: Int64(manifest.body.count),
            platform: platform,
            annotations: [
                ImageLayout.referenceAnnotation: reference.display,
                ImageLayout.downloadedAtAnnotation: Self.iso8601(now()),
                ImageLayout.registryAnnotation: reference.registry,
            ]
        )
        try layout.addImage(descriptor)

        let stored = StoredImage(
            reference: reference.display,
            digest: manifestDigest,
            sizeBytes: layout.imageSize(digest: manifestDigest),
            platform: platform.text,
            downloadedAt: now(),
            sourceRegistry: reference.registry
        )
        progress?(
            PullProgress(
                downloadedBytes: totalBytes,
                totalBytes: totalBytes,
                fraction: 1,
                layersDone: known,
                layersKnown: known,
                phase: .registering
            )
        )
        return stored
    }

    // MARK: - Авторизация

    /// Чем подписан запрос к реестру.
    /// Вход в реестр. Открыт внутрь модуля: браузер каталога
    /// (`RegistryBrowse`) ходит за токеном тем же путём, а не вторым.
    enum Authorization {
        /// Токена нет: реестр пускает и так (или примет отказ в лицо).
        case anonymous
        /// Bearer-токен с сервиса авторизации (`auth.docker.io` и такие же).
        case token(String)
        /// Basic: закрытый реестр или реестр, не умеющий Bearer.
        case basic(login: String, token: String)

        /// Логин, под которым ходим. `nil` — анонимно: так понятно, повысился
        /// ли предел после входа.
        var login: String? {
            if case .basic(let login, _) = self { return login }
            return nil
        }

        func apply(to headers: inout [String: String]) {
            switch self {
            case .anonymous:
                return
            case .token(let token):
                headers["Authorization"] = "Bearer \(token)"
            case .basic(let login, let token):
                let pair = Data("\(login):\(token)".utf8).base64EncodedString()
                headers["Authorization"] = "Basic \(pair)"
            }
        }
    }

    /// Что выяснили до первого байта слоёв: доступ, манифест, конфиг и объём.
    private struct Resolved {
        var plan: Plan
        var manifest: ManifestDocument
        var configData: Data
        var configDigest: String
        var authorization: Authorization
    }

    /// `GET /v2/` → разбор `WWW-Authenticate`. С учётными данными просим токен
    /// уже от своего имени: у Docker Hub это и есть повышение лимита.
    ///
    /// Отказ реестра (429 и `toomanyrequests`) выходит **на этом же ответе** и
    /// не повторяется: повтор — только для обрыва связи (`send`).
    func authorize(_ reference: RegistryReference) async throws -> Authorization {
        let credentials = credentialSource?.credentials(for: reference.registry)
        var probeHeaders: [String: String] = [:]
        if let credentials {
            Authorization.basic(login: credentials.login, token: credentials.token).apply(to: &probeHeaders)
        }
        let probeURL = URL(string: "https://\(reference.registry)/v2/")!
        let probe = try await send(RegistryRequest(url: probeURL, headers: probeHeaders))

        switch probe.status {
        case 200:
            // Реестр пускает и без токена. Если человек вошёл — ходим под его
            // именем: у Docker Hub именно логин поднимает предел загрузок.
            if let credentials {
                return .basic(login: credentials.login, token: credentials.token)
            }
            return .anonymous
        case 401, 403:
            if Self.isRateLimit(probe) { throw RegistryError.rateLimited(registry: reference.registry) }
        case 429:
            throw RegistryError.rateLimited(registry: reference.registry)
        default:
            throw RegistryError.unexpectedStatus(code: probe.status, message: Self.text(of: probe.body))
        }

        guard let challenge = RegistryChallenge.parse(probe.header("WWW-Authenticate")) else {
            // Реестр не сказал, как входить. С учётными данными пробуем Basic:
            // так пускают простые закрытые реестры.
            if let credentials {
                return .basic(login: credentials.login, token: credentials.token)
            }
            throw RegistryError.unauthorized(reference.display)
        }
        guard challenge.scheme.lowercased() == "bearer" else {
            if let credentials {
                return .basic(login: credentials.login, token: credentials.token)
            }
            throw RegistryError.unauthorized(reference.display)
        }
        return .token(try await bearerToken(challenge: challenge, reference: reference, credentials: credentials))
    }

    /// Токен сервиса авторизации. `credentials` уходят Basic-заголовком:
    /// Docker Hub по ним выдаёт токен с лимитом вошедшего, а не анонима.
    private func bearerToken(
        challenge: RegistryChallenge,
        reference: RegistryReference,
        credentials: RegistryCredentials?
    ) async throws -> String {
        guard let realm = challenge.parameters["realm"],
              var components = URLComponents(string: realm) else {
            if let credentials {
                return try Self.basicHeader(credentials)
            }
            throw RegistryError.unauthorized(reference.display)
        }
        var items = components.queryItems ?? []
        if let service = challenge.parameters["service"] {
            items.append(URLQueryItem(name: "service", value: service))
        }
        // Scope — по запрошенному репозиторию, а не по копии из ответа реестра.
        // ghcr.io присылает в `WWW-Authenticate` шаблон
        // `repository:user/image:pull`: токен по нему не даёт доступа ни к чему,
        // и **публичный** образ отвечает 403 (проверено 14.12.2026). Если реестр
        // назвал в своём scope именно наш репозиторий — берём его: прав там
        // может быть больше, чем один `pull`.
        let requested = "repository:\(reference.repository):pull"
        let scope = challenge.parameters["scope"].flatMap {
            $0.contains(reference.repository) ? $0 : nil
        } ?? requested
        items.append(URLQueryItem(name: "scope", value: scope))
        components.queryItems = items
        guard let tokenURL = components.url else {
            throw RegistryError.unauthorized(reference.display)
        }
        var headers: [String: String] = [:]
        if let credentials {
            headers["Authorization"] = try Self.basicHeader(credentials)
        }
        let response = try await send(RegistryRequest(url: tokenURL, headers: headers))
        switch response.status {
        case 200:
            break
        case 401, 403:
            // Учётные данные не приняли — говорим «нужен вход», а не «нет сети».
            if Self.isRateLimit(response) { throw RegistryError.rateLimited(registry: reference.registry) }
            throw RegistryError.unauthorized(reference.display)
        case 429:
            throw RegistryError.rateLimited(registry: reference.registry)
        default:
            throw RegistryError.unexpectedStatus(code: response.status, message: Self.text(of: response.body))
        }
        let token = (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any])
            .flatMap { ($0["token"] as? String) ?? ($0["access_token"] as? String) }
        guard let token, !token.isEmpty else {
            throw RegistryError.unauthorized(reference.display)
        }
        return token
    }

    private static func basicHeader(_ credentials: RegistryCredentials) throws -> String {
        // Токен не попадает ни в журнал, ни в описание ошибки: строка живёт
        // только в заголовке запроса.
        "Basic " + Data("\(credentials.login):\(credentials.token)".utf8).base64EncodedString()
    }

    /// Ответ реестра «не пущу»: лимит или закрытый образ.
    static func isRateLimit(_ response: RegistryResponse) -> Bool {
        if response.status == 429 { return true }
        let body = String(data: response.body, encoding: .utf8)?.lowercased() ?? ""
        return body.contains("toomanyrequests") || body.contains("too many requests")
    }

    /// Запрос с повтором только на обрыв связи. Пауза растёт вдвое, попыток —
    /// `retry.attempts`, и на этом всё: восемь минут ожидания повторяются не
    /// должны (`t_0a098f2a`).
    func send(_ request: RegistryRequest) async throws -> RegistryResponse {
        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                return try await transport.get(request)
            } catch {
                if Self.isCancellation(error) { throw error }
                guard Self.isRetryable(error), attempt < max(retry.attempts, 1) else {
                    if let registry = error as? RegistryError { throw registry }
                    throw RegistryError.transferInterrupted(Self.description(of: error))
                }
                try? await Task.sleep(for: retry.delay(forAttempt: attempt + 1))
                attempt += 1
            }
        }
    }

    // MARK: - Доступ, манифест и объём

    /// Один заход: доступ → манифест (и вариант arm64) → конфиг → объём.
    ///
    /// Всё это **до** скачивания слоёв: отказ и размер видны сразу, а не после
    /// двух гигабайт.
    private func resolve(_ reference: RegistryReference) async throws -> Resolved {
        let authorization = try await authorize(reference)
        try Task.checkCancellation()

        var manifest = try await manifest(for: reference, at: reference.manifestReference, authorization: authorization)
        if manifest.isIndex {
            // В манифест-листе по варианту на платформу: берём linux/arm64 и
            // говорим словами, если его нет.
            let selected = try selectArm64(from: manifest.children, reference: reference)
            manifest = try await self.manifest(for: reference, at: selected.digest, authorization: authorization)
            if manifest.isIndex {
                // Вложенный индекс — редкость; второй раз спускаемся так же.
                let deeper = try selectArm64(from: manifest.children, reference: reference)
                manifest = try await self.manifest(for: reference, at: deeper.digest, authorization: authorization)
            }
        }
        guard let configDescriptor = manifest.config else {
            throw RegistryError.manifestUnreadable("в манифесте нет конфига образа")
        }
        let configData = try await blobData(configDescriptor, reference: reference, authorization: authorization)
        try verifyPlatform(ofConfig: configData, reference: reference)

        let totalBytes = Int64(configData.count)
            + manifest.layers.reduce(Int64(0)) { $0 + $1.size }
        let plan = Plan(
            reference: reference.display,
            registry: reference.registry,
            digest: manifest.digest,
            layers: manifest.layers,
            totalBytes: totalBytes,
            login: authorization.login
        )
        return Resolved(
            plan: plan,
            manifest: manifest,
            configData: configData,
            configDigest: configDescriptor.digest,
            authorization: authorization
        )
    }


    // MARK: - Манифест

    private struct ManifestDocument {
        var mediaType: String
        var digest: String
        var body: Data
        var config: OCIDescriptor?
        var layers: [OCIDescriptor]
        var children: [OCIDescriptor]

        var isIndex: Bool { !children.isEmpty }
    }

    private struct RawManifest: Decodable {
        var mediaType: String?
        var config: OCIDescriptor?
        var layers: [OCIDescriptor]?
        var manifests: [OCIDescriptor]?
    }

    private func manifest(
        for reference: RegistryReference,
        at name: String,
        authorization: Authorization
    ) async throws -> ManifestDocument {
        var headers = ["Accept": Self.acceptedManifestTypes]
        authorization.apply(to: &headers)
        let url = URL(string: "https://\(reference.registry)/v2/\(reference.repository)/manifests/\(name)")!
        let response = try await send(RegistryRequest(url: url, headers: headers))
        switch response.status {
        case 200: break
        case 401, 403:
            if Self.isRateLimit(response) { throw RegistryError.rateLimited(registry: reference.registry) }
            throw RegistryError.unauthorized(reference.display)
        case 404: throw RegistryError.notFound(reference.display)
        case 429: throw RegistryError.rateLimited(registry: reference.registry)
        default:
            throw RegistryError.unexpectedStatus(code: response.status, message: Self.text(of: response.body))
        }
        let digest = SHA256.digest(of: response.body)
        if let claimed = response.header("Docker-Content-Digest"),
           claimed.hasPrefix("sha256:"), claimed != digest {
            throw RegistryError.digestMismatch(expected: claimed, actual: digest)
        }
        let raw: RawManifest
        do {
            raw = try JSONDecoder().decode(RawManifest.self, from: response.body)
        } catch {
            throw RegistryError.manifestUnreadable(String(describing: error))
        }
        let headerType = response.header("Content-Type")?
            .split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces) }
        let mediaType = raw.mediaType ?? headerType ?? "application/vnd.oci.image.manifest.v1+json"
        return ManifestDocument(
            mediaType: mediaType,
            digest: digest,
            body: response.body,
            config: raw.config,
            layers: raw.layers ?? [],
            children: raw.manifests ?? []
        )
    }

    /// Выбор linux/arm64 из манифест-листа. Чужую архитектуру называем словами
    /// тем же текстом, что и проверка движка (`ImagePlatformInfo`), а не сырым
    /// JSON: человеку нужен ответ «возьми arm64-вариант», а не список полей.
    private func selectArm64(from children: [OCIDescriptor], reference: RegistryReference) throws -> OCIDescriptor {
        if let match = children.first(where: { $0.platform?.os == "linux" && $0.platform?.architecture == "arm64" }) {
            return match
        }
        let variants = children.compactMap { $0.platform?.text }
        try ImagePlatformInfo(variants: variants).verify(image: reference.display)
        throw RegistryError.unsupportedPlatform(reference.display)
    }

    // MARK: - Конфиг и платформа

    private func blobData(
        _ descriptor: OCIDescriptor,
        reference: RegistryReference,
        authorization: Authorization
    ) async throws -> Data {
        var headers: [String: String] = [:]
        authorization.apply(to: &headers)
        let url = URL(string: "https://\(reference.registry)/v2/\(reference.repository)/blobs/\(descriptor.digest)")!
        let response = try await send(RegistryRequest(url: url, headers: headers))
        switch response.status {
        case 200: break
        case 401, 403:
            if Self.isRateLimit(response) { throw RegistryError.rateLimited(registry: reference.registry) }
            throw RegistryError.unauthorized(reference.display)
        case 404: throw RegistryError.notFound(reference.display)
        case 429: throw RegistryError.rateLimited(registry: reference.registry)
        default:
            throw RegistryError.unexpectedStatus(code: response.status, message: Self.text(of: response.body))
        }
        return response.body
    }

    /// В одиночном манифесте платформы нет — она в конфиге образа. Конфиг
    /// маленький, поэтому проверяем его до слоёв: `amd64`-образ не должен
    /// тянуться на сотни мегабайт ради отказа.
    private func verifyPlatform(ofConfig data: Data, reference: RegistryReference) throws {
        struct Config: Decodable {
            var architecture: String?
            var os: String?
        }
        guard let config = try? JSONDecoder().decode(Config.self, from: data),
              let architecture = config.architecture,
              let os = config.os else { return }
        try ImagePlatformInfo(os: os, architecture: architecture).verify(image: reference.display)
    }

    // MARK: - Слои

    private func checkSpace(
        layers: [OCIDescriptor],
        configBytes: Int64,
        layout: ImageLayout
    ) throws {
        guard let availableBytes, let available = availableBytes() else { return }
        // Дважды: сами слои и временный файл, который станет блобом только после
        // проверки контрольной суммы.
        let missing = layers.reduce(Int64(0)) { $0 + (layout.hasBlob($1.digest) ? 0 : $1.size) }
        let required = (missing + configBytes) * 2
        if available < required {
            throw RegistryError.notEnoughSpace(needed: required, available: available)
        }
    }

    /// Скачивает слой в `tmp`, считая SHA-256 по ходу, и только потом переносит
    /// его в блобы. Обрыв связи — повтор; несовпадение суммы — файл удаляем.
    private func downloadBlob(
        _ descriptor: OCIDescriptor,
        reference: RegistryReference,
        authorization: Authorization,
        into layout: ImageLayout,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) async throws -> Int64 {
        let attempts = max(retry.attempts, 1)
        var lastError: Error?
        for attempt in 1...attempts {
            try Task.checkCancellation()
            var headers: [String: String] = [:]
            authorization.apply(to: &headers)
            let url = URL(string: "https://\(reference.registry)/v2/\(reference.repository)/blobs/\(descriptor.digest)")!
            let temporary = try layout.makeTemporaryFile()
            let sink: BlobSink
            do {
                sink = try BlobSink(url: temporary, onBytes: onBytes)
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                throw ImageLayoutError.io("не удалось открыть временный файл: \(error.localizedDescription)")
            }
            do {
                let response = try await transport.download(
                    RegistryRequest(url: url, headers: headers)
                ) { chunk in
                    sink.write(chunk)
                }
                switch response.status {
                case 200:
                    break
                case 401, 403:
                    if Self.isRateLimit(response) { throw RegistryError.rateLimited(registry: reference.registry) }
                    throw RegistryError.unauthorized(reference.display)
                case 404:
                    throw RegistryError.notFound(reference.display)
                case 429:
                    throw RegistryError.rateLimited(registry: reference.registry)
                default:
                    throw RegistryError.unexpectedStatus(
                        code: response.status,
                        message: Self.text(of: response.body)
                    )
                }
                let (actual, written) = try sink.finish()
                guard actual == descriptor.digest else {
                    try? FileManager.default.removeItem(at: temporary)
                    throw RegistryError.digestMismatch(expected: descriptor.digest, actual: actual)
                }
                try Task.checkCancellation()
                try layout.adopt(fileAt: temporary, digest: descriptor.digest)
                return written
            } catch {
                sink.close()
                try? FileManager.default.removeItem(at: temporary)
                if Self.isCancellation(error) { throw error }
                // Повтор — только обрыв связи. Отказ реестра (429, 401) уже
                // случился и повторится тем же ответом: его показываем сразу,
                // а не через три паузы (`t_0a098f2a`).
                guard Self.isRetryable(error), attempt < attempts else {
                    if let registry = error as? RegistryError { throw registry }
                    throw RegistryError.transferInterrupted(Self.description(of: error))
                }
                lastError = error
                try? await Task.sleep(for: retry.delay(forAttempt: attempt + 1))
            }
        }
        throw lastError.map { RegistryError.transferInterrupted($0 is RegistryTransferInterrupted ? Self.description(of: $0) : String(describing: $0)) }
            ?? RegistryError.transferInterrupted("слой не скачался")
    }

    /// Оборвалась передача, а не пришёл отказ: повторяем.
    private static func isRetryable(_ error: Error) -> Bool {
        if error is RegistryTransferInterrupted { return true }
        return false
    }

    private static func description(of error: Error) -> String {
        if let interrupted = error as? RegistryTransferInterrupted { return interrupted.reason }
        return String(describing: error)
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    private static func text(of body: Data) -> String {
        let text = String(data: body, encoding: .utf8) ?? ""
        return text.count > 300 ? String(text.prefix(300)) + "…" : text
    }

    static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func date(fromISO8601 text: String) -> Date? {
        ISO8601DateFormatter().date(from: text)
    }
}

/// Не чаще `interval` раз в секунду — но смену фазы пропускает всегда.
///
/// Поток реестра отдаёт куски по 64 КБ: на 400-мегабайтном образе это шесть
/// тысяч событий, и каждое превращалось бы в обновление экрана. Экран должен
/// обновляться не реже раза в секунду и не чаще пяти: так прогресс живой, а
/// телефон не занят перерисовкой.
final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private let interval: TimeInterval
    private var last = Date.distantPast
    private var lastPhase: PullProgress.Phase?
    private var lastKey = 0

    init(interval: TimeInterval = 0.2) {
        self.interval = interval
    }

    func shouldEmit(_ phase: PullProgress.Phase, at date: Date) -> Bool {
        shouldEmit(phase, at: date, key: 0)
    }

    /// `key` — то, о чём стоит сказать сразу: при параллельной загрузке это
    /// число активных слоёв. Смена фазы и смена числа слоёв проходят всегда,
    /// остальное — не чаще `interval`.
    func shouldEmit(_ phase: PullProgress.Phase, at date: Date, key: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let changed = phase != lastPhase || key != lastKey
        guard changed || date.timeIntervalSince(last) >= interval else { return false }
        last = date
        lastPhase = phase
        lastKey = key
        return true
    }
}

/// Приёмник скачиваемого слоя: файл и SHA-256 по ходу в одном объекте.
///
/// Так замыкание потока не держит изменяемых локальных переменных (Swift 6
/// запрещает их менять из `@Sendable`), а порядок соблюдается блокировкой — как
/// у `PullProgressTracker`.
///
/// Запись крупными блоками: сеть отдаёт куски по 16–64 КБ, а на диск они уходят
/// блоками по `bufferSize` (1 МиБ). Раньше каждый кусок был отдельным `write` —
/// на 372 МБ это тысячи мелких записей. `fsync` — один, в конце слоя: смысла
/// сбрасывать кэш на каждом блоке нет, файл всё равно станет блобом только
/// после проверки суммы.
final class BlobSink: @unchecked Sendable {
    /// Что получилось по факту: сколько блоков и какого размера ушло на диск.
    /// Числа нужны отчёту о скорости, а не догадкам.
    struct Stats: Equatable, Sendable {
        var writes: Int
        var largestWrite: Int
        var syncs: Int
        var bytes: Int64

        static let empty = Stats(writes: 0, largestWrite: 0, syncs: 0, bytes: 0)
    }

    private let lock = NSLock()
    private var handle: FileHandle?
    private var hasher = SHA256()
    private var bytes: Int64 = 0
    private var buffer = Data()
    private let bufferSize: Int
    private var stats = Stats.empty
    /// Ошибка записи на диск (например, кончилось место): отдаём её в конце,
    /// чтобы человек прочитал «нет места», а не «сумма не сошлась».
    private var failure: Error?
    private let onBytes: @Sendable (Int64) -> Void

    init(
        url: URL,
        bufferSize: Int = TransferTuning.writeBufferBytes,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) throws {
        self.handle = try FileHandle(forWritingTo: url)
        self.bufferSize = max(1, bufferSize)
        self.buffer.reserveCapacity(self.bufferSize)
        self.onBytes = onBytes
    }

    func write(_ chunk: Data) {
        lock.lock()
        guard let handle else {
            lock.unlock()
            return
        }
        if buffer.isEmpty, chunk.count >= bufferSize {
            // Блок уже крупный — пишем как есть, без лишней копии.
            writeBlock(chunk, into: handle)
        } else {
            buffer.append(chunk)
            if buffer.count >= bufferSize {
                let block = buffer
                buffer = Data()
                buffer.reserveCapacity(bufferSize)
                writeBlock(block, into: handle)
            }
        }
        if failure == nil {
            hasher.update(chunk)
            bytes += Int64(chunk.count)
        }
        lock.unlock()
        onBytes(Int64(chunk.count))
    }

    /// Один `write` на блок; ошибка запоминается, чтобы всплыть в `finish`.
    private func writeBlock(_ block: Data, into handle: FileHandle) {
        do {
            try handle.write(contentsOf: block)
        } catch {
            failure = failure ?? error
            return
        }
        stats.writes += 1
        stats.largestWrite = max(stats.largestWrite, block.count)
        stats.bytes += Int64(block.count)
    }

    func finish() throws -> (digest: String, bytes: Int64) {
        lock.lock()
        defer { lock.unlock() }
        if let handle, !buffer.isEmpty {
            writeBlock(buffer, into: handle)
            buffer = Data()
        }
        // Один сброс на файл: содержимое должно доехать до диска до того, как
        // файл станет блобом.
        if let handle {
            try? handle.synchronize()
            stats.syncs += 1
        }
        try handle?.close()
        handle = nil
        if let failure { throw failure }
        return (hasher.ociDigest(), bytes)
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        try? handle?.close()
        handle = nil
        buffer = Data()
    }

    var report: Stats {
        lock.lock()
        defer { lock.unlock() }
        return stats
    }
}

/// `WWW-Authenticate: Bearer realm="…",service="…",scope="…"`.
struct RegistryChallenge: Equatable {
    var scheme: String
    var parameters: [String: String]

    static func parse(_ header: String?) -> RegistryChallenge? {
        guard let header, !header.isEmpty else { return nil }
        let parts = header.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2 else { return nil }
        let scheme = String(parts[0])
        var parameters: [String: String] = [:]
        var key = ""
        var value = ""
        var inQuotes = false
        var expectingKey = true
        for character in parts[1] {
            switch character {
            case "\"":
                inQuotes.toggle()
            case "=" where !inQuotes && expectingKey:
                expectingKey = false
            case "," where !inQuotes:
                if !key.isEmpty { parameters[key.lowercased()] = value }
                key = ""; value = ""; expectingKey = true
            case " " where !inQuotes:
                continue
            default:
                if expectingKey { key.append(character) } else { value.append(character) }
            }
        }
        if !key.isEmpty { parameters[key.lowercased()] = value }
        return RegistryChallenge(scheme: scheme, parameters: parameters)
    }
}
