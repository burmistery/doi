// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что известно о теге до скачивания: тег, digest, объём, дата, платформа.
///
/// Объём — **сколько скачается на этот iPhone**, то есть сумма слоёв
/// arm64-варианта, а не «размер образа» из манифест-листа. В листе лежат только
/// размеры манифестов (у `library/nginx:latest` — около двух килобайт), и
/// показывать их человеку было бы обманом (`docs/registry-browser-spec.md`).
public struct RegistryTag: Equatable, Sendable {
    /// Репозиторий ровно так, как его знает реестр: `library/nginx`, `team/app`.
    public var repository: String
    public var tag: String
    /// Digest манифеста **тега**: то, что принимает `docker pull name@digest`.
    public var digest: String
    /// Сколько байт слоёв скачается на arm64.
    public var sizeBytes: Int64
    public var layerCount: Int
    /// Когда образ собран: поле `created` из конфига образа.
    public var createdAt: Date?
    /// Платформа выбранного варианта: `linux/arm64`.
    public var platform: String?
    /// Запустится ли на iPhone: у реестра есть вариант `linux/arm64`.
    public var runsOnIPhone: Bool

    public init(
        repository: String,
        tag: String,
        digest: String,
        sizeBytes: Int64,
        layerCount: Int,
        createdAt: Date? = nil,
        platform: String? = nil,
        runsOnIPhone: Bool
    ) {
        self.repository = repository
        self.tag = tag
        self.digest = digest
        self.sizeBytes = sizeBytes
        self.layerCount = layerCount
        self.createdAt = createdAt
        self.platform = platform
        self.runsOnIPhone = runsOnIPhone
    }
}

/// Метаданные «как в магазине». Их отдаёт только Docker Hub; у прочих реестров
/// поля пустые — и интерфейс обязан сказать «нет описания», а не нарисовать
/// ноль звёзд, которого никто не считал.
public struct RegistryRepositoryInfo: Equatable, Sendable {
    /// Владелец: `library` у официальных образов Hub.
    public var namespace: String
    /// Имя без владельца: `nginx`.
    public var name: String
    public var summary: String?
    public var starCount: Int?
    public var pullCount: Int64?
    /// Официальный образ. `nil` — источник такого не сообщает.
    public var official: Bool?
    public var lastUpdated: Date?
    /// Откуда метаданные: `Docker Hub` или адрес реестра. Нужен, чтобы экран
    /// мог честно сказать, почему описания нет.
    public var source: String

    public init(
        namespace: String,
        name: String,
        summary: String? = nil,
        starCount: Int? = nil,
        pullCount: Int64? = nil,
        official: Bool? = nil,
        lastUpdated: Date? = nil,
        source: String
    ) {
        self.namespace = namespace
        self.name = name
        self.summary = summary
        self.starCount = starCount
        self.pullCount = pullCount
        self.official = official
        self.lastUpdated = lastUpdated
        self.source = source
    }

    /// Есть ли что показывать из «магазинного» блока.
    public var hasStoreMetadata: Bool {
        summary != nil || starCount != nil || official != nil || lastUpdated != nil
    }
}

/// Одна находка поиска по Docker Hub.
public struct RegistrySearchHit: Equatable, Sendable {
    public var namespace: String
    public var name: String
    public var summary: String?
    public var starCount: Int?
    public var pullCount: Int64?
    public var official: Bool

    public init(
        namespace: String,
        name: String,
        summary: String? = nil,
        starCount: Int? = nil,
        pullCount: Int64? = nil,
        official: Bool = false
    ) {
        self.namespace = namespace
        self.name = name
        self.summary = summary
        self.starCount = starCount
        self.pullCount = pullCount
        self.official = official
    }

    /// Репозиторий целиком, как его знает реестр: `library/redis`, `grafana/grafana`.
    public var repository: String {
        namespace.isEmpty || namespace == name ? name : "\(namespace)/\(name)"
    }
}

