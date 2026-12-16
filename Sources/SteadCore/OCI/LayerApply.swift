// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import CZlib
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Замечание при распаковке слоя: опасный путь, неподдерживаемая запись или
/// xattr, который файловая система не приняла. Слой при этом не роняется:
/// опасная запись пропускается, остальное распаковывается.
public struct LayerApplyWarning: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case unsafePath
        case symlinkEscape
        case unsupportedEntry
        case missingHardlinkTarget
        case linkFailed
        case writeFailed
        case xattrFailed
        case ownershipNotApplied
        case timestampFailed
    }

    public var kind: Kind
    public var path: String
    public var detail: String

    public init(kind: Kind, path: String, detail: String = "") {
        self.kind = kind
        self.path = path
        self.detail = detail
    }
}

/// Итог применения одного OCI-слоя к корню снапшота.
public struct LayerApplyReport: Equatable, Sendable {
    public var appliedEntries: Int = 0
    public var removedEntries: Int = 0
    public var ignoredEntries: Int = 0
    public var xattrsApplied: Int = 0
    public var warnings: [LayerApplyWarning] = []

    public init() {}
}

public enum LayerApplyError: Error, Equatable, LocalizedError, Sendable {
    case unreadableFile(String)
    case unsupportedCompression(String)
    case malformedArchive(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let path):
            return "не удалось прочитать слой: \(path)"
        case .unsupportedCompression(let name):
            return "сжатие слоя не поддерживается: \(name)"
        case .malformedArchive(let reason):
            return "битый tar-архив слоя: \(reason)"
        }
    }
}

public enum LayerCompression: String, Sendable {
    case auto
    case none
    case gzip
    case zstd
}

/// Как обходиться с whiteout-записями слоя: `flatten` — удалять запись
/// нижнего слоя (результат наложения в одном дереве), `native` — оставлять
/// маркеры overlayfs (char-устройство 0:0 и `trusted.overlay.opaque=y`).
public enum LayerWhiteoutMode: String, Sendable {
    case flatten
    case native
}

/// Применение OCI-слоя к обычному каталогу-корню снапшота по правилам
/// containerd/overlayfs.
///
/// Слои исторически живут в overlayfs как отдельные каталоги, но итоговое
/// дерево контейнера — это «верхний слой поверх нижнего». Здесь повторяется
/// именно результат наложения: одинаковые пути перекрываются, белые списки
/// удаляют записи нижнего слоя, opaque-каталог очищает его содержимое.
///
/// Распаковщик не полагается на host-пути и симлинки: путь каждого элемента
/// нормализуется и разрешается внутри `root` вручную (абсолютные цели симлинков
/// считаются от корня снапшота, как в контейнере). Выход за корень через `..`
/// или симлинк пропускается и попадает в `warnings`.
public struct LayerApplier: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Применить слой из файла (tar, `.tar.gz`/`.tgz`). Формат определяется по
    /// magic-байтам, если `compression == .auto`.
    @discardableResult
    public func apply(layerAt url: URL, compression: LayerCompression = .auto) throws -> LayerApplyReport {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw LayerApplyError.unreadableFile(url.path)
        }
        return try apply(data: data, compression: compression)
    }

    /// Применить слой из памяти.
    @discardableResult
    public func apply(data: Data, compression: LayerCompression = .auto) throws -> LayerApplyReport {
        var bytes = [UInt8](data)
        bytes = try Self.decompress(bytes, compression: compression)
        let entries = try TarParser.parse(bytes)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let applier = Extraction(rootPath: root.standardizedFileURL.path, bytes: bytes)
        return try applier.apply(entries)
    }

    static func decompress(_ bytes: [UInt8], compression: LayerCompression) throws -> [UInt8] {
        switch compression {
        case .none:
            return bytes
        case .gzip:
            guard GzipDecoder.looksLikeGzip(bytes) else {
                throw LayerApplyError.malformedArchive("нет заголовка gzip")
            }
            return try GzipDecoder.decompress(bytes)
        case .zstd:
            throw LayerApplyError.unsupportedCompression("zstd")
        case .auto:
            if GzipDecoder.looksLikeGzip(bytes) {
                return try GzipDecoder.decompress(bytes)
            }
            if GzipDecoder.looksLikeZstd(bytes) {
                throw LayerApplyError.unsupportedCompression("zstd")
            }
            return bytes
        }
    }
}

// MARK: - Tar

enum TarEntryKind: Equatable {
    case file
    case directory
    case symlink
    case hardlink
    case other
}

struct TarEntry {
    var path: String
    var kind: TarEntryKind
    var mode: Int
    var uid: Int
    var gid: Int
    var mtime: Double
    var linkname: String
    var xattrs: [String: Data]
    var payload: Range<Int>
}

