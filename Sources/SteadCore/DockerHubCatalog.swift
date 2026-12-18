// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Категория каталога Docker Hub (статическая, доступна офлайн).
public struct CatalogCategory: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var query: String

    public init(id: String, title: String, query: String) {
        self.id = id
        self.title = title
        self.query = query
    }
}

/// Карточка образа из каталога Docker Hub.
public struct CatalogRepository: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var namespace: String
    public var shortDescription: String
    public var pullCount: Int64
    public var starCount: Int
    public var isOfficial: Bool
    public var isAutomated: Bool

    public var id: String { fullName }
    public var fullName: String {
        if isOfficial && !name.contains("/") { return name }
        return namespace.isEmpty ? name : "\(namespace)/\(name)"
    }
    /// Ссылка для скачивания (официальный образ — `nginx`, иначе `owner/name`).
    public var reference: String { fullName }

    public init(
        name: String,
        namespace: String = "",
        shortDescription: String = "",
        pullCount: Int64 = 0,
        starCount: Int = 0,
        isOfficial: Bool = false,
        isAutomated: Bool = false
    ) {
        self.name = name
        self.namespace = namespace
        self.shortDescription = shortDescription
        self.pullCount = pullCount
        self.starCount = starCount
        self.isOfficial = isOfficial
        self.isAutomated = isAutomated
    }
}

/// Кэш каталога на диске: ответы по категориям и время обновления.
public struct CatalogCache: Codable, Equatable, Sendable {
    public var updatedAt: Date
    public var repositories: [String: [CatalogRepository]]

    public init(updatedAt: Date = Date(), repositories: [String: [CatalogRepository]] = [:]) {
        self.updatedAt = updatedAt
        self.repositories = repositories
    }
}

/// Результат загрузки категории: репозитории есть всегда (кэш/сеть/пусто),
/// ошибка сети не бросается наружу, а помечается `offline`.
public struct CatalogLoadResult: Equatable, Sendable {
    public var categoryID: String
    public var repositories: [CatalogRepository]
    public var fromCache: Bool
    public var offline: Bool
    public var error: String?

    public init(
        categoryID: String,
        repositories: [CatalogRepository],
        fromCache: Bool,
        offline: Bool,
        error: String? = nil
    ) {
        self.categoryID = categoryID
        self.repositories = repositories
        self.fromCache = fromCache
        self.offline = offline
        self.error = error
    }
}

public enum DockerHubCatalog {
    /// Статические категории: работают без сети и задают запросы к Docker Hub.
    public static let categories: [CatalogCategory] = [
        CatalogCategory(id: "popular", title: "Popular", query: "popular"),
        CatalogCategory(id: "web", title: "Web servers", query: "web server"),
        CatalogCategory(id: "databases", title: "Databases", query: "database"),
        CatalogCategory(id: "devops", title: "DevOps & tools", query: "devops"),
        CatalogCategory(id: "monitoring", title: "Monitoring", query: "monitoring"),
        CatalogCategory(id: "ai", title: "AI & ML", query: "machine learning"),
        CatalogCategory(id: "media", title: "Media", query: "media server"),
        CatalogCategory(id: "security", title: "Security", query: "security"),
    ]

    public static func category(id: String) -> CatalogCategory? {
        categories.first { $0.id == id }
    }

    public static func cacheFileURL(root: URL) -> URL {
        root.appendingPathComponent("catalog-cache.json")
    }

    /// Разбор ответа `GET /v2/search/repositories/?query=…`.
    public static func parseSearchResponse(_ data: Data) throws -> [CatalogRepository] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CatalogError.decoding
        }
        let raw = (object["results"] as? [[String: Any]]) ?? []
        var seen = Set<String>()
        var result: [CatalogRepository] = []
        for item in raw {
            let rawName = (item["repo_name"] as? String)
                ?? (item["name"] as? String)
                ?? ""
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var name = trimmed
            var namespace = ""
            if let slash = trimmed.firstIndex(of: "/") {
                namespace = String(trimmed[..<slash])
                name = String(trimmed[trimmed.index(after: slash)...])
            }
            let official = (item["is_official"] as? Bool) ?? false
            let automated = (item["is_automated"] as? Bool) ?? false
            let description = (item["short_description"] as? String)
                ?? (item["description"] as? String)
                ?? ""
            let pulls = (item["pull_count"] as? NSNumber)?.int64Value ?? 0
            let stars = (item["star_count"] as? NSNumber)?.intValue ?? 0
            let repo = CatalogRepository(
                name: name,
                namespace: namespace,
                shortDescription: description,
                pullCount: pulls,
                starCount: stars,
                isOfficial: official,
                isAutomated: automated
            )
            if seen.contains(repo.reference) { continue }
            seen.insert(repo.reference)
            result.append(repo)
        }
        // Официальные и популярные — первыми.
        result.sort { left, right in
            if left.isOfficial != right.isOfficial { return left.isOfficial }
            if left.pullCount != right.pullCount { return left.pullCount > right.pullCount }
            return left.reference < right.reference
        }
        return result
    }
}