/// Кэш ответов реестра на время работы приложения.
///
/// Без него каждый вход в экран — это запросы к реестру, а у Docker Hub ещё и
/// расход лимита анонимных обращений. Кэш живёт в памяти: списки тегов меняются,
/// и устаревший список хуже секунды ожидания, а на диск класть нечего.
///
/// Внутри — `Any` под замком: слотов немного, а обобщённый словарь на каждый тип
/// ответа дороже, чем польза от него.
public final class RegistryBrowseCache: @unchecked Sendable {
    private struct Slot {
        var value: Any
        var expiresAt: Date
    }

    private let lock = NSLock()
    private var slots: [String: Slot] = [:]

    public init() {}

    public func value<T>(_ key: String, now: Date) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let slot = slots[key] else { return nil }
        if slot.expiresAt <= now {
            slots.removeValue(forKey: key)
            return nil
        }
        return slot.value as? T
    }

    public func store<T>(_ value: T, for key: String, ttl: TimeInterval, now: Date) {
        lock.lock()
        defer { lock.unlock() }
        slots[key] = Slot(value: value, expiresAt: now.addingTimeInterval(ttl))
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        slots.removeAll()
    }
}

/// Чтение реестра «как из магазина»: список образов, теги, карточка тега,
/// описание и звёзды у Docker Hub.
///
/// Универсальная часть — OCI Distribution API, и она работает с любым реестром:
/// `tags/list`, манифест, конфиг. Магазинные метаданные есть только у Hub и
/// только по его собственному API (`hub.docker.com`), а не по Distribution.
///
/// Вход в реестр не повторяется второй раз: `authorize` и `send` — те же, что у
/// `RegistryClient`, поэтому 401, 429 и обрыв связи ведут себя одинаково с
/// загрузкой образа.
public struct RegistryBrowser: Sendable {
    /// Где лежат метаданные магазина. Хост Hub, а не адрес реестра: у
    /// `registry-1.docker.io` такого API нет.
    public static let hubMetadataHost = "docker.io"
    public static let hubMetadataURL = "https://hub.docker.com/v2"

    /// Сколько тегов просим у реестра за одну страницу.
    public static let pageSize = 100
    /// Сколько страниц листаем: 5 × 100 — потолок, дальше это уже не браузер.
    public static let maxPages = 5

    /// Сколько живут ответы в кэше.
    public static let tagListTTL: TimeInterval = 5 * 60
    public static let tagDetailTTL: TimeInterval = 10 * 60
    public static let searchTTL: TimeInterval = 5 * 60
    public static let infoTTL: TimeInterval = 30 * 60
    public static let catalogTTL: TimeInterval = 10 * 60

    private let client: RegistryClient
    /// Учётные данные нужны и каталогу: он ходит без токена репозитория.
    private let credentialSource: (any RegistryCredentialSource)?
    private let cache: RegistryBrowseCache?
    private let now: @Sendable () -> Date

    public init(
        transport: RegistryTransport,
        credentials: (any RegistryCredentialSource)? = nil,
        cache: RegistryBrowseCache? = nil,
        retry: RegistryRetryPolicy = .standard,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.client = RegistryClient(
            transport: transport,
            credentials: credentials,
            retry: retry,
            now: now
        )
        self.credentialSource = credentials
        self.cache = cache
        self.now = now
    }

    // MARK: - Список образов реестра