enum TarParser {
    static func parse(_ bytes: [UInt8]) throws -> [TarEntry] {
        var entries: [TarEntry] = []
        var offset = 0
        var globalPax: [String: Data] = [:]
        var nextPax: [String: Data] = [:]
        var nextLongName: String?
        var nextLongLink: String?

        while offset + 512 <= bytes.count {
            let headerStart = offset
            var allZero = true
            for i in 0..<512 where bytes[headerStart + i] != 0 {
                allZero = false
                break
            }
            if allZero { break }

            let header = Array(bytes[headerStart..<(headerStart + 512)])
            guard let storedChecksum = number(header, 148, 8) else {
                throw LayerApplyError.malformedArchive("нет контрольной суммы заголовка")
            }
            var sum = 0
            for i in 0..<512 {
                sum += (148..<156).contains(i) ? 32 : Int(header[i])
            }
            guard storedChecksum == sum else {
                throw LayerApplyError.malformedArchive("не сходится контрольная сумма заголовка")
            }

            let typeflag = header[156]
            let headerSize = number(header, 124, 12) ?? 0
            var headerName = string(header, 0, 100)
            if let prefix = optionalString(header, 345, 155), !prefix.isEmpty {
                headerName = prefix + "/" + headerName
            }
            let headerLink = string(header, 157, 100)
            let mode = number(header, 100, 8) ?? 0
            var uid = number(header, 108, 8) ?? 0
            var gid = number(header, 116, 8) ?? 0
            let headerMtime = number(header, 136, 12) ?? 0
            var mtime = Double(headerMtime)
            var linkname = headerLink
            var size = headerSize

            let pax = globalPax.merging(nextPax) { _, new in new }
            var xattrs: [String: Data] = [:]
            for (key, value) in pax {
                if key == "path" {
                    headerName = String(decoding: value, as: UTF8.self)
                } else if key == "linkpath" {
                    linkname = String(decoding: value, as: UTF8.self)
                } else if key == "size", let text = String(data: value, encoding: .utf8), let parsed = Int(text) {
                    size = parsed
                } else if key == "uid", let text = String(data: value, encoding: .utf8), let parsed = Int(text) {
                    uid = parsed
                } else if key == "gid", let text = String(data: value, encoding: .utf8), let parsed = Int(text) {
                    gid = parsed
                } else if key == "mtime", let text = String(data: value, encoding: .utf8), let parsed = Double(text) {
                    mtime = parsed
                } else if key.hasPrefix("SCHILY.xattr.") {
                    xattrs[String(key.dropFirst("SCHILY.xattr.".count))] = value
                } else if key.hasPrefix("LIBARCHIVE.xattr.") {
                    let name = String(key.dropFirst("LIBARCHIVE.xattr.".count))
                    let text = String(decoding: value, as: UTF8.self)
                    if let decoded = Data(base64Encoded: text) {
                        xattrs[name] = decoded
                    } else {
                        xattrs[name] = value
                    }
                }
            }
            if let long = nextLongName {
                headerName = long
                nextLongName = nil
            }
            if let long = nextLongLink {
                linkname = long
                nextLongLink = nil
            }
            nextPax = [:]

            let dataStart = headerStart + 512
            let dataEnd = dataStart + size
            guard dataEnd <= bytes.count else {
                throw LayerApplyError.malformedArchive("обрезан заголовок или данные \(headerName)")
            }
            let payloadRange = dataStart..<dataEnd
            let padded = ((headerSize + 511) / 512) * 512
            offset = headerStart + 512 + padded

            switch typeflag {
            case 120: // 'x' per-file pax
                nextPax = parsePax(bytes[payloadRange])
                continue
            case 103: // 'g' global pax
                globalPax = parsePax(bytes[payloadRange])
                continue
            case 76: // 'L' GNU long name
                nextLongName = decodeLong(bytes[payloadRange])
                continue
            case 75: // 'K' GNU long link
                nextLongLink = decodeLong(bytes[payloadRange])
                continue
            default:
                break
            }

            let kind: TarEntryKind
            switch typeflag {
            case 0, 48, 55: // '\0', '0', '7'
                kind = headerName.hasSuffix("/") ? .directory : .file
            case 49: // '1'
                kind = .hardlink
            case 50: // '2'
                kind = .symlink
            case 53: // '5'
                kind = .directory
            case 51, 52, 54, 86, 68: // '3','4','6','V','D' — устройства, fifo, служебные
                kind = .other
            default:
                kind = .other
            }

            entries.append(TarEntry(
                path: headerName,
                kind: kind,
                mode: mode,
                uid: uid,
                gid: gid,
                mtime: mtime,
                linkname: linkname,
                xattrs: xattrs,
                payload: payloadRange
            ))
        }
        return entries
    }

    /// Разбор tar-заголовков из файла без чтения всего слоя в память:
    /// содержимое файлов не загружается, запоминаются только диапазоны
    /// `payload`, которые потом копируются в ext4 потоково.
    static func parse(fileAt url: URL, size: Int) throws -> [TarEntry] {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw LayerApplyError.unreadableFile(url.path)
        }
        defer { try? handle.close() }
        // `size` ниже: и размер файла-слоя, и размер данных записи tar —
        // поэтому полный размер держим отдельным именем.
        let totalSize = size

        func read(_ offset: Int, _ count: Int) throws -> [UInt8] {
            guard offset >= 0, count >= 0, offset <= totalSize, offset + count <= totalSize else {
                throw LayerApplyError.malformedArchive("чтение за пределами слоя")
            }
            do {
                try handle.seek(toOffset: UInt64(offset))
                let data = try handle.read(upToCount: count) ?? Data()
                guard data.count == count else {
                    throw LayerApplyError.malformedArchive("слой оборван")
                }
                return [UInt8](data)
            } catch let error as LayerApplyError {
                throw error
            } catch {
                throw LayerApplyError.unreadableFile(url.path)
            }
        }

