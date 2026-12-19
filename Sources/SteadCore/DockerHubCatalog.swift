// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Категория каталога Docker Hub: `id` — `slug` с `/v2/categories/`,
/// `title` — человекочитаемое имя, `query` — запасной поисковый запрос.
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

/// Полное описание образа с Docker Hub (английский текст, без перевода).
public struct CatalogImageInfo: Codable, Equatable, Sendable {
    public var reference: String
    public var fullDescription: String
    public var description: String
    public var pullCount: Int64
    public var starCount: Int
    public var lastUpdated: Date?
    public var isOfficial: Bool
    public var isAutomated: Bool

    public init(
        reference: String,
        fullDescription: String = "",
        description: String = "",
        pullCount: Int64 = 0,
        starCount: Int = 0,
        lastUpdated: Date? = nil,
        isOfficial: Bool = false,
        isAutomated: Bool = false
    ) {
        self.reference = reference
        self.fullDescription = fullDescription
        self.description = description
        self.pullCount = pullCount
        self.starCount = starCount
        self.lastUpdated = lastUpdated
        self.isOfficial = isOfficial
        self.isAutomated = isAutomated
    }
}

/// Кэш каталога на диске: категории, ответы по категориям, поиск и описания.
public struct CatalogCache: Codable, Equatable, Sendable {
    public var updatedAt: Date
    public var repositories: [String: [CatalogRepository]]
    public var categories: [CatalogCategory]
    public var categoriesUpdatedAt: Date?
    public var searches: [String: [CatalogRepository]]
    public var searchUpdatedAt: [String: Date]
    public var imageInfo: [String: CatalogImageInfo]
    public var imageInfoUpdatedAt: [String: Date]

    public init(
        updatedAt: Date = Date(),
        repositories: [String: [CatalogRepository]] = [:],
        categories: [CatalogCategory] = [],
        categoriesUpdatedAt: Date? = nil,
        searches: [String: [CatalogRepository]] = [:],
        searchUpdatedAt: [String: Date] = [:],
        imageInfo: [String: CatalogImageInfo] = [:],
        imageInfoUpdatedAt: [String: Date] = [:]
    ) {
        self.updatedAt = updatedAt
        self.repositories = repositories
        self.categories = categories
        self.categoriesUpdatedAt = categoriesUpdatedAt
        self.searches = searches
        self.searchUpdatedAt = searchUpdatedAt
        self.imageInfo = imageInfo
        self.imageInfoUpdatedAt = imageInfoUpdatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case updatedAt, repositories, categories, categoriesUpdatedAt
        case searches, searchUpdatedAt, imageInfo, imageInfoUpdatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date.distantPast
        repositories = try c.decodeIfPresent([String: [CatalogRepository]].self, forKey: .repositories) ?? [:]
        categories = try c.decodeIfPresent([CatalogCategory].self, forKey: .categories) ?? []
        categoriesUpdatedAt = try c.decodeIfPresent(Date.self, forKey: .categoriesUpdatedAt)
        searches = try c.decodeIfPresent([String: [CatalogRepository]].self, forKey: .searches) ?? [:]
        searchUpdatedAt = try c.decodeIfPresent([String: Date].self, forKey: .searchUpdatedAt) ?? [:]
        imageInfo = try c.decodeIfPresent([String: CatalogImageInfo].self, forKey: .imageInfo) ?? [:]
        imageInfoUpdatedAt = try c.decodeIfPresent([String: Date].self, forKey: .imageInfoUpdatedAt) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(repositories, forKey: .repositories)
        try c.encode(categories, forKey: .categories)
        try c.encodeIfPresent(categoriesUpdatedAt, forKey: .categoriesUpdatedAt)
        try c.encode(searches, forKey: .searches)
        try c.encode(searchUpdatedAt, forKey: .searchUpdatedAt)
        try c.encode(imageInfo, forKey: .imageInfo)
        try c.encode(imageInfoUpdatedAt, forKey: .imageInfoUpdatedAt)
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
    public var page: Int
    public var hasMore: Bool
    public var total: Int

    public init(
        categoryID: String,
        repositories: [CatalogRepository],
        fromCache: Bool,
        offline: Bool,
        error: String? = nil,
        page: Int = 1,
        hasMore: Bool = false,
        total: Int = 0
    ) {
        self.categoryID = categoryID
        self.repositories = repositories
        self.fromCache = fromCache
        self.offline = offline
        self.error = error
        self.page = page
        self.hasMore = hasMore
        self.total = total
    }
}

/// Страница `.data` категории Docker Hub с метаданными пагинации.
public struct CatalogCategoryPage: Equatable, Sendable {
    public var repositories: [CatalogRepository]
    public var page: Int
    public var pageSize: Int
    public var total: Int
    public var hasMore: Bool
    public var rawCount: Int