    /// `/v2/_catalog`. У Docker Hub и ghcr он закрыт даже с pull-токеном
    /// (проверено), поэтому закрытый каталог — не поломка, а обычный ответ:
    /// экран предложит ввести имя репозитория руками.
    public func repositories(registry: String, limit: Int = 200) async throws -> [String] {
        let host = Self.host(registry)
        let key = "catalog|\(host)|\(limit)"
        if let cached: [String] = cache?.value(key, now: now()) { return cached }
        var headers: [String: String] = ["Accept": "application/json"]
        // Каталогу нужны права на весь реестр, а не на один репозиторий: пробуем
        // тем, что есть (Basic вошедшего), и не выпрашиваем токен на чужой scope.
        if let credentials = credentialSource?.credentials(for: host) {
            let pair = Data("\(credentials.login):\(credentials.token)".utf8).base64EncodedString()
            headers["Authorization"] = "Basic \(pair)"
        }
        guard let url = URL(string: "https://\(host)/v2/_catalog?n=\(Self.pageSize)") else {
            throw RegistryError.badReference(host)
        }
        let response = try await client.send(RegistryRequest(url: url, headers: headers))
        switch response.status {
        case 200:
            break
        case 404:
            throw RegistryError.catalogUnavailable(host)
        case 401, 403:
            throw RegistryError.catalogUnavailable(host)
        case 429:
            throw RegistryError.rateLimited(registry: host)
        default:
            throw RegistryError.unexpectedStatus(code: response.status, message: Self.text(of: response.body))
        }
        var collected = try Self.catalog(from: response.body)
        var path = Self.nextPage(from: response.header("Link"))
        var pages = 1
        while let next = path, collected.count < limit, pages < Self.maxPages {
            try Task.checkCancellation()
            guard let url = URL(string: "https://\(host)\(next)") else { break }
            let page = try await client.send(RegistryRequest(url: url, headers: headers))
            guard page.status == 200 else { break }
            collected.append(contentsOf: try Self.catalog(from: page.body))
            path = Self.nextPage(from: page.header("Link"))
            pages += 1
        }
        let result = Array(Self.unique(collected).prefix(limit))
        cache?.store(result, for: key, ttl: Self.catalogTTL, now: now())
        return result
    }

    // MARK: - Теги

    /// Теги репозитория. Порядок — как отдал реестр (у Hub по алфавиту).
    /// Сортировать по дате нельзя: дата лежит в манифесте каждого тега, а это
    /// двести запросов на один экран.
    public func tags(registry: String, repository: String, limit: Int = 200) async throws -> [String] {
        let host = Self.host(registry)
        let repository = Self.repositoryName(registry: host, repository: repository)
        let key = "tags|\(host)|\(repository)|\(limit)"
        if let cached: [String] = cache?.value(key, now: now()) { return cached }

        let authorization = try await client.authorize(
            RegistryReference(registry: host, repository: repository, tag: "browse")
        )
        var collected: [String] = []
        var path: String? = "/v2/\(repository)/tags/list?n=\(Self.pageSize)"
        var pages = 0
        while let current = path, pages < Self.maxPages, collected.count < limit {
            try Task.checkCancellation()
            let response = try await get(current, host: host, authorization: authorization)
            try Self.check(response, registry: host, repository: repository, tag: nil)
            collected.append(contentsOf: try Self.tags(from: response.body, repository: repository))
            path = Self.nextPage(from: response.header("Link"))
            pages += 1
        }
        let result = Array(Self.unique(collected).prefix(limit))
        cache?.store(result, for: key, ttl: Self.tagListTTL, now: now())
        return result
    }

    // MARK: - Карточка тега

