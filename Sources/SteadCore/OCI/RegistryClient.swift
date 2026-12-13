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
    public var display: String {
        let repository = self.repository.hasPrefix("library/") && registry == Self.defaultRegistry
            ? String(self.repository.dropFirst("library/".count))
            : self.repository
        let name = registry == Self.defaultRegistry ? repository : "\(registry)/\(repository)"
        if let digest { return "\(name)@\(digest)" }
        return "\(name):\(tag)"
    }

    public static func parse(_ raw: String) -> RegistryReference? {
        var rest = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rest.isEmpty, !rest.contains(" ") else { return nil }

        var registry = defaultRegistry
        if let slash = rest.firstIndex(of: "/") {
            let first = String(rest[rest.startIndex..<slash])
            // Реестр — первый компонент с точкой/двоеточием или localhost:
            // `docker.io/library/nginx`, `ghcr.io/foo/bar`, `127.0.0.1:5000/app`.
            if first.contains(".") || first.contains(":") || first == "localhost" {
                registry = first
                rest = String(rest[rest.index(after: slash)...])
            }
        }
        if registry == "docker.io" || registry == "index.docker.io" {
            registry = defaultRegistry
        }

        var digest: String?
        if let at = rest.firstIndex(of: "@") {
            digest = String(rest[rest.index(after: at)...])
            rest = String(rest[rest.startIndex..<at])
            guard let digest, ImageLayout.hex(from: digest) != nil else { return nil }
        }

        var tag = "latest"
        let slash = rest.lastIndex(of: "/") ?? rest.startIndex
        if let colon = rest.lastIndex(of: ":"), colon > slash {
            tag = String(rest[rest.index(after: colon)...])
            rest = String(rest[rest.startIndex..<colon])
            if tag.isEmpty { tag = "latest" }
        }
        guard !rest.isEmpty else { return nil }

        var repository = rest
        if registry == defaultRegistry, !repository.contains("/") {
            repository = "library/" + repository
        }
        return RegistryReference(registry: registry, repository: repository, tag: tag, digest: digest)
    }
}

public enum RegistryError: Error, Equatable, CustomStringConvertible {
    case badReference(String)
    case unauthorized(String)
    case notFound(String)
    case rateLimited
    case unexpectedStatus(code: Int, message: String)
    /// В реестре нет варианта под arm64 (или только amd64): отказ словами.
    case unsupportedPlatform(String)
    case digestMismatch(expected: String, actual: String)
    case transferInterrupted(String)
    case notEnoughSpace(needed: Int64, available: Int64)
    case manifestUnreadable(String)
    /// Не все слои на месте: образ НЕ готов, в индекс не пишем.
    case downloadIncomplete(missing: [String])

    public var description: String {
        switch self {
        case .badReference(let raw):
            return "непонятное имя образа «\(raw)»: нужно имя и тег, например nginx:alpine"
        case .unauthorized(let reference):
            return "реестр не пустил к «\(reference)»: нужны учётные данные "
                + "(лимит Docker Hub для анонимов или закрытый реестр)"
        case .notFound(let reference):
            return "образа «\(reference)» нет в реестре"
        case .rateLimited:
            return "реестр ограничил скачивания, повторите позже или укажите свой реестр"
        case .unexpectedStatus(let code, let message):
            return "реестр ответил \(code)\(message.isEmpty ? "" : ": \(message)")"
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
        case .downloadIncomplete(let missing):
            return "образ скачался не полностью: нет \(missing.count) "
                + (missing.count == 1 ? "слоя" : "слоёв")
                + " — повторите загрузку"
        }
    }
}