        var entries: [TarEntry] = []
        var offset = 0
        var globalPax: [String: Data] = [:]
        var nextPax: [String: Data] = [:]
        var nextLongName: String?
        var nextLongLink: String?

        while offset + 512 <= totalSize {
            let headerStart = offset
            let header = try read(headerStart, 512)
            if header.allSatisfy({ $0 == 0 }) { break }
            guard let storedChecksum = number(header, 148, 8) else {
                throw LayerApplyError.malformedArchive("нет контрольной суммы заголовка")
            }
            var sum = 0
            for i in 0..<512 {
                sum += (148..<156).contains(i) ? 32 : Int(header[i])
            }
            guard storedChecksum == sum else {
                throw LayerApplyError.malformedArchive("не сходится контрольная сумма заголовка")
            }

            let typeflag = header[156]
            let headerSize = number(header, 124, 12) ?? 0
            var headerName = string(header, 0, 100)
            if let prefix = optionalString(header, 345, 155), !prefix.isEmpty {
                headerName = prefix + "/" + headerName
            }
            let headerLink = string(header, 157, 100)
            let mode = number(header, 100, 8) ?? 0
            var uid = number(header, 108, 8) ?? 0
            var gid = number(header, 116, 8) ?? 0
            let headerMtime = number(header, 136, 12) ?? 0
            var mtime = Double(headerMtime)
            var linkname = headerLink
            var size = headerSize

            let pax = globalPax.merging(nextPax) { _, new in new }
            var xattrs: [String: Data] = [:]
            for (key, value) in pax {
                if key == "path" {
                    headerName = String(decoding: value, as: UTF8.self)
                } else if key == "linkpath" {
                    linkname = String(decoding: value, as: UTF8.self)
                } else if key == "size", let text = String(data: value, encoding: .utf8), let parsed = Int(text) {
                    size = parsed
                } else if key == "uid", let text = String(data: value, encoding: .utf8), let parsed = Int(text) {
                    uid = parsed
                } else if key == "gid", let text = String(data: value, encoding: .utf8), let parsed = Int(text) {
                    gid = parsed
                } else if key == "mtime", let text = String(data: value, encoding: .utf8), let parsed = Double(text) {
                    mtime = parsed
                } else if key.hasPrefix("SCHILY.xattr.") {
                    xattrs[String(key.dropFirst("SCHILY.xattr.".count))] = value
                } else if key.hasPrefix("LIBARCHIVE.xattr.") {
                    let name = String(key.dropFirst("LIBARCHIVE.xattr.".count))
                    let text = String(decoding: value, as: UTF8.self)
                    if let decoded = Data(base64Encoded: text) {
                        xattrs[name] = decoded
                    } else {
                        xattrs[name] = value
                    }
                }
            }
            if let long = nextLongName {
                headerName = long
                nextLongName = nil
            }
            if let long = nextLongLink {
                linkname = long
                nextLongLink = nil
            }
            nextPax = [:]

            let dataStart = headerStart + 512
            let dataEnd = dataStart + size
            guard dataEnd <= totalSize else {
                throw LayerApplyError.malformedArchive("обрезан заголовок или данные \(headerName)")
            }
            let payloadRange = dataStart..<dataEnd
            let padded = ((headerSize + 511) / 512) * 512
            offset = headerStart + 512 + padded

            switch typeflag {
            case 120: // 'x' per-file pax
                guard size <= 16 << 20 else {
                    throw LayerApplyError.malformedArchive("слишком большой pax-заголовок")
                }
                nextPax = parsePax(try read(dataStart, size)[...])
                continue
            case 103: // 'g' global pax
                guard size <= 16 << 20 else {
                    throw LayerApplyError.malformedArchive("слишком большой global pax-заголовок")
                }
                globalPax = parsePax(try read(dataStart, size)[...])
                continue
            case 76: // 'L' GNU long name
                guard size <= 16 << 20 else {
                    throw LayerApplyError.malformedArchive("слишком длинное имя в tar")
                }
                nextLongName = decodeLong(try read(dataStart, size)[...])
                continue
            case 75: // 'K' GNU long link
                guard size <= 16 << 20 else {
                    throw LayerApplyError.malformedArchive("слишком длинная ссылка в tar")
                }
                nextLongLink = decodeLong(try read(dataStart, size)[...])
                continue
            default:
                break
            }

            let kind: TarEntryKind
            switch typeflag {
            case 0, 48, 55:
                kind = headerName.hasSuffix("/") ? .directory : .file
            case 49:
                kind = .hardlink
            case 50:
                kind = .symlink
            case 53:
                kind = .directory
            case 51, 52, 54, 86, 68:
                kind = .other
            default:
                kind = .other
            }

            entries.append(TarEntry(
                path: headerName,
                kind: kind,
                mode: mode,
                uid: uid,
                gid: gid,
                mtime: mtime,
                linkname: linkname,
                xattrs: xattrs,
                payload: payloadRange
            ))
        }
        return entries
    }

    private static func decodeLong(_ slice: ArraySlice<UInt8>) -> String {
        var bytes = Array(slice)
        while let last = bytes.last, last == 0 {
            bytes.removeLast()
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func parsePax(_ slice: ArraySlice<UInt8>) -> [String: Data] {
        var result: [String: Data] = [:]
        let bytes = Array(slice)
        var index = 0
        while index < bytes.count {
            var j = index
            while j < bytes.count, bytes[j] >= 48, bytes[j] <= 57 {
                j += 1
            }
            guard j < bytes.count, bytes[j] == 32, j > index,
                  let length = Int(String(decoding: bytes[index..<j], as: UTF8.self)),
                  length > 0 else { break }
            let recordEnd = min(index + length, bytes.count)
            let start = j + 1
            guard start < recordEnd else { break }
            var end = recordEnd
            if end > start, bytes[end - 1] == 10 { end -= 1 }
            if let eq = bytes[start..<end].firstIndex(of: 61) {
                let key = String(decoding: bytes[start..<eq], as: UTF8.self)
                let value = Data(bytes[(eq + 1)..<end])
                result[key] = value
            }
            index = recordEnd
        }
        return result
    }

    private static func string(_ bytes: [UInt8], _ start: Int, _ length: Int) -> String {
        var end = start
        let limit = min(start + length, bytes.count)
        while end < limit, bytes[end] != 0 {
            end += 1
        }
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    private static func optionalString(_ bytes: [UInt8], _ start: Int, _ length: Int) -> String? {
        let value = string(bytes, start, length)
        return value.isEmpty ? nil : value
    }

    private static func number(_ bytes: [UInt8], _ start: Int, _ length: Int) -> Int? {
        guard start < bytes.count else { return nil }
        if bytes[start] & 0x80 != 0 {
            var value = 0
            for i in (start + 1)..<min(start + length, bytes.count) {
                value = (value << 8) | Int(bytes[i])
            }
            return value
        }
        var text = ""
        for i in start..<min(start + length, bytes.count) {
            let c = bytes[i]
            if c >= 48, c <= 55 {
                text.append(Character(UnicodeScalar(c)))
            } else if c == 0 || c == 32 {
                if !text.isEmpty { break }
            } else {
                if text.isEmpty { continue }
                break
            }
        }
        if text.isEmpty { return nil }
        return Int(text, radix: 8)
    }
}

// MARK: - Extraction

private final class Extraction {
    enum FileKind {
        case missing
        case directory
        case symlink
        case file
        case other
    }

    private struct PendingDirectory {
        var components: [String]
        var hostPath: String
        var entry: TarEntry
    }

    let rootPath: String
    let bytes: [UInt8]
    var report = LayerApplyReport()
    var ownershipWarned = false
    private var pendingDirectories: [PendingDirectory] = []

    init(rootPath: String, bytes: [UInt8]) {
        self.rootPath = rootPath
        self.bytes = bytes
    }

    func apply(_ entries: [TarEntry]) throws -> LayerApplyReport {
        // Сначала белые списки: opaque и `.wh.<name>` удаляют записи нижнего
        // слоя, и только потом накатываются записи этого слоя.
        for entry in entries {
            guard entry.kind == .file || entry.kind == .other else { continue }
            guard let (dirRaw, base) = splitPath(entry.path) else { continue }
            if base == ".wh..wh..opq" {
                applyOpaque(directoryRawPath: dirRaw, original: entry.path)
            } else if base.hasPrefix(".wh..wh.") {
                continue
            } else if base.hasPrefix(".wh.") {
                applyWhiteout(directoryRawPath: dirRaw, marker: base, original: entry.path)
            }
        }

        for entry in entries {
            if let (_, base) = splitPath(entry.path), base.hasPrefix(".wh.") {
                continue
            }
            guard let components = normalize(entry.path) else {
                warn(.unsafePath, entry.path)
                continue
            }
            if components.isEmpty { continue }

            switch entry.kind {
            case .file:
                writeFile(entry, components: components)
            case .directory:
                applyDirectory(entry, components: components)
            case .symlink:
                applySymlink(entry, components: components)
            case .hardlink:
                applyHardlink(entry, components: components)
            case .other:
                report.ignoredEntries += 1
                warn(.unsupportedEntry, entry.path, "устройство/fifo/служебная запись пропущены")
            }
        }

        // Атрибуты каталогов — после всех детей: создание файлов меняет mtime
        // каталога, а режим 0555 должен примениться последним.
        for pending in pendingDirectories.sorted(by: { $0.components.count > $1.components.count }) {
            applyMetadata(
                entry: pending.entry,
                hostPath: pending.hostPath,
                isSymlink: false
            )
        }

        return report
    }

    // MARK: Paths

    private func warn(_ kind: LayerApplyWarning.Kind, _ path: String, _ detail: String = "") {
        report.warnings.append(LayerApplyWarning(kind: kind, path: path, detail: detail))
    }

    private func splitPath(_ raw: String) -> (dir: String, base: String)? {
        var value = raw
        while value.hasSuffix("/") { value.removeLast() }
        if value.isEmpty { return nil }
        if let slash = value.lastIndex(of: "/") {
            let dir = String(value[..<slash])
            let base = String(value[value.index(after: slash)...])
            return (dir, base)
        }
        return ("", value)
    }

    /// Нормализовать путь внутри корня. `nil` — абсолютный путь, `..` или NUL.
    private func normalize(_ raw: String) -> [String]? {
        if raw.utf8.contains(0) { return nil }
        if raw.hasPrefix("/") { return nil }
        var components: [String] = []
        for part in raw.split(separator: "/", omittingEmptySubsequences: true) {
            let piece = String(part)
            if piece == "." { continue }
            if piece == ".." { return nil }
            components.append(piece)
        }
        return components
    }

    private func hostPath(_ components: [String]) -> String {
        if components.isEmpty { return rootPath }
        return rootPath + "/" + components.joined(separator: "/")
    }

    /// Разрешить симлинки контейнера внутри корня: абсолютная цель считается
    /// от корня снапшота, `..` выше корня — выход за корень (`nil`).
    private func resolveInRoot(_ components: [String], followFinal: Bool) -> [String]? {
        var list = components
        var index = 0
        var stack: [String] = []
        var hops = 0
        while index < list.count {
            let component = list[index]
            index += 1
            if component == "." { continue }
            if component == ".." {
                if stack.isEmpty { return nil }
                stack.removeLast()
                continue
            }
            let isFinal = index == list.count
            if isFinal && !followFinal {
                stack.append(component)
                continue
            }
            let host = hostPath(stack + [component])
            if fileKind(host) == .symlink {
                hops += 1
                if hops > 40 { return nil }
                guard let target = readLink(host) else { return nil }
                var next: [String] = []
                if target.hasPrefix("/") {
                    stack.removeAll()
                }
                next.append(contentsOf: target.split(separator: "/", omittingEmptySubsequences: true).map(String.init))
                next.append(contentsOf: list[index...])
                list = next
                index = 0
            } else {
                stack.append(component)
            }
        }
        return stack
    }

    private func prepareParents(_ rawComponents: [String]) -> [String]? {
        guard let resolved = resolveInRoot(rawComponents, followFinal: true) else { return nil }
        var current: [String] = []
        for component in resolved {
            current.append(component)
            let host = hostPath(current)
            switch fileKind(host) {
            case .directory:
                continue
            case .missing:
                if mkdir(host, 0o755) != 0 && errno != EEXIST { return nil }
            case .file, .other, .symlink:
                try? FileManager.default.removeItem(atPath: host)
                if mkdir(host, 0o755) != 0 && errno != EEXIST { return nil }
            }
        }
        return resolved
    }

    private func destination(for rawComponents: [String], original: String) -> (components: [String], host: String)? {
        guard rawComponents.count >= 1 else { return nil }
        let parent = Array(rawComponents.dropLast())
        guard let resolvedParent = prepareParents(parent) else {
            warn(.symlinkEscape, original)
            return nil
        }
        let components = resolvedParent + [rawComponents.last!]
        return (components, hostPath(components))
    }

    // MARK: Whiteouts

    private func applyOpaque(directoryRawPath: String, original: String) {
        guard let dirComponents = normalize(directoryRawPath) else {
            warn(.unsafePath, original)
            return
        }
        guard let resolved = dirComponents.isEmpty ? [] : resolveInRoot(dirComponents, followFinal: true) else {
            warn(.symlinkEscape, original)
            return
        }
        let host = hostPath(resolved)
        guard fileKind(host) == .directory else { return }
        let children = (try? FileManager.default.contentsOfDirectory(atPath: host)) ?? []
        for child in children {
            let childPath = host + "/" + child
            if (try? FileManager.default.removeItem(atPath: childPath)) != nil {
                report.removedEntries += 1
            }
        }
    }

    private func applyWhiteout(directoryRawPath: String, marker: String, original: String) {
        let targetName = String(marker.dropFirst(".wh.".count))
        if targetName.isEmpty || targetName == "." || targetName == ".." {
            warn(.unsafePath, original)
            return
        }
        guard var components = normalize(directoryRawPath) else {
            warn(.unsafePath, original)
            return
        }
        guard let parent = components.isEmpty ? [] : resolveInRoot(components, followFinal: true) else {
            warn(.symlinkEscape, original)
            return
        }
        components = parent + [targetName]
        let host = hostPath(components)
        guard fileKind(host) != .missing else { return }
        if (try? FileManager.default.removeItem(atPath: host)) != nil {
            report.removedEntries += 1
        }
    }

    // MARK: Entry kinds

    private func writeFile(_ entry: TarEntry, components: [String]) {
        guard let (resolved, host) = destination(for: components, original: entry.path) else { return }
        _ = resolved
        removeExisting(host)
        let fd = open(host, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else {
            warn(.writeFailed, entry.path, "open: \(errno)")
            return
        }
        let payload = Array(bytes[entry.payload])
        var written = 0
        payload.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            while written < raw.count {
                let n = write(fd, base + written, raw.count - written)
                if n <= 0 { break }
                written += n
            }
        }
        close(fd)
        if written != payload.count {
            warn(.writeFailed, entry.path, "записано \(written) из \(payload.count)")
        }
        applyMetadata(entry: entry, hostPath: host, isSymlink: false)
        report.appliedEntries += 1
    }

    private func applyDirectory(_ entry: TarEntry, components: [String]) {
        guard let (resolved, host) = destination(for: components, original: entry.path) else { return }
        if fileKind(host) != .directory {
            removeExisting(host)
            if mkdir(host, 0o755) != 0 && errno != EEXIST {
                warn(.writeFailed, entry.path, "mkdir: \(errno)")
                return
            }
        }
        pendingDirectories.append(PendingDirectory(components: resolved, hostPath: host, entry: entry))
        report.appliedEntries += 1
    }

    private func applySymlink(_ entry: TarEntry, components: [String]) {
        guard let (_, host) = destination(for: components, original: entry.path) else { return }
        removeExisting(host)
        if symlink(entry.linkname, host) != 0 {
            warn(.writeFailed, entry.path, "symlink: \(errno)")
            return
        }
        applyMetadata(entry: entry, hostPath: host, isSymlink: true)
        report.appliedEntries += 1
    }

    private func applyHardlink(_ entry: TarEntry, components: [String]) {
        guard let targetComponents = normalize(entry.linkname) else {
            warn(.unsafePath, entry.path, "цель хардлинка: \(entry.linkname)")
            return
        }
        guard let resolvedTarget = resolveInRoot(targetComponents, followFinal: true) else {
            warn(.symlinkEscape, entry.path, "цель хардлинка: \(entry.linkname)")
            return
        }
        let targetHost = hostPath(resolvedTarget)
        let targetKind = fileKind(targetHost)
        guard targetKind != .missing, targetKind != .directory else {
            warn(.missingHardlinkTarget, entry.path, "нет цели \(entry.linkname)")
            return
        }
        guard let (_, host) = destination(for: components, original: entry.path) else { return }
        removeExisting(host)
        if link(targetHost, host) != 0 {
            warn(.linkFailed, entry.path, "link: \(errno)")
            return
        }
        report.appliedEntries += 1
    }

    // MARK: Metadata

    private func applyMetadata(entry: TarEntry, hostPath: String, isSymlink: Bool) {
        if lchown(hostPath, uid_t(entry.uid), gid_t(entry.gid)) != 0, !ownershipWarned {
            ownershipWarned = true
            warn(.ownershipNotApplied, entry.path, "lchown \(entry.uid):\(entry.gid): \(errno)")
        }
        for (name, value) in entry.xattrs.sorted(by: { $0.key < $1.key }) {
            if setXattr(hostPath, name: name, value: value) {
                report.xattrsApplied += 1
            } else {
                warn(.xattrFailed, entry.path, "\(name): \(errno)")
            }
        }
        if !setMtime(hostPath, seconds: entry.mtime) {
            warn(.timestampFailed, entry.path, "utimensat: \(errno)")
        }
        if !isSymlink {
            let permissions = mode_t(entry.mode) & 0o7777
            if chmod(hostPath, permissions) != 0 {
                warn(.writeFailed, entry.path, "chmod: \(errno)")
            }
        }
    }

    private func removeExisting(_ host: String) {
        if fileKind(host) != .missing {
            try? FileManager.default.removeItem(atPath: host)
        }
    }

    private func setXattr(_ path: String, name: String, value: Data) -> Bool {
        #if canImport(Darwin)
        return value.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let base = raw.bindMemory(to: UInt8.self).baseAddress
            return setxattr(path, name, base, value.count, 0, XATTR_NOFOLLOW) == 0
        }
        #else
        return value.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let base = raw.bindMemory(to: UInt8.self).baseAddress
            return path.withCString { cPath in
                name.withCString { cName in
                    steadLsetxattr(cPath, cName, base, value.count, 0) == 0
                }
            }
        }
        #endif
    }

    private func setMtime(_ path: String, seconds: Double) -> Bool {
        let whole = seconds.rounded(.down)
        var sec = Int(whole)
        var nsec = Int(((seconds - whole) * 1_000_000_000).rounded())
        if nsec >= 1_000_000_000 {
            sec += 1
            nsec -= 1_000_000_000
        }
        if nsec < 0 { nsec = 0 }
        var times = [
            timespec(tv_sec: sec, tv_nsec: nsec),
            timespec(tv_sec: sec, tv_nsec: nsec)
        ]
        return utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW) == 0
    }

    // MARK: C helpers

    private func fileKind(_ path: String) -> FileKind {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .missing }
        let kind = info.st_mode & mode_t(S_IFMT)
        if kind == mode_t(S_IFDIR) { return .directory }
        if kind == mode_t(S_IFLNK) { return .symlink }
        if kind == mode_t(S_IFREG) { return .file }
        return .other
    }

    private func readLink(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: 1024)
        let count = readlink(path, &buffer, buffer.count - 1)
        guard count > 0 else { return nil }
        let bytes = buffer[0..<count].map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

