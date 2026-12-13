// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Человеческие тексты отказов реестра.
///
/// Владелец жаловался, что при выключенном движке видит «нет доступа к движку»,
/// хотя скачивание от движка не зависит. Каждый отказ здесь называет свою
/// причину и что делать, а не отправляет искать движок.
public enum RegistryError: Error, Equatable, CustomStringConvertible {
    case network(String)
    case unauthorized(reference: String, status: Int)
    case rateLimited(reference: String)
    case notFound(reference: String)
    case unsupportedPlatform(reference: String, wanted: String)
    case digestMismatch(digest: String)
    case sizeMismatch(digest: String, expected: Int64, actual: Int64)
    case outOfSpace
    case badResponse(String)
    case storage(String)
    case cancelled

    public var description: String {
        switch self {
        case .network(let detail):
            return "нет сети: \(detail)"
        case .unauthorized(let reference, let status):
            return "реестр не пустил к \(reference) (\(status)): образ приватный или нужен вход в реестр"
        case .rateLimited(let reference):
            return "реестр ограничил скачивания \(reference), повторите позже или укажите свой реестр"
        case .notFound(let reference):
            return "образ \(reference) не найден в реестре"
        case .unsupportedPlatform(let reference, let wanted):
            return "образ \(reference) не собран для \(wanted) — на телефоне он не запустится"
        case .digestMismatch(let digest):
            return "скачанный блоб не совпал с \(digest): передача испорчена, повторите скачивание"
        case .sizeMismatch(let digest, let expected, let actual):
            return "блоб \(digest) скачался не целиком: \(actual) из \(expected) байт"
        case .outOfSpace:
            return "на устройстве не хватает места для образа"
        case .badResponse(let detail):
            return "реестр ответил непонятно: \(detail)"
        case .storage(let detail):
            return "не удалось сохранить образ на iPhone: \(detail)"
        case .cancelled:
            return "скачивание отменено"
        }
    }
}

/// Ссылка на образ: реестр, репозиторий, тег.
public struct RegistryReference: Equatable, Sendable {
    public var registry: String
    public var repository: String
    public var tag: String

    public init(registry: String, repository: String, tag: String) {
        self.registry = registry
        self.repository = repository
        self.tag = tag
    }

    /// Разбирает `alpine:3.20`, `mirror.gcr.io/nginx:alpine`,
    /// `registry.example:5000/team/app:1.0`.
    ///
    /// Голое имя (`alpine`) для Docker Hub означает `library/alpine` — так его
    /// понимает и `docker pull`.
    public static func parse(_ raw: String, defaultRegistry: String = "registry-1.docker.io") -> RegistryReference {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let slash = trimmed.lastIndex(of: "/")
        var name = trimmed
        var tag = "latest"
        if let colon = trimmed.lastIndex(of: ":"), slash.map({ colon > $0 }) ?? true {
            name = String(trimmed[..<colon])
            let value = String(trimmed[trimmed.index(after: colon)...])
            if !value.isEmpty { tag = value }
        }

        let firstComponent = name.split(separator: "/", maxSplits: 1).first.map(String.init) ?? name
        let hasRegistry = firstComponent.contains(".") || firstComponent.contains(":") || firstComponent == "localhost"
        var registry = defaultRegistry
        var repository = name
        if hasRegistry {
            let parts = name.split(separator: "/", maxSplits: 1)
            registry = String(parts[0])
            repository = parts.count > 1 ? String(parts[1]) : ""
        }
        if Self.isDockerHub(registry) {
            registry = "registry-1.docker.io"
            if !repository.contains("/") {
                repository = "library/\(repository)"
            }
        }
        return RegistryReference(registry: registry, repository: repository, tag: tag)
    }

    public static func isDockerHub(_ registry: String) -> Bool {
        registry == "docker.io" || registry == "index.docker.io" || registry == "registry-1.docker.io"
    }

    public var baseURL: URL? {
        URL(string: "https://\(registry)")
    }
}

