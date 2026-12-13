// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Платформа манифеста в индексе: `linux/arm64` — то, что нужно телефону.
public struct OCIPlatform: Codable, Equatable, Sendable {
    public var architecture: String
    public var os: String
    public var variant: String?

    public init(architecture: String, os: String, variant: String?) {
        self.architecture = architecture
        self.os = os
        self.variant = variant
    }

    /// `linux/arm64` — как платформа называется в разговоре и в тестах.
    public var text: String { "\(os)/\(architecture)" }
}

/// Дескриптор блоба: то же, что `Descriptor` в OCI image spec.
public struct OCIDescriptor: Codable, Equatable, Sendable {
    public var mediaType: String
    public var digest: String
    public var size: Int64
    public var platform: OCIPlatform?
    public var annotations: [String: String]?

    public init(
        mediaType: String,
        digest: String,
        size: Int64,
        platform: OCIPlatform? = nil,
        annotations: [String: String]? = nil
    ) {
        self.mediaType = mediaType
        self.digest = digest
        self.size = size
        self.platform = platform
        self.annotations = annotations
    }

    public var reference: String? { annotations?[ImageLayout.referenceAnnotation] }
}

/// `index.json` целиком.
public struct OCIIndex: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var mediaType: String?
    public var manifests: [OCIDescriptor]

    public init(schemaVersion: Int = 2, mediaType: String?, manifests: [OCIDescriptor]) {
        self.schemaVersion = schemaVersion
        self.mediaType = mediaType
        self.manifests = manifests
    }
}

public enum ImageLayoutError: Error, Equatable, CustomStringConvertible {
    case badDigest(String)
    case blobMissing(String)
    case digestMismatch(expected: String, actual: String)
    /// `index.json` не разбирается. Уже скачанные блобы при этом целы:
    /// их не трогаем, пока индекс не починят, — так данные не теряются.
    case indexCorrupted(String)
    case io(String)

    public var description: String {
        switch self {
        case .badDigest(let digest):
            return "непонятный digest «\(digest)»: ожидается sha256:<64 шестнадцатеричных знака>"
        case .blobMissing(let digest):
            return "в хранилище нет блоба \(digest)"
        case .digestMismatch(let expected, let actual):
            return "контрольная сумма не сошлась: ожидали \(expected), получили \(actual)"
        case .indexCorrupted(let reason):
            return "index.json испорчен (\(reason)); скачанные блобы на месте, чинить нужно индекс"
        case .io(let reason):
            return "хранилище образов: \(reason)"
        }
    }
}

/// OCI image layout в песочнице приложения: `Store/oci/`.
///
/// Раскладка ровно как в спецификации OCI image layout:
///
///     Store/oci/oci-layout          {"imageLayoutVersion":"1.0.0"}
///     Store/oci/index.json          манифесты, по дескриптору на образ
///     Store/oci/blobs/sha256/<hex>  конфиги и слои как пришли из реестра
///
/// Дедуп бесплатный: имя файла — это digest, поэтому один и тот же слой двух
/// образов лежит одним файлом. Индекс пишется атомарно (tmp + rename): приложение
/// на телефоне могут убить посреди записи, и образы, которые уже скачаны, из-за
/// этого пропадать не должны.
public struct ImageLayout: Sendable {
    public static let layoutVersion = "1.0.0"
    /// Аннотация OCI: `<repo>:<tag>` — по ней интерфейс узнаёт образ.
    public static let referenceAnnotation = "org.opencontainers.image.ref.name"
    /// Наша аннотация: когда образ скачали (ISO 8601).
    public static let downloadedAtAnnotation = "dev.stead.downloaded-at"
    /// Наша аннотация: из какого реестра скачали.
    public static let registryAnnotation = "dev.stead.registry"

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var layoutURL: URL { root.appendingPathComponent("oci-layout") }
    public var indexURL: URL { root.appendingPathComponent("index.json") }
    public var blobDirectory: URL { root.appendingPathComponent("blobs/sha256", isDirectory: true) }
    public var temporaryDirectory: URL { root.appendingPathComponent("tmp", isDirectory: true) }
    /// Отметки «этот образ качался и не докачался».
    public var pullDirectory: URL { root.appendingPathComponent("pulling", isDirectory: true) }