    public init(
        repositories: [CatalogRepository],
        page: Int,
        pageSize: Int,
        total: Int,
        hasMore: Bool,
        rawCount: Int
    ) {
        self.repositories = repositories
        self.page = page
        self.pageSize = pageSize
        self.total = total
        self.hasMore = hasMore
        self.rawCount = rawCount
    }
}

/// Страница поиска Docker Hub с `count`/`next` и признаком «есть ещё».
public struct CatalogSearchPage: Equatable, Sendable {
    public var repositories: [CatalogRepository]
    public var page: Int
    public var pageSize: Int
    public var total: Int
    public var hasMore: Bool
    public var next: String?

    public init(
        repositories: [CatalogRepository],
        page: Int,
        pageSize: Int,
        total: Int,
        hasMore: Bool,
        next: String?
    ) {
        self.repositories = repositories
        self.page = page
        self.pageSize = pageSize
        self.total = total
        self.hasMore = hasMore
        self.next = next
    }
}

/// Склейка страниц каталога: уже показанные карточки остаются на месте,
/// новые дописываются в конец без дублей по `reference`.
public enum CatalogPaging {
    public static func merge(
        existing: [CatalogRepository],
        incoming: [CatalogRepository]
    ) -> [CatalogRepository] {
        var seen = Set(existing.map(\.reference))
        var result = existing
        for repository in incoming where seen.insert(repository.reference).inserted {
            result.append(repository)
        }
        return result
    }
}

public struct CatalogCategoriesResult: Equatable, Sendable {
    public var categories: [CatalogCategory]
    public var fromCache: Bool
    public var offline: Bool
    public var error: String?

    public init(categories: [CatalogCategory], fromCache: Bool, offline: Bool, error: String? = nil) {
        self.categories = categories
        self.fromCache = fromCache
        self.offline = offline
        self.error = error
    }
}

public struct CatalogSearchResult: Equatable, Sendable {
    public var query: String
    public var repositories: [CatalogRepository]
    public var fromCache: Bool
    public var offline: Bool
    public var error: String?
    public var page: Int
    public var hasMore: Bool
    public var total: Int

    public init(
        query: String,
        repositories: [CatalogRepository],
        fromCache: Bool = false,
        offline: Bool = false,
        error: String? = nil,
        page: Int = 1,
        hasMore: Bool = false,
        total: Int = 0
    ) {
        self.query = query
        self.repositories = repositories
        self.fromCache = fromCache
        self.offline = offline
        self.error = error
        self.page = page
        self.hasMore = hasMore
        self.total = total
    }
}

public struct CatalogImageInfoResult: Equatable, Sendable {
    public var info: CatalogImageInfo?
    public var fromCache: Bool
    public var offline: Bool
    public var error: String?

    public init(info: CatalogImageInfo?, fromCache: Bool, offline: Bool, error: String? = nil) {
        self.info = info
        self.fromCache = fromCache
        self.offline = offline
        self.error = error
    }
}

public enum DockerHubCatalog {
    public static let categoriesURL = "https://hub.docker.com/v2/categories/"

    public static func searchURL(query: String, pageSize: Int = 50, page: Int = 1) -> String {
        let encoded = queryValue(query)
        return "https://hub.docker.com/v2/search/repositories/?query=\(encoded)&page_size=\(pageSize)&page=\(page)"
    }

    /// Список образов категории. Публичные `/v2/categories/<slug>/` (405) и
    /// `/v2/search/repositories/?category=<slug>` (пусто) не работают; страница
    /// категории Docker Hub отдаёт данные через `.data`-маршрут (React Router
    /// turbo-stream) — его и разбираем.
    public static func categoryDataURL(slug: String, page: Int = 1) -> String {
        let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
        let base = "https://hub.docker.com/categories/\(encoded).data"
        let cleanPage = max(1, page)
        return cleanPage > 1 ? "\(base)?page=\(cleanPage)" : base
    }