/// Скачивание образа прямо из реестра (OCI Distribution API), без `dockerd`.
///
/// Порядок как у `docker pull`: `GET /v2/` → `401` с `WWW-Authenticate` → токен →
/// манифест (для мультиархитектурного — выбор `linux/arm64`) → блобы потоком в
/// файл с проверкой SHA-256. Движок в этом не участвует.
public final class RegistryClient: @unchecked Sendable {
    private let transport: RegistryTransport
    private let layout: ImageLayout
    private let platform: OCIPlatform
    private let tokenLock = NSLock()
    private var tokens: [String: String] = [:]

    /// Сколько попыток на один блоб: обрыв на середине слоя — не повод начинать
    /// образ заново, уже скачанное лежит в `.part`-файле.
    public static let downloadAttempts = 3

    public init(transport: RegistryTransport, layout: ImageLayout, platform: String = "linux/arm64") {
        self.transport = transport
        self.layout = layout
        self.platform = OCIPlatform(label: platform) ?? OCIPlatform(os: "linux", architecture: "arm64")
    }

    /// Скачивает образ в хранилище и возвращает запись о нём.
    ///
    /// `availableBytes` — свободное место на телефоне: нужно вдвое больше
    /// размера образа (сжатые блобы и временный файл), иначе честный отказ
    /// лучше, чем падение на середине.
    @discardableResult
    public func pull(
        _ rawReference: String,
        defaultRegistry: String = "registry-1.docker.io",
        availableBytes: Int64? = nil,
        progress: (@Sendable (PullProgress) -> Void)? = nil
    ) async throws -> StoredImage {
        let reference = rawReference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reference.isEmpty else { throw RegistryError.notFound(reference: rawReference) }
        let parts = RegistryReference.parse(reference, defaultRegistry: defaultRegistry)
        guard let baseURL = parts.baseURL else { throw RegistryError.badResponse("адрес реестра \(parts.registry)") }

        do {
            try layout.prepare()
        } catch {
            throw RegistryError.storage("\(error)")
        }

        progress?(PullProgress(phase: .starting))

        let scope = "repository:\(parts.repository):pull"
        let token = try await token(for: baseURL, registry: parts.registry, scope: scope)

        // Манифест: тег может оказаться списком платформ.
        var manifest = try await fetchManifest(
            baseURL: baseURL,
            parts: parts,
            token: token,
            selector: parts.tag
        )

        if let index = manifest.index {
            guard let chosen = Self.select(index.manifests, for: platform) else {
                throw RegistryError.unsupportedPlatform(reference: reference, wanted: platform.label)
            }
            manifest = try await fetchManifest(
                baseURL: baseURL,
                parts: parts,
                token: token,
                selector: chosen.digest
            )
            guard manifest.digest == chosen.digest else {
                throw RegistryError.digestMismatch(digest: chosen.digest)
            }
        }

        guard let imageManifest = manifest.image else {
            throw RegistryError.badResponse("манифест \(reference) не содержит конфиг и слои")
        }

        let total = imageManifest.totalSize
        if let availableBytes, total > 0, total * 2 > availableBytes {
            throw RegistryError.outOfSpace
        }

        // Манифест — тоже блоб: без него layout неполон.
        do {
            try layout.writeBlob(digest: manifest.digest, data: manifest.data)
        } catch {
            throw RegistryError.storage("\(error)")
        }

        let blobs = imageManifest.blobs
        let totalBytes = total
        var completedBytes: Int64 = 0
        var layersDone = 0
        let layersKnown = imageManifest.layers.count

        progress?(
            PullProgress(
                downloadedBytes: 0,
                totalBytes: totalBytes,
                fraction: 0,
                layersDone: 0,
                layersKnown: layersKnown,
                phase: .downloading
            )
        )

        for (index, descriptor) in blobs.enumerated() {
            let isLayer = index > 0
            let alreadyStored = layout.blobSize(descriptor.digest) == descriptor.size
            if !alreadyStored {
                try await downloadBlob(
                    descriptor,
                    baseURL: baseURL,
                    parts: parts,
                    token: token,
                    completedBytes: completedBytes,
                    totalBytes: totalBytes,
                    layersDone: layersDone,
                    layersKnown: layersKnown,
                    progress: progress
                )
            }
            completedBytes += descriptor.size
            if isLayer { layersDone += 1 }
            let fraction = totalBytes > 0
                ? min(Double(completedBytes) / Double(totalBytes), 0.99)
                : 0
            progress?(
                PullProgress(
                    downloadedBytes: completedBytes,
                    totalBytes: totalBytes,
                    fraction: fraction,
                    layersDone: layersDone,
                    layersKnown: layersKnown,
                    phase: .downloading
                )
            )
        }

        progress?(
            PullProgress(
                downloadedBytes: totalBytes,
                totalBytes: totalBytes,
                fraction: 1,
                layersDone: layersDone,
                layersKnown: layersKnown,
                phase: .registering
            )
        )

        let image = StoredImage(
            reference: reference,
            digest: manifest.digest,
            sizeBytes: totalBytes,
            platform: platform.label,
            downloadedAt: Date(),
            sourceRegistry: parts.registry
        )
        let descriptor = OCIDescriptor(
            mediaType: manifest.mediaType ?? "application/vnd.oci.image.manifest.v1+json",
            digest: manifest.digest,
            size: Int64(manifest.data.count),
            platform: platform
        )
        do {
            try layout.addImage(image, manifest: descriptor)
        } catch {
            throw RegistryError.storage("\(error)")
        }
        return image
    }