// MARK: - Gzip / DEFLATE (через zlib)

#if !canImport(Darwin)
// Swift-модуль Glibc на Linux не экспортирует lsetxattr, хотя символ есть в
// libc; без него xattr на симлинке пошёл бы по цели (небезопасно).
@_silgen_name("lsetxattr")
private func steadLsetxattr(
    _ path: UnsafePointer<CChar>,
    _ name: UnsafePointer<CChar>,
    _ value: UnsafeRawPointer?,
    _ size: Int,
    _ flags: Int32
) -> Int32
#endif

/// Разбор gzip-слоя. Раньше DEFLATE разбирался чистым Swift, но на
/// реальном образе в несколько МиБ он шёл секундами (а на iPhone — десятками);
/// zlib уже линкуется в приложение (Zlib.swift, диски гостя), поэтому слой
/// распаковывается штатным быстрым inflate. zstd по-прежнему честно
/// отклоняется: его в приложении нет.
enum GzipDecoder {
    static func looksLikeGzip(_ bytes: [UInt8]) -> Bool {
        bytes.count >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B
    }

    static func looksLikeZstd(_ bytes: [UInt8]) -> Bool {
        bytes.count >= 4 && bytes[0] == 0x28 && bytes[1] == 0xB5 && bytes[2] == 0x2F && bytes[3] == 0xFD
    }