    public static func repositoryURL(owner: String, name: String) -> String {
        let o = owner.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? owner
        let n = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        return "https://hub.docker.com/v2/repositories/\(o)/\(n)/"
    }

    public static func cacheFileURL(root: URL) -> URL {
        root.appendingPathComponent("catalog-cache-v2.json")
    }

    // MARK: Фильтр не-образов Docker Hub

    /// Категории-не-образы (Docker Sandboxes, Compose и т.п.) не должны
    /// попадать в Библиотеку.
    private static let excludedCategoryWords: Set<String> = [
        "sbx", "compose", "sandbox", "sandboxes",
    ]

    /// Пространства имён и имена, которые Docker Hub отдаёт в поиске/категориях,
    /// но которые не являются обычными Docker-образами.
    private static let excludedNamespaces: Set<String> = [
        "sbx", "sandbox", "sandboxes",
    ]
    private static let excludedNonImageNames: Set<String> = [
        "sbx", "compose", "docker-compose", "sandbox", "sandboxes",
    ]

    private static func words(in text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    /// `true`, если категория относится к не-образам (sbx/compose/sandbox).
    public static func isExcludedCategory(slug: String, title: String) -> Bool {
        for text in [slug, title] {
            let tokens = words(in: text)
            if tokens.contains(where: { excludedCategoryWords.contains($0) }) {
                return true
            }
        }
        return false
    }

    /// `true`, если репозиторий — не обычный Docker-образ: namespace `sbx`
    /// (Docker Sandboxes), compose/sandbox-типы и т.п.
    public static func isExcludedRepository(namespace: String, name: String) -> Bool {
        let ns = namespace.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let repo = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if excludedNamespaces.contains(ns) { return true }
        if excludedNonImageNames.contains(repo) { return true }
        return false
    }

    static func filteredCategories(_ categories: [CatalogCategory]) -> [CatalogCategory] {
        categories.filter { !isExcludedCategory(slug: $0.id, title: $0.title) }
    }

    static func filteredRepositories(_ repositories: [CatalogRepository]) -> [CatalogRepository] {
        repositories.filter { !isExcludedRepository(namespace: $0.namespace, name: $0.name) }
    }

    // MARK: Разбор ответов

    /// Разбор `GET /v2/categories/` (HTTP 200, JSON-массив `{name, slug}`;
    /// на всякий случай понимаем и обёртку `{"results": [...]}`).
    public static func parseCategoriesResponse(_ data: Data) throws -> [CatalogCategory] {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            throw CatalogError.decoding
        }
        let raw: [[String: Any]]
        if let array = object as? [[String: Any]] {
            raw = array
        } else if let dict = object as? [String: Any], let results = dict["results"] as? [[String: Any]] {
            raw = results
        } else {
            throw CatalogError.decoding
        }
        var seen = Set<String>()
        var result: [CatalogCategory] = []
        for item in raw {
            let slug = ((item["slug"] as? String) ?? (item["id"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !slug.isEmpty else { continue }
            let title = ((item["name"] as? String) ?? slug)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Self.isExcludedCategory(slug: slug, title: title) else { continue }
            let category = CatalogCategory(
                id: slug,
                title: title.isEmpty ? slug : title,
                query: title.isEmpty ? slug : title
            )
            if seen.contains(slug) { continue }
            seen.insert(slug)
            result.append(category)
        }
        guard !result.isEmpty else { throw CatalogError.decoding }
        // Порядок — как в ответе Docker Hub (как на hub.docker.com/categories),
        // без пересортировки по алфавиту.
        return result
    }

    /// Разбор `.data` страницы категории Docker Hub (turbo-stream: массив,
    /// ссылки — индексы элементов, ключи объектов `_N` — ссылки на имена).
    /// Старая точка входа без метаданных пагинации.
    public static func parseCategoryRepositoriesResponse(
        slug: String,
        data: Data
    ) throws -> [CatalogRepository] {
        try parseCategoryRepositoriesPage(slug: slug, data: data).repositories
    }

    /// Разбор страницы категории с `paging`: `page`, `pageSize`, `total`.
    public static func parseCategoryRepositoriesPage(
        slug: String,
        data: Data,
        page requestedPage: Int = 1
    ) throws -> CatalogCategoryPage {
        let reader = try TurboStreamReader(data: data)
        let root = try reader.rootObject()
        var rawResults: [[String: Any]]?
        var paging: [String: Any]?
        var searchPayload: [String: Any]?
        for value in root.values {
            guard let object = value as? [String: Any] else { continue }
            let payload = (object["data"] as? [String: Any]) ?? object
            if let search = payload["searchResults"] as? [String: Any],
               let results = search["results"] as? [[String: Any]] {
                rawResults = results
                searchPayload = search
                paging = (payload["paging"] as? [String: Any])
                    ?? (search["paging"] as? [String: Any])
                break
            }
        }
        guard let rawResults else { throw CatalogError.decoding }
        var seen = Set<String>()
        var result: [CatalogRepository] = []
        for item in rawResults {
            let rawID = (item["id"] as? String) ?? ""
            let publisher = ((item["publisher"] as? [String: Any])?["name"] as? String) ?? ""
            var name = (item["name"] as? String) ?? (item["slug"] as? String) ?? ""
            var namespace = publisher
            var idOwner = ""
            if let slash = rawID.firstIndex(of: "/") {
                idOwner = String(rawID[..<slash])
                let idName = String(rawID[rawID.index(after: slash)...])
                if namespace.isEmpty { namespace = idOwner }
                if name.isEmpty { name = idName }
            }
            if let slash = name.firstIndex(of: "/") {
                if namespace.isEmpty { namespace = String(name[..<slash]) }
                name = String(name[name.index(after: slash)...])
            }
            name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            namespace = namespace.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            guard !Self.isExcludedRepository(namespace: namespace, name: name),
                  !Self.isExcludedRepository(namespace: idOwner, name: name) else {
                continue
            }
            let badge = (item["badge"] as? String) ?? ""
            let official = badge.lowercased() == "official"
                || namespace.lowercased() == "library"
                || rawID.lowercased().hasPrefix("library/")
            let repository = CatalogRepository(
                name: name,
                namespace: official ? "library" : namespace,
                shortDescription: (item["short_description"] as? String) ?? "",
                pullCount: parsePullCount(item["pull_count"]),
                starCount: (item["star_count"] as? NSNumber)?.intValue ?? 0,
                isOfficial: official,
                isAutomated: false
            )
            if seen.contains(repository.reference) { continue }
            seen.insert(repository.reference)
            result.append(repository)
        }
        _ = slug
        let resolvedPage = max(1, (paging?["page"] as? NSNumber)?.intValue ?? requestedPage)
        let resolvedPageSize = (paging?["pageSize"] as? NSNumber)?.intValue
            ?? (paging?["page_size"] as? NSNumber)?.intValue
            ?? 0
        let total = (paging?["total"] as? NSNumber)?.intValue
            ?? (searchPayload?["total"] as? NSNumber)?.intValue
            ?? 0
        let hasMore = !rawResults.isEmpty
            && resolvedPageSize > 0
            && resolvedPage * resolvedPageSize < total
        return CatalogCategoryPage(
            repositories: result,
            page: resolvedPage,
            pageSize: resolvedPageSize,
            total: total,
            hasMore: hasMore,
            rawCount: rawResults.count
        )
    }

    /// Разбор `GET /v2/search/repositories/?query=…` (без метаданных).
    public static func parseSearchResponse(_ data: Data) throws -> [CatalogRepository] {
        try parseSearchPage(data).repositories
    }

    /// Разбор страницы поиска: `count`/`next`/`total` и `hasMore`.
    public static func parseSearchPage(
        _ data: Data,
        page requestedPage: Int = 1,
        pageSize requestedPageSize: Int = 50
    ) throws -> CatalogSearchPage {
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
            guard !Self.isExcludedRepository(namespace: namespace, name: name) else { continue }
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
        let count = (object["count"] as? NSNumber)?.intValue ?? raw.count
        let nextRaw = (object["next"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = (nextRaw?.isEmpty ?? true) ? nil : nextRaw
        let resolvedPage = max(1, (object["page"] as? NSNumber)?.intValue ?? requestedPage)
        let resolvedPageSize = max(0, (object["page_size"] as? NSNumber)?.intValue
            ?? requestedPageSize)
        let hasMore = !raw.isEmpty
            && (next != nil || resolvedPage * resolvedPageSize < count)
        return CatalogSearchPage(
            repositories: result,
            page: resolvedPage,
            pageSize: resolvedPageSize,
            total: count,
            hasMore: hasMore,
            next: next
        )
    }

    /// Разбор `GET /v2/repositories/<owner>/<name>/`.
    public static func parseImageInfoResponse(
        reference: String,
        data: Data
    ) throws -> CatalogImageInfo {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["name"] is String else {
            throw CatalogError.decoding
        }
        let full = (object["full_description"] as? String) ?? ""
        let description = (object["description"] as? String) ?? ""
        let pulls = (object["pull_count"] as? NSNumber)?.int64Value ?? 0
        let stars = (object["star_count"] as? NSNumber)?.intValue ?? 0
        let namespace = (object["namespace"] as? String) ?? ""
        let official = (object["is_official"] as? Bool) ?? (namespace.lowercased() == "library")
        let automated = (object["is_automated"] as? Bool) ?? false
        let updated = parseISODate(object["last_updated"] as? String)
        return CatalogImageInfo(
            reference: reference,
            fullDescription: full,
            description: description,
            pullCount: pulls,
            starCount: stars,
            lastUpdated: updated,
            isOfficial: official,
            isAutomated: automated
        )
    }

    /// Официальный образ (`nginx`) живёт под `library/nginx`; `docker.io/`
    /// и тег/дайджест отбрасываются. Не Docker Hub — `nil`.
    public static func repositoryPath(for reference: String) -> (owner: String, name: String)? {
        var clean = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        if let at = clean.firstIndex(of: "@") {
            clean = String(clean[..<at])
        }
        if let slash = clean.lastIndex(of: "/") {
            let after = clean[clean.index(after: slash)...]
            if let colon = after.firstIndex(of: ":") {
                clean = String(clean[..<colon])
            }
        } else if let colon = clean.firstIndex(of: ":") {
            clean = String(clean[..<colon])
        }
        let lowered = clean.lowercased()
        for prefix in ["docker.io/", "index.docker.io/", "registry-1.docker.io/"] {
            if lowered.hasPrefix(prefix) {
                clean = String(clean.dropFirst(prefix.count))
                break
            }
        }
        let parts = clean.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.isEmpty { return nil }
        if parts.count == 1 {
            return ("library", parts[0])
        }
        if parts.count == 2 {
            let owner = parts[0]
            if owner.contains(".") || owner.contains(":") || owner == "localhost" {
                return nil
            }
            return (owner, parts[1])
        }
        return nil
    }

    // MARK: Вспомогательное

    static func queryValue(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=?#/")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static func parsePullCount(_ value: Any?) -> Int64 {
        if let number = value as? NSNumber { return number.int64Value }
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return 0 }
        let text = raw.replacingOccurrences(of: "+", with: "").uppercased()
        let suffix = text.last.map(String.init) ?? ""
        let multiplier: Double
        let digits: String
        switch suffix {
        case "K": multiplier = 1_000; digits = String(text.dropLast())
        case "M": multiplier = 1_000_000; digits = String(text.dropLast())
        case "B": multiplier = 1_000_000_000; digits = String(text.dropLast())
        default: multiplier = 1; digits = text
        }
        guard let number = Double(digits) else { return 0 }
        return Int64(number * multiplier)
    }

    static func parseISODate(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let fraction = ISO8601DateFormatter()
        fraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fraction.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }
}

/// Декодер turbo-stream (`.data` — React Router): массив значений, ссылки на
/// элементы выражены числами, ключи объектов `_N` ссылаются на имя по индексу.
private struct TurboStreamReader {
    let items: [Any]

    init(data: Data) throws {
        guard let array = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [Any],
              !array.isEmpty else {
            throw CatalogError.decoding
        }
        items = array
    }

    func rootObject() throws -> [String: Any] {
        guard let object = resolveValue(items[0]) as? [String: Any] else {
            throw CatalogError.decoding
        }
        return object
    }

    private func resolveValue(_ raw: Any) -> Any? {
        if let dict = raw as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, value) in dict {
                let name: String
                if key.hasPrefix("_"), let idx = Int(key.dropFirst()),
                   idx >= 0, idx < items.count, let string = items[idx] as? String {
                    name = string
                } else {
                    name = key
                }
                if let resolved = resolveChild(value) {
                    out[name] = resolved
                }
            }
            return out
        }
        if let array = raw as? [Any] {
            return array.compactMap { resolveChild($0) }
        }
        return raw
    }

    private func resolveChild(_ raw: Any) -> Any? {
        if raw is String || raw is [String: Any] || raw is [Any] {
            return resolveValue(raw)
        }
        guard let number = raw as? NSNumber else { return raw }
        let type = String(cString: number.objCType)
        if type == "c" || type == "B" { return number.boolValue }
        let index = number.intValue
        guard index >= 0, index < items.count else { return nil }
        return resolveValue(items[index])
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
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw CatalogError.network("HTTP \(http.statusCode)")
            }
            return data
        } catch let error as CatalogError {
            throw error
        } catch {
            throw CatalogError.network(error.localizedDescription)
        }
        #else
        throw CatalogError.network("URLSession каталога доступен только в приложении")
        #endif
    }
}

/// Кэширующий загрузчик каталога Docker Hub: TTL 24 ч, офлайн-фолбэк на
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

