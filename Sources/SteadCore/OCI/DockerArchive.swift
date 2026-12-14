// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

public enum DockerArchiveError: Error, Equatable, CustomStringConvertible, LocalizedMessageError {
    case imageNotFound(String)
    case blobMissing(String)
    case badManifest(LocalizedMessage)
    case io(LocalizedMessage)

    /// Текст для человека: ключ и аргументы, слова выбирает приложение.
    public var message: LocalizedMessage {
        switch self {
        case .imageNotFound(let reference):
            return LocalizedMessage("docker.archive.error.image.not.found", .text(reference))
        case .blobMissing(let digest):
            return LocalizedMessage("docker.archive.error.blob.missing", .text(digest))
        case .badManifest(let reason):
            return LocalizedMessage("docker.archive.error.bad.manifest", .message(reason))
        case .io(let reason):
            return LocalizedMessage("docker.archive.error.io", .message(reason))
        }
    }

    /// Машинная запись для журнала и отладки.
    public var description: String { message.logText }
}

/// Сборка `docker-archive` из OCI layout — то, что принимает `POST /images/load`
/// (он же `docker load`).
///
/// Раскладка ровно как у `docker save`:
///
///     manifest.json                 [{Config, RepoTags, Layers}]
///     <hex config digest>/json      конфиг образа как он есть
///     <hex layer digest>/layer.tar  слой как он есть (сжатый — демон распакует)
///
/// Слои не пересобираются и не распаковываются: блоб уже проверен по SHA-256 при
/// скачивании, а распаковка сотни мегабайт на телефоне — это минуты и второе
/// место на диске. Docker определяет сжатие по содержимому файла, поэтому
/// `layer.tar` с gzip внутри загружается штатно.
public enum DockerArchive {
    /// Что попало в архив: для журнала и проверок.
    public struct Contents: Equatable, Sendable {
        public var reference: String
        public var configDigest: String
        public var layerDigests: [String]
        /// Размер архива в байтах.
        public var sizeBytes: Int64

        public init(reference: String, configDigest: String, layerDigests: [String], sizeBytes: Int64) {
            self.reference = reference
            self.configDigest = configDigest
            self.layerDigests = layerDigests
            self.sizeBytes = sizeBytes
        }
    }

    /// Пишет docker-archive одного образа в файл `url`.
    ///
    /// Файл, а не `Data`: образ — сотни мегабайт, и держать его целиком в памяти
    /// на телефоне нельзя. Пишем потоком, блоб за блобом.
    @discardableResult
    public static func write(
        layout: ImageLayout,
        reference: String,
        to url: URL
    ) throws -> Contents {
        let descriptor = try imageDescriptor(layout: layout, reference: reference)
        let manifestBlob = try readBlob(layout: layout, digest: descriptor.digest)
        let (configDigest, layerDigests) = try parse(manifest: manifestBlob, reference: reference, layout: layout)

        let manifest = """
        [{"Config":"\(entryPath(configDigest, name: "json"))",\
        "RepoTags":["\(escape(reference))"],\
        "Layers":[\(layerDigests.map { "\"\(entryPath($0, name: "layer.tar"))\"" }.joined(separator: ","))]}]
        """

        var writer: TarWriter
        do {
            writer = try TarWriter(url: url)
        } catch {
            throw DockerArchiveError.io(.untranslated(error.localizedDescription))
        }
        do {
            try writer.append(path: "manifest.json", data: Data(manifest.utf8))
            try writer.append(
                path: entryPath(configDigest, name: "json"),
                contentsOf: layout.blobURL(for: configDigest)
            )
            for digest in layerDigests {
                let blob = try layout.blobURL(for: digest)
                guard FileManager.default.fileExists(atPath: blob.path) else {
                    throw DockerArchiveError.blobMissing(digest)
                }
                try writer.append(path: entryPath(digest, name: "layer.tar"), contentsOf: blob)
            }
            try writer.finish()
        } catch let error as DockerArchiveError {
            try? FileManager.default.removeItem(at: url)
            throw error
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw DockerArchiveError.io(.untranslated(error.localizedDescription))
        }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        return Contents(
            reference: reference,
            configDigest: configDigest,
            layerDigests: layerDigests,
            sizeBytes: size
        )
    }

    /// Дескриптор образа из индекса. Ссылку понимаем и как `<repo>:<tag>`, и как
    /// digest: `docker load` тег из индекса всё равно не спрашивает.
    private static func imageDescriptor(layout: ImageLayout, reference: String) throws -> OCIDescriptor {
        if let descriptor = try layout.image(reference: reference) { return descriptor }
        if let descriptor = try layout.images().first(where: { $0.digest == reference }) {
            return descriptor
        }
        throw DockerArchiveError.imageNotFound(reference)
    }

    private static func readBlob(layout: ImageLayout, digest: String) throws -> Data {
        do {
            return try layout.blob(digest)
        } catch {
            throw DockerArchiveError.blobMissing(digest)
        }
    }