    static func decompress(_ input: [UInt8]) throws -> [UInt8] {
        guard looksLikeGzip(input) else {
            throw LayerApplyError.malformedArchive("нет заголовка gzip")
        }
        var result: [UInt8] = []
        var remaining = input
        while !remaining.isEmpty {
            if remaining.allSatisfy({ $0 == 0 }) { break }
            guard looksLikeGzip(remaining) else {
                throw LayerApplyError.malformedArchive("не gzip-поток")
            }
            let consumed = try inflateMember(remaining, into: &result)
            if consumed >= remaining.count { break }
            remaining = Array(remaining[consumed...])
        }
        return result
    }

    /// Распаковывает один gzip-поток (zlib сам проверяет CRC32 и размер) и
    /// возвращает число байт входа, которое он занял.
    private static func inflateMember(_ input: [UInt8], into result: inout [UInt8]) throws -> Int {
        var stream = z_stream()
        let initRC = inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initRC == Z_OK else {
            throw LayerApplyError.malformedArchive("gzip: zlib не инициализируется (\(initRC))")
        }
        defer { inflateEnd(&stream) }

        let chunkSize = 1 << 20
        var output = [UInt8](repeating: 0, count: chunkSize)
        var consumed = 0
        try input.withUnsafeBufferPointer { inputBuffer in
            guard let inBase = inputBuffer.baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: inBase)
            stream.avail_in = uInt(inputBuffer.count)
            while true {
                let rc: Int32 = output.withUnsafeMutableBufferPointer { outBuffer in
                    stream.next_out = outBuffer.baseAddress
                    stream.avail_out = uInt(outBuffer.count)
                    let code = inflate(&stream, Z_NO_FLUSH)
                    let produced = outBuffer.count - Int(stream.avail_out)
                    if produced > 0 {
                        result.append(contentsOf: outBuffer[0..<produced])
                    }
                    return code
                }
                switch rc {
                case Z_OK:
                    continue
                case Z_BUF_ERROR:
                    throw LayerApplyError.malformedArchive("gzip: поток оборван")
                case Z_STREAM_END:
                    consumed = inputBuffer.count - Int(stream.avail_in)
                    return
                default:
                    throw LayerApplyError.malformedArchive("gzip: ошибка распаковки (\(rc))")
                }
            }
        }
        return consumed
    }
}

