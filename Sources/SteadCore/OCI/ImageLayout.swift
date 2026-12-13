// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Дескриптор OCI: то, что в `index.json` и `manifest.json` указывает на блоб.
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
}

public struct OCIPlatform: Codable, Equatable, Sendable {
    public var os: String
    public var architecture: String
    public var variant: String?

    public init(os: String, architecture: String, variant: String? = nil) {
        self.os = os
        self.architecture = architecture
        self.variant = variant
    }

    /// `linux/arm64` — в том виде, в каком платформа хранится в метаданных.
    public var label: String { variant.map { "\(os)/\(architecture)/\($0)" } ?? "\(os)/\(architecture)" }

    public init?(label: String) {
        let parts = label.split(separator: "/")
        guard parts.count >= 2 else { return nil }
        self.os = String(parts[0])
        self.architecture = String(parts[1])
        self.variant = parts.count > 2 ? String(parts[2]) : nil
    }
}

/// `index.json` OCI image layout.
public struct OCIIndex: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var mediaType: String?
    public var manifests: [OCIDescriptor]

    public init(schemaVersion: Int = 2, mediaType: String? = "application/vnd.oci.image.index.v1+json", manifests: [OCIDescriptor] = []) {
        self.schemaVersion = schemaVersion
        self.mediaType = mediaType
        self.manifests = manifests
    }
}

/// Манифест образа: конфиг и слои, на которые он ссылается.
public struct OCIManifest: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var mediaType: String?
    public var config: OCIDescriptor
    public var layers: [OCIDescriptor]

    public init(schemaVersion: Int = 2, mediaType: String? = nil, config: OCIDescriptor, layers: [OCIDescriptor]) {
        self.schemaVersion = schemaVersion
        self.mediaType = mediaType
        self.config = config
        self.layers = layers
    }

    /// Все блобы, на которые ссылается манифест.
    public var blobs: [OCIDescriptor] { [config] + layers }

    /// Суммарный размер образа в сжатом виде.
    public var totalSize: Int64 { blobs.reduce(0) { $0 + $1.size } }
}

/// Образ, скачанный в хранилище iPhone.
public struct StoredImage: Codable, Equatable, Sendable {
    /// `<repo>:<tag>` в том виде, в каком его ввели.
    public var reference: String
    /// Digest манифеста.
    public var digest: String
    /// Суммарный размер блобов.
    public var sizeBytes: Int64
    /// `linux/arm64`.
    public var platform: String
    /// Когда скачан.
    public var downloadedAt: Date?
    /// Откуда скачан: `registry-1.docker.io`, `mirror.gcr.io`, …
    public var sourceRegistry: String