    /// Конфиг и слои из манифеста. Манифест-лист раскрывается до первого образа:
    /// в индекс при скачивании попадает уже выбранный `linux/arm64`, но старые
    /// индексы могли сохранить лист.
    private static func parse(
        manifest data: Data,
        reference: String,
        layout: ImageLayout
    ) throws -> (config: String, layers: [String]) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DockerArchiveError.badManifest(.text("docker.archive.error.manifest.not.object"))
        }
        if let children = object["manifests"] as? [[String: Any]], !children.isEmpty {
            let digest = children.compactMap { $0["digest"] as? String }
                .first { !$0.isEmpty }
            guard let digest else {
                throw DockerArchiveError.badManifest(.text("docker.archive.error.manifest.no.digest"))
            }
            return try parse(manifest: try readBlob(layout: layout, digest: digest), reference: reference, layout: layout)
        }
        guard let config = object["config"] as? [String: Any],
              let configDigest = config["digest"] as? String, !configDigest.isEmpty else {
            throw DockerArchiveError.badManifest(.text("docker.archive.error.manifest.no.config"))
        }
        guard let layers = object["layers"] as? [[String: Any]] else {
            throw DockerArchiveError.badManifest(.text("docker.archive.error.manifest.no.layers"))
        }
        let digests = layers.compactMap { $0["digest"] as? String }
        guard digests.count == layers.count else {
            throw DockerArchiveError.badManifest(.text("docker.archive.error.manifest.layer.no.digest"))
        }
        return (configDigest, digests)
    }

    /// Путь внутри архива: `<hex digest>/<имя>`. Имя файла — hex, поэтому
    /// каталог можно брать прямо из digest, не заглядывая в блоб.
    static func entryPath(_ digest: String, name: String) -> String {
        let hex = ImageLayout.hex(from: digest) ?? digest
        return "\(hex)/\(name)"
    }

    /// Тег в JSON. Обратных слэшей в ссылках не бывает, но кавычка в
    /// пользовательском реестре — испортила бы весь manifest.json.
    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

/// Минимальный писатель tar (ustar) для docker-archive.
///
/// Полноценный tar здесь не нужен: только файлы `0644`, без ссылок, каталогов и
/// длинных имён (самое длинное — 74 символа `<hex>/layer.tar`). Поэтому свои
/// 512-байтные заголовки, а не зависимость.
struct TarWriter {
    private let handle: FileHandle
    private var closed = false

    init(url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw DockerArchiveError.io(LocalizedMessage(
                "docker.archive.error.io.create",
                .text(url.lastPathComponent)
            ))
        }
        handle = try FileHandle(forWritingTo: url)
    }

    mutating func append(path: String, data: Data) throws {
        try writeHeader(path: path, size: UInt64(data.count))
        try handle.write(contentsOf: data)
        try writePadding(byteCount: data.count)
    }

    /// Кладёт в архив файл целиком, читая его кусками: слой в сотни мегабайт
    /// не должен оказаться в памяти.
    mutating func append(path: String, contentsOf url: URL) throws {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw DockerArchiveError.io(LocalizedMessage(
                "docker.archive.error.io.size",
                .text(url.lastPathComponent)
            ))
        }
        try writeHeader(path: path, size: UInt64(size))
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
        }
        try writePadding(byteCount: size)
    }

    /// Два пустых блока в конце — признак конца архива.
    mutating func finish() throws {
        guard !closed else { return }
        closed = true
        try handle.write(contentsOf: Data(count: 1024))
        try handle.close()
    }

    private mutating func writePadding(byteCount: Int) throws {
        let remainder = byteCount % 512
        guard remainder != 0 else { return }
        try handle.write(contentsOf: Data(count: 512 - remainder))
    }

    private mutating func writeHeader(path: String, size: UInt64) throws {
        var header = [UInt8](repeating: 0, count: 512)
        write(String(path.prefix(100)), into: &header, at: 0, length: 100)
        write("0000644", into: &header, at: 100, length: 8)          // mode
        write("0000000", into: &header, at: 108, length: 8)          // uid
        write("0000000", into: &header, at: 116, length: 8)          // gid
        write(String(format: "%011o", size), into: &header, at: 124, length: 12)
        write("00000000000", into: &header, at: 136, length: 12)     // mtime = 0
        // Контрольная сумма считается при восьми пробелах вместо цифр.
        for index in 148..<156 { header[index] = 0x20 }
        header[156] = UInt8(ascii: "0")                              // обычный файл
        write("ustar", into: &header, at: 257, length: 5)
        write("00", into: &header, at: 263, length: 2)               // версия
        let checksum = header.reduce(0) { $0 + Int($1) }
        let text = String(format: "%06o", checksum) + "\0 "
        for (offset, byte) in Array(text.utf8).enumerated() where offset < 8 {
            header[148 + offset] = byte
        }
        try handle.write(contentsOf: header)
    }

    private func write(_ text: String, into header: inout [UInt8], at offset: Int, length: Int) {
        let bytes = Array(text.utf8)
        for index in 0..<min(bytes.count, length) {
            header[offset + index] = bytes[index]
        }
    }
}