    // MARK: - Манифесты

    private struct FetchedManifest {
        var data: Data
        var digest: String
        var mediaType: String?
        var index: OCIIndex?
        var image: OCIManifest?
    }

    private func fetchManifest(
        baseURL: URL,
        parts: RegistryReference,
        token: String?,
        selector: String
    ) async throws -> FetchedManifest {
        var headers = Self.manifestAccept
        if let token { headers["Authorization"] = "Bearer \(token)" }
        let url = Self.endpoint(baseURL, "v2/\(parts.repository)/manifests/\(selector)")
        let response = try await transport.get(RegistryRequest(url: url, headers: headers))
        try Self.check(response, reference: "\(parts.repository):\(parts.tag)")

        let data = response.body
        let computed = "sha256:" + SHA256.hex(of: data)
        let mediaType = response.header("content-type")?
            .split(separator: ";").first
            .map { String($0).trimmingCharacters(in: .whitespaces) }

        let decoder = JSONDecoder()
        if let index = try? decoder.decode(OCIIndex.self, from: data), !index.manifests.isEmpty {
            return FetchedManifest(data: data, digest: computed, mediaType: mediaType, index: index, image: nil)
        }
        do {
            let image = try decoder.decode(OCIManifest.self, from: data)
            return FetchedManifest(data: data, digest: computed, mediaType: mediaType, index: nil, image: image)
        } catch {
            throw RegistryError.badResponse("манифест не разбирается: \(error)")
        }
    }

    private static var manifestAccept: [String: String] {
        [
            "Accept": [
                "application/vnd.oci.image.index.v1+json",
                "application/vnd.docker.distribution.manifest.list.v2+json",
                "application/vnd.oci.image.manifest.v1+json",
                "application/vnd.docker.distribution.manifest.v2+json",
            ].joined(separator: ", "),
        ]
    }

    /// Выбор платформы из мультиархитектурного манифеста.
    ///
    /// Вариант (`variant`) сверяется, если он указан и у нас, и у кандидата;
    /// иначе достаточно os+architecture.
    public static func select(_ descriptors: [OCIDescriptor], for platform: OCIPlatform) -> OCIDescriptor? {
        let matching = descriptors.filter { descriptor in
            guard let candidate = descriptor.platform else { return false }
            return candidate.os == platform.os && candidate.architecture == platform.architecture
        }
        if let exact = matching.first(where: { $0.platform?.variant == platform.variant }) {
            return exact
        }
        return matching.first
    }

