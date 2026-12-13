// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Образ, который лежит в песочнице приложения: то, что видит вкладка «Образы»,
/// когда движок выключен.
public struct StoredImage: Codable, Equatable, Sendable {
    /// `<repo>:<tag>` — как образ называли при скачивании.
    public var reference: String
    /// Digest манифеста: по нему же блоб в `Store/oci/blobs/sha256/`.
    public var digest: String
    /// Сколько сжатых блобов образа занимает на диске.
    public var sizeBytes: Int64
    /// `linux/arm64`.
    public var platform: String
    public var downloadedAt: Date
    /// Откуда скачали: `registry-1.docker.io`, `mirror.gcr.io`, свой адрес.
    public var sourceRegistry: String

    public init(
        reference: String,
        digest: String,
        sizeBytes: Int64,
        platform: String,
        downloadedAt: Date,
        sourceRegistry: String
    ) {
        self.reference = reference
        self.digest = digest
        self.sizeBytes = sizeBytes
        self.platform = platform
        self.downloadedAt = downloadedAt
        self.sourceRegistry = sourceRegistry
    }
}

/// Список образов для интерфейса: `Store/oci/index.json` — источник правды,
/// `Store/images.json` — его плоская копия, чтобы вкладка «Образы» не разбирала
/// OCI-индекс ради двух строк.
///
/// Читается **без движка**: это и есть смысл этапа — образ, скачанный на iPhone,
/// виден до запуска среды.
public struct ImageCatalog: Sendable {
    public let storeRoot: URL
    public let layout: ImageLayout

    public init(storeRoot: URL) {
        self.storeRoot = storeRoot
        self.layout = ImageLayout(root: storeRoot.appendingPathComponent("oci", isDirectory: true))
    }

    public var catalogURL: URL {
        storeRoot.appendingPathComponent("images.json")
    }

    /// Образы из индекса, в порядке индекса.
    ///
    /// Пустой каталог (файла нет, индекс пуст) — это пусто, а не ошибка. Битый
    /// `index.json` — ошибка: пустой список здесь соврал бы «образов нет», и
    /// приложение предложило бы качать заново то, что уже на диске.
    public func load() throws -> [StoredImage] {
        let descriptors = try layout.images()
        let images = descriptors.compactMap { descriptor -> StoredImage? in
            guard let reference = descriptor.reference else { return nil }
            let downloadedAt = descriptor.annotations?[ImageLayout.downloadedAtAnnotation]
                .flatMap(RegistryClient.date(fromISO8601:)) ?? Date(timeIntervalSince1970: 0)
            let registry = descriptor.annotations?[ImageLayout.registryAnnotation]
                ?? RegistryReference.parse(reference)?.registry
                ?? RegistryReference.defaultRegistry
            return StoredImage(
                reference: reference,
                digest: descriptor.digest,
                sizeBytes: layout.imageSize(digest: descriptor.digest),
                platform: descriptor.platform?.text ?? "linux/arm64",
                downloadedAt: downloadedAt,
                sourceRegistry: registry
            )
        }
        saveIfChanged(images)
        return images
    }

    /// Пересобирает `images.json`. Пишет только когда содержимое изменилось:
    /// список читается по таймеру, и переписывать файл на каждый опрос незачем.
    public func saveIfChanged(_ images: [StoredImage]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(images) else { return }
        if let existing = try? Data(contentsOf: catalogURL), existing == data { return }
        do {
            try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
            try data.write(to: catalogURL, options: .atomic)
        } catch {
            // Кэш для интерфейса не стоит падения скачивания: индекс уже записан.
        }
    }