    /// Что за тегом: digest, объём к скачиванию, дата, платформа.
    ///
    /// Два запроса у одиночного манифеста (манифест и конфиг) и три у
    /// манифест-листа (лист, arm64-манифест, конфиг). Конфиг нужен ради даты и
    /// платформы: в манифесте их нет.
    public func tag(registry: String, repository: String, tag: String) async throws -> RegistryTag {
        let host = Self.host(registry)
        let repository = Self.repositoryName(registry: host, repository: repository)
        let key = "tag|\(host)|\(repository)|\(tag)"
        if let cached: RegistryTag = cache?.value(key, now: now()) { return cached }

        let reference = RegistryReference(registry: host, repository: repository, tag: tag)
        let authorization = try await client.authorize(reference)
        let top = try await manifest(
            reference: reference,
            at: tag,
            authorization: authorization
        )
        var chosen = top
        var platform: String?
        var runsOnIPhone = true
        if top.isIndex {
            let child = Self.pickChild(from: top.children)
            chosen = try await manifest(
                reference: reference,
                at: child.descriptor.digest,
                authorization: authorization
            )
            platform = child.platform
            runsOnIPhone = child.arm64
        }
        // Платформу одиночного манифеста даёт конфиг: в нём `os` и `architecture`.
        var createdAt: Date?
        if let config = chosen.config {
            if let data = try? await blobData(
                config.digest,
                reference: reference,
                authorization: authorization
            ) {
                let fields = Self.configFields(from: data)
                createdAt = fields.created
                if platform == nil, let os = fields.os, let architecture = fields.architecture {
                    platform = "\(os)/\(architecture)"
                    runsOnIPhone = os == "linux" && architecture == "arm64"
                }
            }
        }
        let size = chosen.layers.reduce(Int64(0)) { $0 + $1.size }
        let result = RegistryTag(
            repository: repository,
            tag: tag,
            digest: top.digest,
            sizeBytes: size,
            layerCount: chosen.layers.count,
            createdAt: createdAt,
            platform: platform,
            runsOnIPhone: runsOnIPhone
        )
        cache?.store(result, for: key, ttl: Self.tagDetailTTL, now: now())
        return result
    }

    // MARK: - Docker Hub: поиск и метаданные

    /// Поиск по Docker Hub. Есть только у Hub: у прочих реестров поиска нет
    /// вовсе — там либо `_catalog`, либо имя руками.
    public func searchDockerHub(_ query: String, limit: Int = 25) async throws -> [RegistrySearchHit] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let key = "search|\(text.lowercased())|\(limit)"
        if let cached: [RegistrySearchHit] = cache?.value(key, now: now()) { return cached }