    // MARK: - Токен

    private func token(for baseURL: URL, registry: String, scope: String) async throws -> String? {
        let cacheKey = "\(registry)|\(scope)"
        if let cached = tokenLock.withLock({ tokens[cacheKey] }) { return cached }

        let ping = try await transport.get(RegistryRequest(url: Self.endpoint(baseURL, "v2/")))
        switch ping.status {
        case 200:
            return nil
        case 401:
            break
        case 429:
            throw RegistryError.rateLimited(reference: scope)
        default:
            throw RegistryError.badResponse("GET /v2/ ответил \(ping.status)")
        }
        guard let header = ping.header("www-authenticate"),
              let challenge = Self.parseChallenge(header),
              let realm = challenge.realm else {
            throw RegistryError.unauthorized(reference: scope, status: ping.status)
        }

        var components = URLComponents(url: realm, resolvingAgainstBaseURL: false)
        var items = components?.queryItems ?? []
        if let service = challenge.service {
            items.append(URLQueryItem(name: "service", value: service))
        }
        items.append(URLQueryItem(name: "scope", value: challenge.scope ?? scope))
        components?.queryItems = items
        guard let tokenURL = components?.url else {
            throw RegistryError.badResponse("адрес токена реестра")
        }

        let response = try await transport.get(RegistryRequest(url: tokenURL))
        switch response.status {
        case 200:
            break
        case 401, 403:
            throw RegistryError.unauthorized(reference: scope, status: response.status)
        case 429:
            throw RegistryError.rateLimited(reference: scope)
        default:
            throw RegistryError.badResponse("токен реестра: \(response.status)")
        }
        let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        guard let value = (object?["token"] as? String) ?? (object?["access_token"] as? String) else {
            throw RegistryError.badResponse("в ответе реестра нет токена")
        }
        tokenLock.withLock { tokens[cacheKey] = value }
        return value
    }

    struct Challenge: Equatable {
        var realm: URL?
        var service: String?
        var scope: String?

        init(realm: URL? = nil, service: String? = nil, scope: String? = nil) {
            self.realm = realm
            self.service = service
            self.scope = scope
        }
    }

    /// `Bearer realm="https://auth.docker.io/token",service="…",scope="…"`.
    static func parseChallenge(_ header: String) -> Challenge? {
        guard header.lowercased().hasPrefix("bearer ") else { return nil }
        var challenge = Challenge()
        let value = String(header.dropFirst("bearer ".count))
        var key = ""
        var buffer = ""
        var inQuotes = false
        func flush() {
            let trimmedKey = key.trimmingCharacters(in: .whitespaces)
            let trimmedValue = buffer.trimmingCharacters(in: .whitespaces)
            switch trimmedKey {
            case "realm": challenge.realm = URL(string: trimmedValue)
            case "service": challenge.service = trimmedValue
            case "scope": challenge.scope = trimmedValue
            default: break
            }
            key = ""
            buffer = ""
        }
        for character in value {
            if character == "\"" {
                inQuotes.toggle()
                continue
            }
            if character == "=", !inQuotes, key.isEmpty {
                key = buffer
                buffer = ""
                continue
            }
            if character == ",", !inQuotes {
                flush()
                continue
            }
            buffer.append(character)
        }
        flush()
        return challenge
    }

    // MARK: - Блобы