    public init(
        reference: String,
        digest: String,
        sizeBytes: Int64,
        platform: String,
        downloadedAt: Date? = nil,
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

public enum ImageLayoutError: Error, Equatable, CustomStringConvertible {
    case corruptIndex(String)
    case badDigest(String)
    case writeFailed(String)

    public var description: String {
        switch self {
        case .corruptIndex(let detail):
            return "хранилище образов повреждено: \(detail)"
        case .badDigest(let digest):
            return "некорректный digest: \(digest)"
        case .writeFailed(let detail):
            return "не удалось записать хранилище образов: \(detail)"
        }
    }
}

/// OCI image layout на диске iPhone: `oci-layout`, `index.json`,
/// `blobs/sha256/<hex>`.
///
/// Один layout на все образы. Имя файла блоба — его digest, поэтому одинаковый
/// слой двух образов лежит одним файлом (дедупликация бесплатная).
///
/// Запись `index.json` — через временный файл и `rename(2)`: оборванная запись
/// не оставляет полуфайл, в котором пропали ранее скачанные образы.
public final class ImageLayout: @unchecked Sendable {
    public static let layoutFileName = "oci-layout"
    public static let indexFileName = "index.json"
    public static let catalogFileName = "images.json"
    public static let referenceAnnotation = "org.opencontainers.image.ref.name"

    public let directory: URL
    private let lock = NSLock()

    public init(directory: URL) {
        self.directory = directory
    }

    public var blobsDirectory: URL { directory.appendingPathComponent("blobs/sha256", isDirectory: true) }
    public var temporaryDirectory: URL { directory.appendingPathComponent("tmp", isDirectory: true) }
    public var indexURL: URL { directory.appendingPathComponent(Self.indexFileName) }
    public var catalogURL: URL { directory.appendingPathComponent(Self.catalogFileName) }

    /// Создаёт каталоги и пустой layout, если его ещё нет.
    public func prepare() throws {
        lock.lock()
        defer { lock.unlock() }
        try prepareLocked()
    }

    private func prepareLocked() throws {
        do {
            try FileManager.default.createDirectory(at: blobsDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
            let layoutURL = directory.appendingPathComponent(Self.layoutFileName)
            if !FileManager.default.fileExists(atPath: layoutURL.path) {
                try Data(#"{"imageLayoutVersion":"1.0.0"}"#.utf8).write(to: layoutURL, options: .atomic)
            }
            if !FileManager.default.fileExists(atPath: indexURL.path) {
                try writeIndexLocked(OCIIndex())
            }
        } catch {
            throw Self.storageError(error)
        }
    }

    /// Список образов. Пустое хранилище — пустой список, а не ошибка; битый
    /// `index.json` — ошибка, а не «образов нет»: иначе UI соврёт про потерю.
    public func images() throws -> [StoredImage] {
        lock.lock()
        defer { lock.unlock() }
        try prepareLocked()
        let index = try readIndexLocked()
        let catalog = readCatalogLocked()

        var result: [StoredImage] = []
        for descriptor in index.manifests {
            guard let reference = descriptor.annotations?[Self.referenceAnnotation] else { continue }
            if let known = catalog.first(where: { $0.reference == reference && $0.digest == descriptor.digest }) {
                result.append(known)
            } else {
                result.append(
                    StoredImage(
                        reference: reference,
                        digest: descriptor.digest,
                        sizeBytes: descriptor.size,
                        platform: descriptor.platform?.label ?? "",
                        downloadedAt: nil,
                        sourceRegistry: ""
                    )
                )
            }
        }
        result.sort { $0.reference.localizedCaseInsensitiveCompare($1.reference) == .orderedAscending }

        // `images.json` — производная: расхождение с `index.json` чиним сами.
        let normalized = result.sorted { $0.reference < $1.reference }
        if normalized != catalog.sorted(by: { $0.reference < $1.reference }) {
            try? writeCatalogLocked(normalized)
        }
        return result
    }

    /// Есть ли блоб целиком: размер сверяется с ожидаемым.
    public func blobSize(_ digest: String) -> Int64? {
        guard let url = blobURL(digest) else { return nil }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    /// Путь временного файла для скачиваемого блоба.
    public func temporaryFileURL(for digest: String) -> URL {
        let hex = digest.replacingOccurrences(of: "sha256:", with: "")
        return temporaryDirectory.appendingPathComponent("\(hex).part")
    }

    /// Кладёт готовый блоб в хранилище: временный файл переименовывается.
    public func commitBlob(digest: String, from temporary: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        try prepareLocked()
        guard let destination = blobURL(digest) else { throw ImageLayoutError.badDigest(digest) }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            throw Self.storageError(error)
        }
    }

    /// Записывает блоб из памяти (манифест, конфиг небольшого размера).
    public func writeBlob(digest: String, data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        try prepareLocked()
        guard let destination = blobURL(digest) else { throw ImageLayoutError.badDigest(digest) }
        do {
            try data.write(to: destination, options: .atomic)
        } catch {
            throw Self.storageError(error)
        }
    }

    /// Добавляет образ: дескриптор в `index.json` и строку в `images.json`.
    public func addImage(_ image: StoredImage, manifest: OCIDescriptor) throws {
        lock.lock()
        defer { lock.unlock() }
        try prepareLocked()
        var index = try readIndexLocked()
        var descriptor = manifest
        var annotations = descriptor.annotations ?? [:]
        annotations[Self.referenceAnnotation] = image.reference
        descriptor.annotations = annotations
        index.manifests.removeAll { $0.annotations?[Self.referenceAnnotation] == image.reference }
        index.manifests.append(descriptor)
        try writeIndexLocked(index)

        var catalog = readCatalogLocked()
        catalog.removeAll { $0.reference == image.reference }
        catalog.append(image)
        try writeCatalogLocked(catalog)
    }

    /// Убирает образ из индекса; блобы, которые нужны другим образам, остаются.
    @discardableResult
    public func removeImage(reference: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        try prepareLocked()
        var index = try readIndexLocked()
        let before = index.manifests.count
        index.manifests.removeAll { $0.annotations?[Self.referenceAnnotation] == reference }
        let removed = index.manifests.count != before
        if removed {
            try writeIndexLocked(index)
            var catalog = readCatalogLocked()
            catalog.removeAll { $0.reference == reference }
            try writeCatalogLocked(catalog)
            try garbageCollectLocked(index: index)
        }
        return removed
    }

    /// Блобы, на которые ссылаются образы индекса (манифесты и всё из них).
    public func referencedBlobs() throws -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        try prepareLocked()
        return try referencedBlobsLocked(index: try readIndexLocked())
    }

    /// Удаляет временные файлы незавершённых скачиваний. Вызывается при старте
    /// приложения: после убийства процесса `.part`-файлы никому не нужны.
    public func cleanupTemporaryFiles() {
        lock.lock()
        defer { lock.unlock() }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: temporaryDirectory.path) else { return }
        for name in names {
            try? FileManager.default.removeItem(at: temporaryDirectory.appendingPathComponent(name))
        }
    }

    // MARK: - Внутреннее

    private func blobURL(_ digest: String) -> URL? {
        guard digest.hasPrefix("sha256:") else { return nil }
        let hex = digest.dropFirst("sha256:".count)
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        return blobsDirectory.appendingPathComponent(String(hex))
    }

    private func readIndexLocked() throws -> OCIIndex {
        let data: Data
        do {
            data = try Data(contentsOf: indexURL)
        } catch {
            throw ImageLayoutError.corruptIndex("index.json не читается: \(error.localizedDescription)")
        }
        do {
            return try JSONDecoder().decode(OCIIndex.self, from: data)
        } catch {
            throw ImageLayoutError.corruptIndex("index.json не разбирается: \(error)")
        }
    }

    private func writeIndexLocked(_ index: OCIIndex) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(index)
        } catch {
            throw ImageLayoutError.writeFailed("index.json не кодируется: \(error)")
        }
        try writeAtomically(data, to: indexURL)
    }