    /// Готовит каталоги и `oci-layout`. Повторный вызов ничего не ломает.
    public func prepare() throws {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: blobDirectory, withIntermediateDirectories: true)
            try manager.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        } catch {
            throw ImageLayoutError.io("не удалось создать каталоги: \(error.localizedDescription)")
        }
        if !manager.fileExists(atPath: layoutURL.path) {
            let marker = #"{"imageLayoutVersion":"\#(Self.layoutVersion)"}"#
            do {
                try Data(marker.utf8).write(to: layoutURL, options: .atomic)
            } catch {
                throw ImageLayoutError.io("не удалось записать oci-layout: \(error.localizedDescription)")
            }
        }
    }

    /// Путь блоба по digest. Digest проверяется до склейки пути: иначе из
    /// реестра можно было бы «вытащить» запись мимо каталога хранилища.
    public func blobURL(for digest: String) throws -> URL {
        guard let hex = Self.hex(from: digest), hex.count == 64 else {
            throw ImageLayoutError.badDigest(digest)
        }
        return blobDirectory.appendingPathComponent(hex)
    }

    public func hasBlob(_ digest: String) -> Bool {
        guard let url = try? blobURL(for: digest) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    public func blobSize(_ digest: String) -> Int64? {
        guard let url = try? blobURL(for: digest),
              let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else { return nil }
        return Int64(size)
    }

    public func blob(_ digest: String) throws -> Data {
        let url = try blobURL(for: digest)
        guard let data = try? Data(contentsOf: url) else {
            throw ImageLayoutError.blobMissing(digest)
        }
        return data
    }

    /// Кладёт блоб и возвращает его digest. Тот же digest второй раз файл не
    /// дублирует: содержимое уже на месте, писать нечего.
    @discardableResult
    public func storeBlob(_ data: Data, expecting expected: String? = nil) throws -> String {
        let actual = SHA256.digest(of: data)
        if let expected, expected != actual {
            throw ImageLayoutError.digestMismatch(expected: expected, actual: actual)
        }
        let url = try blobURL(for: actual)
        if FileManager.default.fileExists(atPath: url.path) { return actual }
        try prepare()
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw ImageLayoutError.io("не удалось записать блоб \(actual): \(error.localizedDescription)")
        }
        return actual
    }

    /// Забирает блоб из временного файла: скачивание уже проверило его digest,
    /// поэтому файл просто переезжает на место (rename, без второго прохода
    /// SHA-256 по сотне мегабайт).
    public func adopt(fileAt temporary: URL, digest: String) throws {
        let url = try blobURL(for: digest)
        try prepare()
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: temporary)
            return
        }
        do {
            try FileManager.default.moveItem(at: temporary, to: url)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw ImageLayoutError.io("не удалось положить блоб \(digest): \(error.localizedDescription)")
        }
    }

    /// Новый временный файл для скачивания. Лежит внутри хранилища, чтобы
    /// `tmp` можно было честно чистить при старте.
    public func makeTemporaryFile() throws -> URL {
        try prepare()
        let url = temporaryDirectory.appendingPathComponent("blob-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw ImageLayoutError.io("не удалось создать временный файл в \(temporaryDirectory.path)")
        }
        return url
    }

    /// Убирает недокачанные хвосты прошлых запусков. Образы и блобы не трогает.
    public func cleanTemporaryFiles() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: temporaryDirectory.path) else {
            return
        }
        for name in names {
            try? FileManager.default.removeItem(at: temporaryDirectory.appendingPathComponent(name))
        }
    }

    // MARK: - Отметки незавершённого скачивания

    /// Запоминает, что образ начали качать. Файл-отметка переживает
    /// перезапуск приложения — иначе недокачанный образ после перезапуска
    /// выглядел как «скачано» (жалоба владельца 13.12: `nginx:alpine` «скачан»,
    /// а Docker его не видит), потому что список строится по индексу, а
    /// отсутствие индекса означает «образа нет», а не «качали и не докачали».
    ///
    /// Имя файла — SHA-256 от ссылки: в имени образа бывают `/` и `:`, а
    /// содержимое — сама ссылка, чтобы читать отметку без разбора имён.
    public func markPull(_ reference: String) {
        guard !reference.isEmpty else { return }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: pullDirectory, withIntermediateDirectories: true)
            try Data(reference.utf8).write(to: pullMarkerURL(reference), options: .atomic)
        } catch {
            // Отметка — подсказка для интерфейса, а не условие скачивания.
        }
    }

    /// Скачивание дошло до конца (индекс записан) — отметка больше не нужна.
    public func clearPull(_ reference: String) {
        guard !reference.isEmpty else { return }
        try? FileManager.default.removeItem(at: pullMarkerURL(reference))
    }

    /// Образы, скачивание которых не завершилось: их надо назвать словами
    /// («прервано, продолжить»), а не показывать готовыми.
    public func pendingPulls() -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: pullDirectory.path) else {
            return []
        }
        return names.compactMap { name in
            guard let data = try? Data(contentsOf: pullDirectory.appendingPathComponent(name)),
                  let reference = String(data: data, encoding: .utf8),
                  !reference.isEmpty else { return nil }
            return reference
        }.sorted()
    }

    private func pullMarkerURL(_ reference: String) -> URL {
        let hex = String(SHA256.digest(of: Data(reference.utf8)).dropFirst("sha256:".count))
        return pullDirectory.appendingPathComponent(hex + ".ref")
    }

    /// Образы из индекса. Нет файла — пустое хранилище, это не ошибка. Файл
    /// есть, но не разбирается — ошибка: пустой список соврал бы «образов нет»,
    /// и приложение качало бы заново то, что уже лежит на диске.
    public func images() throws -> [OCIDescriptor] {
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return [] }
        return try readIndex().manifests
    }

    public func image(reference: String) throws -> OCIDescriptor? {
        try images().first { $0.reference == reference }
    }

    /// Добавляет образ в индекс (или заменяет дескриптор с той же ссылкой).
    ///
    /// Испорченный индекс не перезаписываем: сначала человек/приложение должны
    /// увидеть ошибку, а блобы — остаться на месте.
    public func addImage(_ descriptor: OCIDescriptor) throws {
        var index = try readIndex()
        if let reference = descriptor.reference,
           let position = index.manifests.firstIndex(where: { $0.reference == reference }) {
            index.manifests[position] = descriptor
        } else {
            index.manifests.append(descriptor)
        }
        try write(index)
    }

    /// Убирает образ и его блобы, которые больше никому не нужны. Общий слой
    /// другого образа остаётся: перед удалением считаем, что ещё используется.
    public func removeImage(reference: String) throws {
        var index = try readIndex()
        guard let position = index.manifests.firstIndex(where: { $0.reference == reference }) else {
            return
        }
        let removed = index.manifests.remove(at: position)
        // Сначала индекс, потом файлы: если приложение убьют между шагами,
        // останутся лишние блобы (мусор), но не битая ссылка на образ.
        try write(index)
        var stillNeeded: Set<String> = []
        for descriptor in index.manifests {
            stillNeeded.formUnion(reachableDigests(from: descriptor))
        }
        for digest in reachableDigests(from: removed).subtracting(stillNeeded) {
            if let url = try? blobURL(for: digest) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Все блобы, без которых образ не собрать: манифест, его конфиг и слои.
    /// Манифест-лист раскрывается до дочерних манифестов.
    ///
    /// В JSON пробуем разбирать только небольшие блобы: манифест и конфиг
    /// измеряются сотнями килобайт, а слой — сотнями мегабайт, и читать его
    /// целиком ради попытки разбора нельзя.
    public func reachableDigests(from descriptor: OCIDescriptor) -> Set<String> {
        var seen: Set<String> = []
        var queue = [descriptor.digest]
        while let digest = queue.popLast() {
            guard seen.insert(digest).inserted else { continue }
            guard let size = blobSize(digest), size <= 2 << 20,
                  let data = try? blob(digest),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            var children: [String] = []
            if let config = object["config"] as? [String: Any],
               let child = config["digest"] as? String {
                children.append(child)
            }
            if let layers = object["layers"] as? [[String: Any]] {
                children.append(contentsOf: layers.compactMap { $0["digest"] as? String })
            }
            if let manifests = object["manifests"] as? [[String: Any]] {
                children.append(contentsOf: manifests.compactMap { $0["digest"] as? String })
            }
            queue.append(contentsOf: children)
        }
        return seen
    }

    /// Сколько образ занимает на диске: сумма его блобов (сжатых).
    public func imageSize(digest: String) -> Int64 {
        reachableDigests(from: OCIDescriptor(mediaType: "", digest: digest, size: 0))
            .compactMap { blobSize($0) }
            .reduce(0, +)
    }

    /// Из `sha256:<hex>` — `<hex>`. `nil` — это не digest.
    public static func hex(from digest: String) -> String? {
        let prefix = "sha256:"
        guard digest.hasPrefix(prefix) else { return nil }
        let hex = String(digest.dropFirst(prefix.count)).lowercased()
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
        return hex
    }

    private func readIndex() throws -> OCIIndex {
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            return OCIIndex(mediaType: "application/vnd.oci.image.index.v1+json", manifests: [])
        }
        let data: Data
        do {
            data = try Data(contentsOf: indexURL)
        } catch {
            throw ImageLayoutError.indexCorrupted("файл не читается: \(error.localizedDescription)")
        }
        guard !data.isEmpty else { throw ImageLayoutError.indexCorrupted("файл пуст") }
        do {
            return try JSONDecoder().decode(OCIIndex.self, from: data)
        } catch {
            throw ImageLayoutError.indexCorrupted(String(describing: error))
        }
    }

    /// Атомарная запись: tmp в том же каталоге и rename поверх старого файла.
    /// Тот же каталог важен — rename атомарен только в пределах файловой системы.
    private func write(_ index: OCIIndex) throws {
        try prepare()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do {
            data = try encoder.encode(index)
        } catch {
            throw ImageLayoutError.io("индекс не кодируется: \(error.localizedDescription)")
        }
        let temporary = temporaryDirectory.appendingPathComponent("index-\(UUID().uuidString).json")
        do {
            try data.write(to: temporary)
            if FileManager.default.fileExists(atPath: indexURL.path) {
                _ = try FileManager.default.replaceItemAt(indexURL, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: indexURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw ImageLayoutError.io("не удалось записать index.json: \(error.localizedDescription)")
        }
    }
}