public enum CatalogError: Error, Equatable, CustomStringConvertible, Sendable {
    case decoding
    case network(String)

    public var description: String {
        switch self {
        case .decoding: return "ответ каталога Docker Hub не разбирается"
        case .network(let message): return "сеть каталога: \(message)"
        }
    }
}

/// Сетевой клиент каталога (отдельный протокол, чтобы тесты не ходили в сеть).
public protocol CatalogHTTPClient: Sendable {
    func get(_ url: String) async throws -> Data
}

public struct URLSessionCatalogClient: CatalogHTTPClient {
    public init() {}

    public func get(_ url: String) async throws -> Data {
        #if os(iOS) || os(macOS)
        guard let parsed = URL(string: url) else {
            throw CatalogError.network("неверный адрес каталога")
        }
        var request = URLRequest(url: parsed)
        request.timeoutInterval = 15
        request.setValue("Stead/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw CatalogError.network("HTTP \(http.statusCode)")
        }
        return data
        #else
        throw CatalogError.network("URLSession каталога доступен только в приложении")
        #endif
    }
}

/// Кэширующий загрузчик категорий Docker Hub: TTL 24 ч, офлайн-фолбэк на
/// последний кэш, ошибка сети возвращается в результате, а не бросается.
public actor DockerHubCatalogClient {
    public let cacheURL: URL
    public let ttl: TimeInterval
    private let http: any CatalogHTTPClient

    public init(
        cacheURL: URL,
        http: any CatalogHTTPClient = URLSessionCatalogClient(),
        ttl: TimeInterval = 24 * 60 * 60
    ) {
        self.cacheURL = cacheURL
        self.http = http
        self.ttl = ttl
    }

    public func readCache() -> CatalogCache? {
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(CatalogCache.self, from: data)
    }

    public func writeCache(_ cache: CatalogCache) {
        do {
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(cache).write(to: cacheURL, options: .atomic)
        } catch {
            // Кэш — вспомогательный: ошибка записи не должна ломать каталог.
        }
    }

    /// Загрузить категорию. Свежий кэш (моложе TTL) возвращается без сети,
    /// если не просили `refresh`. При ошибке сети отдаётся последний кэш
    /// (даже устаревший) с `offline = true`; категории остаются доступны.
    public func load(category: CatalogCategory, refresh: Bool = false) async -> CatalogLoadResult {
        var cache = readCache() ?? CatalogCache()
        let cached = cache.repositories[category.id]
        let fresh = Date().timeIntervalSince(cache.updatedAt) < ttl
        if !refresh, fresh, let cached, !cached.isEmpty {
            return CatalogLoadResult(
                categoryID: category.id,
                repositories: cached,
                fromCache: true,
                offline: false,
                error: nil
            )
        }
        let query = category.query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? category.query
        let urlString = "https://hub.docker.com/v2/search/repositories/?query=\(query)&page_size=25&page=1"
        guard URL(string: urlString) != nil else {
            return CatalogLoadResult(
                categoryID: category.id,
                repositories: cached ?? [],
                fromCache: cached != nil,
                offline: true,
                error: "не удалось собрать адрес каталога"
            )
        }
        do {
            let data = try await http.get(urlString)
            let repositories = try DockerHubCatalog.parseSearchResponse(data)
            cache.repositories[category.id] = repositories
            cache.updatedAt = Date()
            writeCache(cache)
            return CatalogLoadResult(
                categoryID: category.id,
                repositories: repositories,
                fromCache: false,
                offline: false,
                error: nil
            )
        } catch {
            let message = (error as? CatalogError)?.description ?? String(describing: error)
            return CatalogLoadResult(
                categoryID: category.id,
                repositories: cached ?? [],
                fromCache: cached != nil,
                offline: true,
                error: message
            )
        }
    }

    /// Последние сохранённые данные категории (без сети).
    public func cached(categoryID: String) -> [CatalogRepository] {
        readCache()?.repositories[categoryID] ?? []
    }
}