/// Клиент OCI Distribution API: токен, манифест, слои — без участия движка.
///
/// Это то, что делает `docker pull`, только на стороне приложения: движок может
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
    /// Сколько места на диске. `nil` — не проверять (тесты, Linux).
    private let availableBytes: (@Sendable () -> Int64?)?
    private let now: @Sendable () -> Date

    public init(
        transport: RegistryTransport,
        availableBytes: (@Sendable () -> Int64?)? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.transport = transport
        self.availableBytes = availableBytes
        self.now = now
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
        // Отметка «качаем»: переживает перезапуск приложения, чтобы недокачанный
        // образ назывался «прервано», а не «скачано» (жалоба владельца 13.12).
        layout.markPull(reference.display)
        progress?(PullProgress(phase: .starting))

        let token = try await authorize(reference)
        try Task.checkCancellation()

        var manifest = try await manifest(for: reference, at: reference.manifestReference, token: token)
        if manifest.isIndex {
            // В манифест-листе по варианту на платформу: берём linux/arm64 и
            // говорим словами, если его нет.
            let selected = try selectArm64(from: manifest.children, reference: reference)
            manifest = try await self.manifest(for: reference, at: selected.digest, token: token)
            if manifest.isIndex {
                // Вложенный индекс — редкость; второй раз спускаемся так же.
                let deeper = try selectArm64(from: manifest.children, reference: reference)
                manifest = try await self.manifest(for: reference, at: deeper.digest, token: token)
            }
        }
        guard let configDescriptor = manifest.config else {
            throw RegistryError.manifestUnreadable("в манифесте нет конфига образа")
        }

        let configData = try await blobData(configDescriptor, reference: reference, token: token)
        try verifyPlatform(ofConfig: configData, reference: reference)

        // Манифест и конфиг — маленькие, их кладём целиком; слои — потоком.
        let manifestDigest = try layout.storeBlob(manifest.body, expecting: manifest.digest)
        try layout.storeBlob(configData, expecting: configDescriptor.digest)

        let layers = manifest.layers
        let totalBytes = Int64(configData.count)
            + layers.reduce(Int64(0)) { $0 + $1.size }
        try checkSpace(layers: layers, configBytes: Int64(configData.count), layout: layout)

        var downloaded = layers
            .filter { isUsable($0, in: layout) }
            .reduce(Int64(0)) { $0 + $1.size }
        var done = layers.filter { isUsable($0, in: layout) }.count
        let known = max(layers.count, 1)
        progress?(
            PullProgress(
                downloadedBytes: downloaded,
                totalBytes: totalBytes,
                fraction: totalBytes > 0 ? min(0.99, Double(downloaded) / Double(totalBytes)) : 0,
                layersDone: done,
                layersKnown: known,
                phase: .downloading
            )
        )

        for layer in layers {
            try Task.checkCancellation()
            if isUsable(layer, in: layout) { continue }
            downloaded += try await downloadBlob(
                layer,
                reference: reference,
                token: token,
                into: layout
            ) { [downloaded, totalBytes, done, known] chunkBytes in
                let bytes = downloaded + chunkBytes
                progress?(
                    PullProgress(
                        downloadedBytes: bytes,
                        totalBytes: totalBytes,
                        fraction: totalBytes > 0 ? min(0.99, Double(bytes) / Double(totalBytes)) : 0,
                        layersDone: done,
                        layersKnown: known,
                        phase: .downloading
                    )
                )
            }
            done += 1
            progress?(
                PullProgress(
                    downloadedBytes: downloaded,
                    totalBytes: totalBytes,
                    fraction: totalBytes > 0 ? min(0.99, Double(downloaded) / Double(totalBytes)) : 0,
                    layersDone: done,
                    layersKnown: known,
                    phase: .downloading
                )
            )
        }

        // «Готово» — только когда на диске все слои объявленного размера и
        // конфиг. Обрыв связи после последнего куска, чужой блоб с тем же
        // именем и недокачанный хвост прошлой попытки выглядят одинаково —
        // файл есть, — поэтому размер сверяем с манифестом, а не с фактом
        // существования файла.
        var missing = layers.filter { !isUsable($0, in: layout) }.map(\.digest)
        if !isUsable(configDescriptor, in: layout) {
            missing.insert(configDescriptor.digest, at: 0)
        }
        guard missing.isEmpty else {
            throw RegistryError.downloadIncomplete(missing: missing)
        }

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
        // Индекс записан — скачивание завершено по-настоящему.
        layout.clearPull(reference.display)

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

    /// `GET /v2/` → если 401, разбираем `WWW-Authenticate`. Для Docker Hub это
    /// Bearer-токен с `auth.docker.io`; Basic (закрытый реестр) в этой версии не
    /// поддержан — учётные данные отдельной карточкой.
    private func authorize(_ reference: RegistryReference) async throws -> String? {
        let probeURL = URL(string: "https://\(reference.registry)/v2/")!
        let probe = try await transport.get(RegistryRequest(url: probeURL))
        if probe.status == 200 { return nil }
        if probe.status == 429 { throw RegistryError.rateLimited }
        guard probe.status == 401 else {
            throw RegistryError.unexpectedStatus(code: probe.status, message: Self.text(of: probe.body))
        }
        guard let challenge = RegistryChallenge.parse(probe.header("WWW-Authenticate")) else {
            throw RegistryError.unauthorized(reference.display)
        }
        guard challenge.scheme.lowercased() == "bearer",
              let realm = challenge.parameters["realm"],
              var components = URLComponents(string: realm) else {
            throw RegistryError.unauthorized(reference.display)
        }
        var items = components.queryItems ?? []
        if let service = challenge.parameters["service"] {
            items.append(URLQueryItem(name: "service", value: service))
        }
        let scope = challenge.parameters["scope"] ?? "repository:\(reference.repository):pull"
        items.append(URLQueryItem(name: "scope", value: scope))
        components.queryItems = items
        guard let tokenURL = components.url else {
            throw RegistryError.unauthorized(reference.display)
        }
        let response = try await transport.get(RegistryRequest(url: tokenURL))
        switch response.status {
        case 200: break
        case 401, 403: throw RegistryError.unauthorized(reference.display)
        case 429: throw RegistryError.rateLimited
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
        token: String?
    ) async throws -> ManifestDocument {
        var headers = ["Accept": Self.acceptedManifestTypes]
        if let token { headers["Authorization"] = "Bearer \(token)" }
        let url = URL(string: "https://\(reference.registry)/v2/\(reference.repository)/manifests/\(name)")!
        let response = try await transport.get(RegistryRequest(url: url, headers: headers))
        switch response.status {
        case 200: break
        case 401, 403: throw RegistryError.unauthorized(reference.display)
        case 404: throw RegistryError.notFound(reference.display)
        case 429: throw RegistryError.rateLimited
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
        token: String?
    ) async throws -> Data {
        var headers: [String: String] = [:]
        if let token { headers["Authorization"] = "Bearer \(token)" }
        let url = URL(string: "https://\(reference.registry)/v2/\(reference.repository)/blobs/\(descriptor.digest)")!
        let response = try await transport.get(RegistryRequest(url: url, headers: headers))
        switch response.status {
        case 200: break
        case 401, 403: throw RegistryError.unauthorized(reference.display)
        case 404: throw RegistryError.notFound(reference.display)
        case 429: throw RegistryError.rateLimited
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

    /// Блоб уже на месте **и** его размер совпадает с манифестом.
    ///
    /// Проверять только существование файла нельзя: недокачанный хвост прошлой
    /// попытки или чужой блоб с тем же digest лежат на диске, но образом не
    /// являются, — и «скачано» превращалось в «образ не скачан» при запуске.
    /// Полный SHA-256 повторно не считаем: имя файла — это digest, а размер
    /// ловит обрезанный файл без чтения сотен мегабайт.
    private func isUsable(_ descriptor: OCIDescriptor, in layout: ImageLayout) -> Bool {
        guard let size = layout.blobSize(descriptor.digest) else { return false }
        return size == descriptor.size
    }

    private func checkSpace(
        layers: [OCIDescriptor],
        configBytes: Int64,
        layout: ImageLayout
    ) throws {
        guard let availableBytes, let available = availableBytes() else { return }
        // Дважды: сами слои и временный файл, который станет блобом только после
        // проверки контрольной суммы.
        let missing = layers.reduce(Int64(0)) { $0 + (isUsable($1, in: layout) ? 0 : $1.size) }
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
        token: String?,
        into layout: ImageLayout,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) async throws -> Int64 {
        let attempts = 3
        var lastError: Error?
        for attempt in 1...attempts {
            try Task.checkCancellation()
            var headers: [String: String] = [:]
            if let token { headers["Authorization"] = "Bearer \(token)" }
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
                    throw RegistryError.unauthorized(reference.display)
                case 404:
                    throw RegistryError.notFound(reference.display)
                case 429:
                    throw RegistryError.rateLimited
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
                guard Self.isRetryable(error), attempt < attempts else {
                    if let registry = error as? RegistryError { throw registry }
                    throw RegistryError.transferInterrupted(String(describing: error))
                }
                lastError = error
                // Пауза перед повтором: реестр мог просто притормозить.
                try? await Task.sleep(for: .seconds(attempt))
            }
        }
        throw lastError.map { RegistryError.transferInterrupted(String(describing: $0)) }
            ?? RegistryError.transferInterrupted("слой не скачался")
    }

    /// Оборвалась передача, а не пришёл отказ: повторяем.
    private static func isRetryable(_ error: Error) -> Bool {
        if error is RegistryTransferInterrupted { return true }
        return false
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

/// Приёмник скачиваемого слоя: файл и SHA-256 по ходу в одном объекте.
///
/// Так замыкание потока не держит изменяемых локальных переменных (Swift 6
/// запрещает их менять из `@Sendable`), а порядок соблюдается блокировкой — как
/// у `PullProgressTracker`.
final class BlobSink: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: FileHandle?
    private var hasher = SHA256()
    private var bytes: Int64 = 0
    /// Ошибка записи на диск (например, кончилось место): отдаём её в конце,
    /// чтобы человек прочитал «нет места», а не «сумма не сошлась».
    private var failure: Error?
    private let onBytes: @Sendable (Int64) -> Void

    init(url: URL, onBytes: @escaping @Sendable (Int64) -> Void) throws {
        self.handle = try FileHandle(forWritingTo: url)
        self.onBytes = onBytes
    }

    func write(_ chunk: Data) {
        lock.lock()
        guard let handle else {
            lock.unlock()
            return
        }
        do {
            try handle.write(contentsOf: chunk)
        } catch {
            failure = failure ?? error
            lock.unlock()
            return
        }
        hasher.update(chunk)
        bytes += Int64(chunk.count)
        lock.unlock()
        onBytes(Int64(chunk.count))
    }

    func finish() throws -> (digest: String, bytes: Int64) {
        lock.lock()
        defer { lock.unlock() }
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