    private func readCatalogLocked() -> [StoredImage] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: catalogURL),
              let stored = try? decoder.decode([StoredImage].self, from: data) else { return [] }
        return stored
    }

    private func writeCatalogLocked(_ images: [StoredImage]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data: Data
        do {
            data = try encoder.encode(images)
        } catch {
            throw ImageLayoutError.writeFailed("images.json не кодируется: \(error)")
        }
        try writeAtomically(data, to: catalogURL)
    }

    /// Запись через `tmp` + `rename(2)`: файл либо старый, либо новый целиком.
    private func writeAtomically(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp")
        do {
            try data.write(to: temporary, options: .atomic)
        } catch {
            throw Self.storageError(error)
        }
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw ImageLayoutError.writeFailed("rename вернул errno \(code)")
        }
    }

    private func referencedBlobsLocked(index: OCIIndex) throws -> Set<String> {
        var referenced = Set<String>()
        let decoder = JSONDecoder()
        for descriptor in index.manifests {
            referenced.insert(descriptor.digest)
            guard let url = blobURL(descriptor.digest),
                  let data = try? Data(contentsOf: url),
                  let manifest = try? decoder.decode(OCIManifest.self, from: data) else { continue }
            for blob in manifest.blobs {
                referenced.insert(blob.digest)
            }
        }
        return referenced
    }

    /// Чистка блобов, на которые больше не ссылается ни один образ.
    private func garbageCollectLocked(index: OCIIndex) throws {
        let referenced = try referencedBlobsLocked(index: index)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: blobsDirectory.path) else { return }
        for name in names {
            guard !referenced.contains("sha256:\(name)") else { continue }
            try? FileManager.default.removeItem(at: blobsDirectory.appendingPathComponent(name))
        }
    }

    private static func storageError(_ error: Error) -> Error {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError {
            return ImageLayoutError.writeFailed("на устройстве нет места")
        }
        return ImageLayoutError.writeFailed(error.localizedDescription)
    }
}