    /// Динамические категории с `GET /v2/categories/`.
    public func loadCategories(refresh: Bool = false) async -> CatalogCategoriesResult {
        let cache = readCache() ?? CatalogCache()
        if !refresh, !cache.categories.isEmpty,
           let at = cache.categoriesUpdatedAt, Date().timeIntervalSince(at) < ttl {
            return CatalogCategoriesResult(
                categories: DockerHubCatalog.filteredCategories(cache.categories),
                fromCache: true,
                offline: false,
                error: nil
            )
        }
        do {
            let data = try await http.get(DockerHubCatalog.categoriesURL)
            let categories = try DockerHubCatalog.parseCategoriesResponse(data)
            var updated = readCache() ?? CatalogCache()
            updated.categories = categories
            updated.categoriesUpdatedAt = Date()
            writeCache(updated)
            return CatalogCategoriesResult(
                categories: categories,
                fromCache: false,
                offline: false,
                error: nil
            )
        } catch {
            let message = (error as? CatalogError)?.description ?? String(describing: error)
            return CatalogCategoriesResult(
                categories: DockerHubCatalog.filteredCategories(cache.categories),
                fromCache: !cache.categories.isEmpty,
                offline: true,
                error: message
            )
        }
    }

    /// Загрузить категорию (страницу `page`, по умолчанию 1). Кэш хранит
    /// только первую страницу: свежий кэш отдаёт `hasMore = true`, чтобы
    /// догрузка следующей страницы пошла из сети. При ошибке сети для
    /// страницы 1 отдаётся последний кэш (даже устаревший) с `offline = true`.
    public func load(
        category: CatalogCategory,
        page: Int = 1,
        refresh: Bool = false
    ) async -> CatalogLoadResult {
        let requestedPage = max(1, page)
        let cache = readCache() ?? CatalogCache()
        let cached = cache.repositories[category.id]
        let fresh = Date().timeIntervalSince(cache.updatedAt) < ttl
        if requestedPage == 1, !refresh, fresh, let cached, !cached.isEmpty {
            return CatalogLoadResult(
                categoryID: category.id,
                repositories: DockerHubCatalog.filteredRepositories(cached),
                fromCache: true,
                offline: false,
                error: nil,
                page: 1,
                hasMore: true,
                total: 0
            )
        }
        let urlString = DockerHubCatalog.categoryDataURL(slug: category.id, page: requestedPage)
        guard URL(string: urlString) != nil else {
            return CatalogLoadResult(
                categoryID: category.id,
                repositories: requestedPage == 1 ? (cached ?? []) : [],
                fromCache: requestedPage == 1 && cached != nil,
                offline: true,
                error: "не удалось собрать адрес категории",
                page: requestedPage,
                hasMore: false,
                total: 0
            )
        }
        do {
            let data = try await http.get(urlString)
            let parsed = try DockerHubCatalog.parseCategoryRepositoriesPage(
                slug: category.id,
                data: data,
                page: requestedPage
            )
            if requestedPage == 1 {
                var updated = readCache() ?? CatalogCache()
                updated.repositories[category.id] = parsed.repositories
                updated.updatedAt = Date()
                writeCache(updated)
            }
            return CatalogLoadResult(
                categoryID: category.id,
                repositories: parsed.repositories,
                fromCache: false,
                offline: false,
                error: nil,
                page: parsed.page,
                hasMore: parsed.hasMore,
                total: parsed.total
            )
        } catch {
            let message = (error as? CatalogError)?.description ?? String(describing: error)
            let fallback = requestedPage == 1
                ? DockerHubCatalog.filteredRepositories(cached ?? [])
                : []
            return CatalogLoadResult(
                categoryID: category.id,
                repositories: fallback,
                fromCache: requestedPage == 1 && cached != nil,
                offline: true,
                error: message,
                page: requestedPage,
                hasMore: false,
                total: 0
            )
        }
    }