        var components = URLComponents(string: "\(Self.hubMetadataURL)/search/repositories/")!
        components.queryItems = [
            URLQueryItem(name: "query", value: text),
            URLQueryItem(name: "page_size", value: String(min(max(limit, 1), 100))),
        ]
        guard let url = components.url else { throw RegistryError.badReference(text) }
        let response = try await client.send(RegistryRequest(url: url, headers: ["Accept": "application/json"]))
        switch response.status {
        case 200:
            break
        case 429:
            throw RegistryError.rateLimited(registry: RegistryReference.defaultRegistry)
        case 401, 403:
            throw RegistryError.unauthorized("Docker Hub")
        default:
            throw RegistryError.unexpectedStatus(code: response.status, message: Self.text(of: response.body))
        }
        let hits = try Self.searchHits(from: response.body, limit: limit)
        cache?.store(hits, for: key, ttl: Self.searchTTL, now: now())
        return hits
    }

    /// Описание, звёзды, официальность. У не-Hub реестра метаданных нет — и это
    /// не ошибка: возвращаем пустую карточку с названием источника, чтобы экран
    /// сказал «реестр описаний не отдаёт», а не показал ноль звёзд.
    public func info(registry: String, repository: String) async throws -> RegistryRepositoryInfo {
        let host = Self.host(registry)
        let repository = Self.repositoryName(registry: host, repository: repository)
        let key = "info|\(host)|\(repository)"
        if let cached: RegistryRepositoryInfo = cache?.value(key, now: now()) { return cached }

        guard RegistryCredentials.isDockerHub(host) else {
            let empty = RegistryRepositoryInfo(
                namespace: Self.namespace(of: repository),
                name: Self.shortName(of: repository),
                source: host
            )
            cache?.store(empty, for: key, ttl: Self.infoTTL, now: now())
            return empty
        }

        guard let url = URL(string: "\(Self.hubMetadataURL)/repositories/\(repository)/") else {
            throw RegistryError.badReference(repository)
        }
        let response = try await client.send(RegistryRequest(url: url, headers: ["Accept": "application/json"]))
        switch response.status {
        case 200:
            break
        case 404:
            throw RegistryError.repositoryNotFound(Self.displayName(of: repository))
        case 429:
            throw RegistryError.rateLimited(registry: RegistryReference.defaultRegistry)
        default:
            throw RegistryError.unexpectedStatus(code: response.status, message: Self.text(of: response.body))
        }
        guard let info = Self.repositoryInfo(from: response.body, source: "Docker Hub") else {
            throw RegistryError.manifestUnreadable("ответ Hub без полей репозитория")
        }
        cache?.store(info, for: key, ttl: Self.infoTTL, now: now())
        return info
    }

    // MARK: - Имена

    /// Адрес реестра в том написании, в котором к нему ходят: `docker.io` —
    /// это `registry-1.docker.io`.
    public static func host(_ registry: String) -> String {
        RegistryCredentials.host(for: registry)
    }

    /// Репозиторий в написании реестра: у Hub короткое имя живёт в `library/`.
    public static func repositoryName(registry: String, repository: String) -> String {
        var name = repository.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while name.hasPrefix("/") { name.removeFirst() }
        while name.hasSuffix("/") { name.removeLast() }
        guard !name.isEmpty else { return name }
        // Полное имя с адресом — берём только хвост: реестр уже выбран полем.
        let host = Self.host(registry)
        if name.hasPrefix("\(host)/") {
            name = String(name.dropFirst(host.count + 1))
        }
        if RegistryCredentials.isDockerHub(host), !name.contains("/") {
            name = "library/\(name)"
        }
        return name
    }

    /// Имя репозитория для человека: без `library/`.
    public static func displayName(of repository: String) -> String {
        let name = repository
        guard name.hasPrefix("library/") else { return name }
        return String(name.dropFirst("library/".count))
    }

    static func namespace(of repository: String) -> String {
        guard let slash = repository.lastIndex(of: "/") else { return "library" }
        return String(repository[repository.startIndex..<slash])
    }

    static func shortName(of repository: String) -> String {
        guard let slash = repository.lastIndex(of: "/") else { return repository }
        return String(repository[repository.index(after: slash)...])
    }

    // MARK: - Запросы

    private func get(
        _ path: String,
        host: String,
        authorization: RegistryClient.Authorization
    ) async throws -> RegistryResponse {
        var headers = ["Accept": "application/json"]
        authorization.apply(to: &headers)
        guard let url = URL(string: "https://\(host)\(path)") else {
            throw RegistryError.badReference(path)
        }
        return try await client.send(RegistryRequest(url: url, headers: headers))
    }

    private struct Manifest {
        var digest: String
        var config: OCIDescriptor?
        var layers: [OCIDescriptor]
        var children: [OCIDescriptor]

        var isIndex: Bool { !children.isEmpty }
    }

    private func manifest(
        reference: RegistryReference,
        at name: String,
        authorization: RegistryClient.Authorization
    ) async throws -> Manifest {
        var headers = ["Accept": RegistryClient.acceptedManifestTypes]
        authorization.apply(to: &headers)
        guard let url = URL(string: "https://\(reference.registry)/v2/\(reference.repository)/manifests/\(name)") else {
            throw RegistryError.badReference(name)
        }
        let response = try await client.send(RegistryRequest(url: url, headers: headers))
        try Self.check(response, registry: reference.registry, repository: reference.repository, tag: name)
        struct RawManifest: Decodable {
            var config: OCIDescriptor?
            var layers: [OCIDescriptor]?
            var manifests: [OCIDescriptor]?
        }
        guard let raw = try? JSONDecoder().decode(RawManifest.self, from: response.body) else {
            throw RegistryError.manifestUnreadable("ответ не похож на манифест OCI")
        }
        let digest = response.header("Docker-Content-Digest").flatMap { $0.hasPrefix("sha256:") ? $0 : nil }
            ?? SHA256.digest(of: response.body)
        return Manifest(
            digest: digest,
            config: raw.config,
            layers: raw.layers ?? [],
            children: raw.manifests ?? []
        )
    }

    private func blobData(
        _ digest: String,
        reference: RegistryReference,
        authorization: RegistryClient.Authorization
    ) async throws -> Data {
        var headers: [String: String] = [:]
        authorization.apply(to: &headers)
        guard let url = URL(string: "https://\(reference.registry)/v2/\(reference.repository)/blobs/\(digest)") else {
            throw RegistryError.badReference(digest)
        }
        let response = try await client.send(RegistryRequest(url: url, headers: headers))
        try Self.check(response, registry: reference.registry, repository: reference.repository, tag: digest)
        return response.body
    }

    /// Ответ реестра в человеческий отказ. `tag == nil` — просили репозиторий
    /// (список тегов), и 404 значит «нет репозитория», а не «нет тега».
    static func check(
        _ response: RegistryResponse,
        registry: String,
        repository: String,
        tag: String?
    ) throws {
        switch response.status {
        case 200:
            return
        case 401, 403:
            if RegistryClient.isRateLimit(response) {
                throw RegistryError.rateLimited(registry: registry)
            }
            throw RegistryError.unauthorized(displayName(of: repository))
        case 404:
            guard let tag else { throw RegistryError.repositoryNotFound(displayName(of: repository)) }
            let name = "\(displayName(of: repository)):\(tag)"
            throw RegistryError.notFound(name)
        case 429:
            throw RegistryError.rateLimited(registry: registry)
        default:
            throw RegistryError.unexpectedStatus(code: response.status, message: text(of: response.body))
        }
    }

    // MARK: - Разбор ответов

    /// `{"name":"library/nginx","tags":["1","1-alpine"]}`.
    ///
    /// `tags: null` у реестра означает «тегов нет» — это пустой список, а не
    /// поломка ответа.
    static func tags(from body: Data, repository: String) throws -> [String] {
        struct Tags: Decodable {
            var tags: [String]?
        }
        guard let decoded = try? JSONDecoder().decode(Tags.self, from: body) else {
            throw RegistryError.manifestUnreadable("список тегов не разобрался")
        }
        return decoded.tags ?? []
    }

    /// `{"repositories":["library/nginx", …]}`.
    static func catalog(from body: Data) throws -> [String] {
        struct Catalog: Decodable {
            var repositories: [String]?
        }
        guard let decoded = try? JSONDecoder().decode(Catalog.self, from: body) else {
            throw RegistryError.manifestUnreadable("список репозиториев не разобрался")
        }
        return decoded.repositories ?? []
    }

    /// `Link: </v2/nginx/tags/list?last=1-slim&n=100>; rel="next"` → путь
    /// следующей страницы. Реестр может отдать несколько ссылок — берём `next`.
    static func nextPage(from link: String?) -> String? {
        guard let link else { return nil }
        for part in link.split(separator: ",") {
            let text = part.trimmingCharacters(in: .whitespaces)
            guard text.contains("rel=\"next\"") || text.contains("rel=next") else { continue }
            guard let open = text.firstIndex(of: "<"), let close = text.firstIndex(of: ">") else { continue }
            let path = String(text[text.index(after: open)..<close])
            return path.isEmpty ? nil : path
        }
        return nil
    }

    /// Результаты поиска Hub: `repo_name` вида `redis` или `grafana/grafana`.
    static func searchHits(from body: Data, limit: Int) throws -> [RegistrySearchHit] {
        struct Results: Decodable {
            struct Hit: Decodable {
                var repo_name: String?
                var short_description: String?
                var star_count: Int?
                var pull_count: Int64?
                var is_official: Bool?
            }
            var results: [Hit]?
        }
        guard let decoded = try? JSONDecoder().decode(Results.self, from: body) else {
            throw RegistryError.manifestUnreadable("ответ поиска Hub не разобрался")
        }
        var hits: [RegistrySearchHit] = []
        for hit in decoded.results ?? [] {
            guard let name = hit.repo_name, !name.isEmpty else { continue }
            let namespace = namespace(of: name)
            hits.append(
                RegistrySearchHit(
                    namespace: namespace,
                    name: shortName(of: name),
                    summary: hit.short_description?.trimmingCharacters(in: .whitespacesAndNewlines),
                    starCount: hit.star_count,
                    pullCount: hit.pull_count,
                    official: hit.is_official ?? (namespace == "library")
                )
            )
            if hits.count >= limit { break }
        }
        return hits
    }

    /// `hub.docker.com/v2/repositories/library/nginx/`.
    static func repositoryInfo(from body: Data, source: String) -> RegistryRepositoryInfo? {
        struct Info: Decodable {
            var name: String?
            var namespace: String?
            var description: String?
            var star_count: Int?
            var pull_count: Int64?
            var last_updated: String?
        }
        guard let decoded = try? JSONDecoder().decode(Info.self, from: body),
              let name = decoded.name, !name.isEmpty else { return nil }
        let namespace = decoded.namespace ?? "library"
        let summary = decoded.description?.trimmingCharacters(in: .whitespacesAndNewlines)
        return RegistryRepositoryInfo(
            namespace: namespace,
            name: name,
            summary: (summary?.isEmpty ?? true) ? nil : summary,
            starCount: decoded.star_count,
            pullCount: decoded.pull_count,
            official: namespace == "library",
            lastUpdated: decoded.last_updated.flatMap { date(fromISO8601: $0) },
            source: source
        )
    }

    static func configFields(from data: Data) -> (created: Date?, os: String?, architecture: String?) {
        struct Config: Decodable {
            var created: String?
            var os: String?
            var architecture: String?
        }
        guard let config = try? JSONDecoder().decode(Config.self, from: data) else { return (nil, nil, nil) }
        return (config.created.flatMap { date(fromISO8601: $0) }, config.os, config.architecture)
    }

    /// Даты реестров: у OCI — наносекунды (`…21:23:15.825547579Z`), у Hub —
    /// пять знаков. Оба варианта приводим к дате, иначе поле «когда собран»
    /// молча пустое.
    static func date(fromISO8601 text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) { return date }
        if let date = RegistryClient.date(fromISO8601: trimmed) { return date }
        // Дробная часть длиннее трёх знаков: ISO8601DateFormatter такой не
        // разбирает — подрезаем до миллисекунд и пробуем снова.
        guard let dot = trimmed.firstIndex(of: ".") else { return nil }
        let tail = trimmed[trimmed.index(after: dot)...]
        let digits = tail.prefix { $0.isNumber }
        guard digits.count > 3 else { return nil }
        let cut = String(trimmed[trimmed.startIndex..<dot]) + "." + digits.prefix(3) + "Z"
        return fractional.date(from: cut)
    }

    // MARK: - Мелкое

    /// Вариант из манифест-листа под этот iPhone: `linux/arm64`, иначе первый
    /// linux — показать хотя бы размер, а не отказ на пустом месте.
    static func pickChild(from children: [OCIDescriptor]) -> (descriptor: OCIDescriptor, platform: String?, arm64: Bool) {
        if let arm = children.first(where: { $0.platform?.os == "linux" && $0.platform?.architecture == "arm64" }) {
            return (arm, arm.platform?.text ?? "linux/arm64", true)
        }
        // Attestation-манифесты (`unknown/unknown`) не образ: без платформы.
        let real = children.first(where: { $0.platform?.os == "linux" })
            ?? children.first(where: { $0.platform != nil })
            ?? children[0]
        return (real, real.platform?.text, false)
    }

    static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    static func text(of body: Data) -> String {
        String(data: body.prefix(1024), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