enum Inflater {
    struct Huffman {
        var count = [Int](repeating: 0, count: 16)
        var symbol: [Int] = []

        init(lengths: [Int]) throws {
            for length in lengths {
                guard length >= 0, length <= 15 else {
                    throw LayerApplyError.malformedArchive("длина кода Huffman > 15")
                }
                count[length] += 1
            }
            var offsets = [Int](repeating: 0, count: 16)
            for length in 1..<15 {
                offsets[length + 1] = offsets[length] + count[length]
            }
            symbol = [Int](repeating: 0, count: lengths.count)
            for (value, length) in lengths.enumerated() where length != 0 {
                symbol[offsets[length]] = value
                offsets[length] += 1
            }
        }
    }

    struct BitReader {
        let bytes: [UInt8]
        var bytePos: Int
        var bitBuf: UInt32 = 0
        var bitCount: Int = 0

        init(bytes: [UInt8], start: Int) {
            self.bytes = bytes
            self.bytePos = start
        }

        mutating func ensure(_ count: Int) -> Bool {
            while bitCount < count {
                guard bytePos < bytes.count else { return false }
                bitBuf |= UInt32(bytes[bytePos]) << UInt32(bitCount)
                bytePos += 1
                bitCount += 8
            }
            return true
        }

        mutating func readBits(_ count: Int) throws -> Int {
            if count == 0 { return 0 }
            guard ensure(count) else {
                throw LayerApplyError.malformedArchive("конец потока DEFLATE")
            }
            let mask: UInt32 = count == 32 ? UInt32.max : (UInt32(1) << UInt32(count)) - 1
            let value = Int(bitBuf & mask)
            bitBuf >>= UInt32(count)
            bitCount -= count
            return value
        }