    /// Поиск по всем образам Docker Hub: `?query=…&page_size=50&page=N`.
    /// Кэш хранит первую страницу; свежий кэш отдаёт `hasMore = true`.
    public func search(
        query: String,
        page: Int = 1,
        refresh: Bool = false
    ) async -> CatalogSearchResult {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            return CatalogSearchResult(query: clean, repositories: [], page: 1, hasMore: false, total: 0)
        }
        let requestedPage = max(1, page)
        let key = clean.lowercased()
        let cache = readCache() ?? CatalogCache()
        let cached = cache.searches[key]
        let fresh = (cache.searchUpdatedAt[key].map { Date().timeIntervalSince($0) < ttl } ?? false)
        if requestedPage == 1, !refresh, fresh, let cached {
            return CatalogSearchResult(
                query: clean,
                repositories: DockerHubCatalog.filteredRepositories(cached),
                fromCache: true,
                offline: false,
                error: nil,
                page: 1,
                hasMore: true,
                total: 0
            )
        }
        let urlString = DockerHubCatalog.searchURL(query: clean, page: requestedPage)
        do {
            let data = try await http.get(urlString)
            let parsed = try DockerHubCatalog.parseSearchPage(data, page: requestedPage)
            if requestedPage == 1 {
                var updated = readCache() ?? CatalogCache()
                updated.searches[key] = parsed.repositories
                updated.searchUpdatedAt[key] = Date()
                writeCache(updated)
            }
            return CatalogSearchResult(
                query: clean,
                repositories: parsed.repositories,
                fromCache: false,
                offline: false,
                error: nil,
                page: parsed.page,
                hasMore: parsed.hasMore,
                total: parsed.total
            )
        } catch {
            let message = (error as? CatalogError)?.description ?? String(describing: error)
            let fallback = requestedPage == 1
                ? DockerHubCatalog.filteredRepositories(cached ?? [])
                : []
            return CatalogSearchResult(
                query: clean,
                repositories: fallback,
                fromCache: requestedPage == 1 && cached != nil,
                offline: true,
                error: message,
                page: requestedPage,
                hasMore: false,
                total: 0
            )
        }
    }

    /// Полное описание образа: `GET /v2/repositories/<owner>/<name>/`.
    public func imageInfo(reference rawReference: String, refresh: Bool = false) async -> CatalogImageInfoResult {
        let reference = rawReference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let path = DockerHubCatalog.repositoryPath(for: reference) else {
            return CatalogImageInfoResult(
                info: nil,
                fromCache: false,
                offline: false,
                error: "Описание доступно только для образов Docker Hub"
            )
        }
        let key = reference.lowercased()
        let cache = readCache() ?? CatalogCache()
        let cached = cache.imageInfo[key]
        let fresh = (cache.imageInfoUpdatedAt[key].map { Date().timeIntervalSince($0) < ttl } ?? false)
        if !refresh, fresh, let cached {
            return CatalogImageInfoResult(info: cached, fromCache: true, offline: false, error: nil)
        }
        let urlString = DockerHubCatalog.repositoryURL(owner: path.owner, name: path.name)
        do {
            let data = try await http.get(urlString)
            let info = try DockerHubCatalog.parseImageInfoResponse(reference: reference, data: data)
            var updated = readCache() ?? CatalogCache()
            updated.imageInfo[key] = info
            updated.imageInfoUpdatedAt[key] = Date()
            writeCache(updated)
            return CatalogImageInfoResult(info: info, fromCache: false, offline: false, error: nil)
        } catch {
            let message = (error as? CatalogError)?.description ?? String(describing: error)
            return CatalogImageInfoResult(
                info: cached,
                fromCache: cached != nil,
                offline: true,
                error: message
            )
        }
    }

    /// Последние сохранённые данные категории (без сети).
    public func cached(categoryID: String) -> [CatalogRepository] {
        DockerHubCatalog.filteredRepositories(readCache()?.repositories[categoryID] ?? [])
    }
}