    /// Объединяет хранилище с ответом движка.
    ///
    /// Источник у каждой строки честно свой: образы, которые есть в движке,
    /// приходят от него (он знает и про `docker build`), а скачанные на iPhone —
    /// из индекса. Строка хранилища получает id `oci:<digest>`: по нему видно,
    /// что образ ещё не в движке, и удалять его нужно из хранилища.
    ///
    /// Сводим **по digest манифеста**, а не по строке тега: один и тот же образ
    /// приходит из двух источников с разными записями имени
    /// (`nginx:alpine` и `docker.io/library/nginx:alpine`) и давал две строки.
    /// Тег сравниваем нормализованным — на случай, когда демон digest не отдал.
    public static func merge(stored: [StoredImage], engine: [ImageSummary]) -> [ImageSummary] {
        var result = engine
        var tags = Set(engine.flatMap { $0.repoTags.map(normalized) })
        var digests = Set(engine.flatMap(\.manifestDigests))
        for image in stored {
            if digests.contains(image.digest) || tags.contains(normalized(image.reference)) {
                continue
            }
            result.append(
                ImageSummary(
                    id: "oci:\(image.digest)",
                    repoTags: [image.reference],
                    sizeBytes: image.sizeBytes,
                    repoDigests: ["\(image.reference)@\(image.digest)"]
                )
            )
            tags.insert(normalized(image.reference))
            digests.insert(image.digest)
        }
        return result
    }

    /// Образы, чьё скачивание не завершилось (отметки в хранилище).
    /// Переживает перезапуск: их надо показать как «прервано, продолжить».
    public func pendingPulls() -> [String] {
        layout.pendingPulls()
    }

    /// Как имя образа сравнивается между источниками: без реестра по умолчанию,
    /// без `library/` и с явным `:latest`. `docker.io/library/nginx` и
    /// `nginx:latest` — это один образ.
    public static func normalized(_ reference: String) -> String {
        var name = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "docker.io/library/", "index.docker.io/library/", "registry-1.docker.io/library/",
            "docker.io/", "index.docker.io/", "registry-1.docker.io/",
        ]
        for prefix in prefixes where name.hasPrefix(prefix) {
            name = String(name.dropFirst(prefix.count))
            break
        }
        if name.hasPrefix("library/") { name = String(name.dropFirst("library/".count)) }
        // Скачано по digest — сравнивать по тегу нечего.
        guard !name.contains("@") else { return name }
        // Тег есть, только если двоеточие правее последнего слэша:
        // `registry:5000/app` — это репозиторий без тега.
        let slash = name.lastIndex(of: "/")
        let colon = name.lastIndex(of: ":")
        let hasTag: Bool
        switch (slash, colon) {
        case (nil, .some): hasTag = true
        case let (.some(slash), .some(colon)): hasTag = colon > slash
        default: hasTag = false
        }
        return hasTag ? name : name + ":latest"
    }

    /// Три состояния образа для интерфейса.
    ///
    /// «Скачано» — это не одно состояние: файлы могут лежать на iPhone, а Docker
    /// о них не знать (тогда контейнер не создаётся), и наоборот. Интерфейс
    /// обязан называть разницу, иначе «скачано» превращается в «образ не
    /// скачан» при запуске (жалоба владельца 13.12).
    public enum ImageStage: String, Equatable, Sendable {
        /// Байты идут прямо сейчас.
        case downloading
        /// Лежит в хранилище iPhone, в Docker его нет.
        case stored
        /// Есть в Docker — из него можно создать контейнер.
        case ready
    }

    public static func stage(
        reference: String,
        digest: String? = nil,
        engine: [ImageSummary],
        downloading: Set<String> = []
    ) -> ImageStage {
        if downloading.contains(reference) { return .downloading }
        let tags = Set(engine.flatMap { $0.repoTags.map(normalized) })
        if tags.contains(normalized(reference)) { return .ready }
        if let digest, Set(engine.flatMap(\.manifestDigests)).contains(digest) { return .ready }
        return .stored
    }

    /// Строка списка пришла из хранилища, а не от движка.
    public static func isStoredID(_ id: String) -> Bool {
        id.hasPrefix("oci:")
    }
}