        mutating func alignToByte() {
            let absoluteBit = bytePos * 8 - bitCount
            let next = ((absoluteBit + 7) / 8) * 8
            bytePos = next / 8
            bitBuf = 0
            bitCount = 0
        }
    }

    static func inflate(_ reader: inout BitReader, into output: inout [UInt8]) throws {
        let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
        let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
        let distanceBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
        let distanceExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]

        var isFinal = false
        while !isFinal {
            isFinal = try reader.readBits(1) == 1
            let type = try reader.readBits(2)
            switch type {
            case 0:
                reader.alignToByte()
                guard reader.bytePos + 4 <= reader.bytes.count else {
                    throw LayerApplyError.malformedArchive("нет заголовка stored-блока")
                }
                let length = Int(reader.bytes[reader.bytePos]) | (Int(reader.bytes[reader.bytePos + 1]) << 8)
                let complement = Int(reader.bytes[reader.bytePos + 2]) | (Int(reader.bytes[reader.bytePos + 3]) << 8)
                reader.bytePos += 4
                guard (length ^ complement) == 0xFFFF else {
                    throw LayerApplyError.malformedArchive("stored-блок: LEN/NLEN")
                }
                guard reader.bytePos + length <= reader.bytes.count else {
                    throw LayerApplyError.malformedArchive("stored-блок обрезан")
                }
                output.append(contentsOf: reader.bytes[reader.bytePos..<(reader.bytePos + length)])
                reader.bytePos += length

            case 1:
                var literalLengths = [Int](repeating: 0, count: 288)
                for i in 0..<144 { literalLengths[i] = 8 }
                for i in 144..<256 { literalLengths[i] = 9 }
                for i in 256..<280 { literalLengths[i] = 7 }
                for i in 280..<288 { literalLengths[i] = 8 }
                let distanceLengths = [Int](repeating: 5, count: 32)
                let literal = try Huffman(lengths: literalLengths)
                let distance = try Huffman(lengths: distanceLengths)
                try decodeBlock(
                    &reader,
                    into: &output,
                    literal: literal,
                    distance: distance,
                    lengthBase: lengthBase,
                    lengthExtra: lengthExtra,
                    distanceBase: distanceBase,
                    distanceExtra: distanceExtra
                )

            case 2:
                let hlit = try reader.readBits(5) + 257
                let hdist = try reader.readBits(5) + 1
                let hclen = try reader.readBits(4) + 4
                guard hlit <= 286, hdist <= 32 else {
                    throw LayerApplyError.malformedArchive("слишком много кодов в dynamic-блоке")
                }
                let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
                var codeLengths = [Int](repeating: 0, count: 19)
                for i in 0..<hclen {
                    codeLengths[order[i]] = try reader.readBits(3)
                }
                let codeHuffman = try Huffman(lengths: codeLengths)
                var lengths: [Int] = []
                lengths.reserveCapacity(hlit + hdist)
                while lengths.count < hlit + hdist {
                    let symbol = try decodeSymbol(&reader, codeHuffman)
                    switch symbol {
                    case 0...15:
                        lengths.append(symbol)
                    case 16:
                        guard let previous = lengths.last else {
                            throw LayerApplyError.malformedArchive("повтор без предыдущего кода")
                        }
                        let repeatCount = try reader.readBits(2) + 3
                        lengths.append(contentsOf: [Int](repeating: previous, count: repeatCount))
                    case 17:
                        let repeatCount = try reader.readBits(3) + 3
                        lengths.append(contentsOf: [Int](repeating: 0, count: repeatCount))
                    case 18:
                        let repeatCount = try reader.readBits(7) + 11
                        lengths.append(contentsOf: [Int](repeating: 0, count: repeatCount))
                    default:
                        throw LayerApplyError.malformedArchive("битые длины кодов")
                    }
                    guard lengths.count <= hlit + hdist else {
                        throw LayerApplyError.malformedArchive("длины кодов вылезли за предел")
                    }
                }
                let literalLengths = Array(lengths[0..<hlit])
                let distanceLengths = Array(lengths[hlit..<(hlit + hdist)])
                guard literalLengths[256] != 0 else {
                    throw LayerApplyError.malformedArchive("нет кода конца блока")
                }
                let literal = try Huffman(lengths: literalLengths)
                let distance = try Huffman(lengths: distanceLengths)
                try decodeBlock(
                    &reader,
                    into: &output,
                    literal: literal,
                    distance: distance,
                    lengthBase: lengthBase,
                    lengthExtra: lengthExtra,
                    distanceBase: distanceBase,
                    distanceExtra: distanceExtra
                )

            default:
                throw LayerApplyError.malformedArchive("неизвестный тип блока DEFLATE")
            }
        }
    }

    private static func decodeBlock(
        _ reader: inout BitReader,
        into output: inout [UInt8],
        literal: Huffman,
        distance: Huffman,
        lengthBase: [Int],
        lengthExtra: [Int],
        distanceBase: [Int],
        distanceExtra: [Int]
    ) throws {
        while true {
            let symbol = try decodeSymbol(&reader, literal)
            if symbol < 256 {
                output.append(UInt8(symbol))
            } else if symbol == 256 {
                return
            } else if symbol <= 285 {
                let index = symbol - 257
                let length = lengthBase[index] + (try reader.readBits(lengthExtra[index]))
                let distanceSymbol = try decodeSymbol(&reader, distance)
                guard distanceSymbol < 30 else {
                    throw LayerApplyError.malformedArchive("недопустимый код расстояния")
                }
                let value = distanceBase[distanceSymbol] + (try reader.readBits(distanceExtra[distanceSymbol]))
                guard value > 0, value <= output.count else {
                    throw LayerApplyError.malformedArchive("расстояние за началом вывода")
                }
                for _ in 0..<length {
                    output.append(output[output.count - value])
                }
            } else {
                throw LayerApplyError.malformedArchive("недопустимый символ длины")
            }
        }
    }

    private static func decodeSymbol(_ reader: inout BitReader, _ table: Huffman) throws -> Int {
        var code = 0
        var first = 0
        var index = 0
        for length in 1...15 {
            let bit = try reader.readBits(1)
            code |= bit
            let count = table.count[length]
            if code - first < count {
                let symbolIndex = index + (code - first)
                guard symbolIndex < table.symbol.count else {
                    throw LayerApplyError.malformedArchive("битый код Huffman")
                }
                return table.symbol[symbolIndex]
            }
            index += count
            first = (first + count) << 1
            code <<= 1
        }
        throw LayerApplyError.malformedArchive("код Huffman длиннее 15 бит")
    }
}