    private func downloadBlob(
        _ descriptor: OCIDescriptor,
        baseURL: URL,
        parts: RegistryReference,
        token: String?,
        completedBytes: Int64,
        totalBytes: Int64,
        layersDone: Int,
        layersKnown: Int,
        progress: (@Sendable (PullProgress) -> Void)?
    ) async throws {
        let temporary = layout.temporaryFileURL(for: descriptor.digest)
        var attempt = 1
        let box = ProgressBox()

        while true {
            try Task.checkCancellation()
            let offset = Self.fileSize(temporary)
            var headers: [String: String] = [:]
            if let token { headers["Authorization"] = "Bearer \(token)" }
            let url = Self.endpoint(baseURL, "v2/\(parts.repository)/blobs/\(descriptor.digest)")
            let request = RegistryRequest(url: url, headers: headers, rangeFrom: offset > 0 ? offset : nil)

            let currentAttempt = attempt
            do {
                let response = try await transport.download(
                    request,
                    to: temporary,
                    append: offset > 0
                ) { written in
                    let absolute = box.raise(written)
                    guard totalBytes > 0 else { return }
                    let fraction = min(Double(completedBytes + absolute) / Double(totalBytes), 0.99)
                    progress?(
                        PullProgress(
                            downloadedBytes: completedBytes + absolute,
                            totalBytes: totalBytes,
                            fraction: max(0, fraction),
                            layersDone: layersDone,
                            layersKnown: layersKnown,
                            phase: .downloading,
                            attempt: currentAttempt
                        )
                    )
                }
                try Self.check(response, reference: descriptor.digest, blob: true)

                let actual = "sha256:" + (try SHA256.hex(ofFileAt: temporary))
                guard actual == descriptor.digest else {
                    try? FileManager.default.removeItem(at: temporary)
                    throw RegistryError.digestMismatch(digest: descriptor.digest)
                }
                let size = Self.fileSize(temporary)
                guard size == descriptor.size else {
                    try? FileManager.default.removeItem(at: temporary)
                    throw RegistryError.sizeMismatch(digest: descriptor.digest, expected: descriptor.size, actual: size)
                }
                do {
                    try layout.commitBlob(digest: descriptor.digest, from: temporary)
                } catch {
                    throw RegistryError.storage("\(error)")
                }
                return
            } catch let error as RegistryError {
                let retriable: Bool
                if case .network = error { retriable = true } else { retriable = false }
                guard retriable, attempt < Self.downloadAttempts else {
                    try? FileManager.default.removeItem(at: temporary)
                    throw error
                }
                attempt += 1
                progress?(
                    PullProgress(
                        downloadedBytes: completedBytes + box.value,
                        totalBytes: totalBytes,
                        fraction: totalBytes > 0 ? min(Double(completedBytes + box.value) / Double(totalBytes), 0.99) : 0,
                        layersDone: layersDone,
                        layersKnown: layersKnown,
                        phase: .downloading,
                        attempt: attempt
                    )
                )
                try? await Task.sleep(for: .milliseconds(300 * attempt))
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: temporary)
                throw CancellationError()
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                throw RegistryError.network("\(error)")
            }
        }
    }

    private static func check(_ response: RegistryResponse, reference: String, blob: Bool = false) throws {
        switch response.status {
        case 200, 206:
            return
        case 401, 403:
            throw RegistryError.unauthorized(reference: reference, status: response.status)
        case 404:
            throw RegistryError.notFound(reference: reference)
        case 429:
            throw RegistryError.rateLimited(reference: reference)
        default:
            let text = String(data: response.body, encoding: .utf8)?.prefix(200) ?? ""
            throw RegistryError.badResponse("\(blob ? "блоб" : "манифест") \(reference): \(response.status) \(text)")
        }
    }

    /// Собирает адрес реестра строкой: `appendingPathComponent` съедает
    /// хвостовой слэш, а `GET /v2` вместо `GET /v2/` реестры не принимают.
    static func endpoint(_ baseURL: URL, _ path: String) -> URL {
        var text = baseURL.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return URL(string: text + "/" + path) ?? baseURL
    }

    private static func fileSize(_ url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }
}

/// Максимум записанных байт по блобу: колбэки транспорта идут из его потока, а
/// прогресс обязан не убывать даже при повторе с середины.
final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int64 = 0

    var value: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    @discardableResult
    func raise(_ new: Int64) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        stored = max(stored, new)
        return stored
    }
}
