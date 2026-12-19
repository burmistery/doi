import Foundation
import Ext4Kit
import DockerAPIKit

/// Ошибка управления томами на `data.img` силами iPhone (без запущенного Docker).
public enum LocalVolumeError: Error, LocalizedError, CustomStringConvertible, Equatable {
    case invalidName(String)
    case notFound(String)
    case conflict(String)
    case invalidPath(String)
    case tooLarge(String)
    case unavailable(String)
    case io(String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .invalidName(let name): return "недопустимое имя тома «\(name)»"
        case .notFound(let message): return message
        case .conflict(let message): return message
        case .invalidPath(let message): return message
        case .tooLarge(let message): return message
        case .unavailable(let message): return message
        case .io(let message): return "тома на диске iPhone: \(message)"
        }
    }
}

/// Тома приложений прямо в `data.img` (`/var/lib/stead/volumes` и
/// `/var/lib/stead/volume-meta`), пока ВМ выключена. Формат совпадает с
/// `guest/agent/volumes.go`: тот же каталог тома, метаданные в JSON и правила
/// имён/путей, поэтому после включения ВМ Docker видит те же тома.
public final class LocalVolumeStore: @unchecked Sendable {
    public static let stateRoot = "/var/lib/stead"
    public static let volumesRoot = stateRoot + "/volumes"
    public static let metaRoot = stateRoot + "/volume-meta"
    public static let maxFileBytes: Int64 = 64 << 20

    private let disk: URL

    public init(disk: URL) {
        self.disk = disk
    }

    // MARK: - Тома

    public func listVolumes(refCounts: [String: Int] = [:]) throws -> [DockerVolume] {
        let volume = try open()
        defer { try? volume.unmount() }
        guard volume.exists(Self.volumesRoot), volume.isDirectory(Self.volumesRoot) else {
            return []
        }
        let entries = try volume.listDirectory(Self.volumesRoot)
        var result: [DockerVolume] = []
        for entry in entries {
            guard !entry.name.hasPrefix("."), entry.isDirectory else { continue }
            guard Self.validVolumeName(entry.name) else { continue }
            let root = Self.volumesRoot + "/" + entry.name
            guard let stat = try? volume.stat(root), stat.isDirectory, !stat.isSymlink else { continue }
            let meta = readMeta(volume: volume, name: entry.name)
            let createdAt = meta.createdAt.isEmpty
                ? Self.isoString(unix: stat.mtime)
                : meta.createdAt
            result.append(DockerVolume(
                name: entry.name,
                driver: "local",
                mountpoint: root,
                createdAt: createdAt,
                labels: meta.labels,
                options: [:],
                scope: "local",
                usage: DockerVolume.UsageData(
                    sizeBytes: Self.directorySize(volume: volume, path: root),
                    refCount: refCounts[entry.name] ?? 0
                )
            ))
        }
        return result.sorted { $0.name < $1.name }
    }

    @discardableResult
    public func createVolume(
        name: String,
        labels: [String: String] = [:],
        refCounts: [String: Int] = [:]
    ) throws -> DockerVolume {
        guard Self.validVolumeName(name) else { throw LocalVolumeError.invalidName(name) }
        let volume = try open()
        defer { try? volume.unmount() }
        try volume.ensureDirectory(Self.volumesRoot)
        try volume.ensureDirectory(Self.metaRoot)
        let root = Self.volumesRoot + "/" + name
        let existed = volume.exists(root)
        if existed {
            guard let stat = try? volume.stat(root), stat.isDirectory, !stat.isSymlink else {
                throw LocalVolumeError.conflict("том «\(name)» повреждён")
            }
        } else {
            try volume.mkdir(root)
            try? volume.setMode(root, mode: 0o755)
        }
        var meta = readMeta(volume: volume, name: name)
        meta.name = name
        if meta.createdAt.isEmpty {
            meta.createdAt = Self.isoString(unix: UInt32(Date().timeIntervalSince1970))
        }
        if !labels.isEmpty || !existed {
            meta.labels = labels
        }
        try writeMeta(volume: volume, meta: meta)
        let stat = try volume.stat(root)
        return DockerVolume(
            name: name,
            driver: "local",
            mountpoint: root,
            createdAt: meta.createdAt,
            labels: meta.labels,
            options: [:],
            scope: "local",
            usage: DockerVolume.UsageData(
                sizeBytes: Self.directorySize(volume: volume, path: root),
                refCount: refCounts[name] ?? 0
            )
        )
    }

    public func removeVolume(name: String, force: Bool = false, refCounts: [String: Int] = [:]) throws {
        let volume = try open()
        defer { try? volume.unmount() }
        let root = Self.volumesRoot + "/" + name
        guard volume.exists(root) else { throw LocalVolumeError.notFound("том \(name) не найден") }
        let refs = refCounts[name] ?? 0
        if refs > 0 && !force {
            throw LocalVolumeError.conflict(
                "том \(name) используется контейнерами (\(refs)); передайте force для удаления"
            )
        }
        try Self.removeRecursive(volume: volume, path: root)
        let metaPath = Self.metaRoot + "/" + name + ".json"
        if volume.exists(metaPath) {
            try? volume.removeFile(metaPath)
        }
    }

    // MARK: - Файлы тома

    public func listFiles(volume name: String, path rawPath: String = "/") throws -> DockerVolumeListing {
        let volume = try open()
        defer { try? volume.unmount() }
        let root = try volumeRoot(volume: volume, name: name)
        let resolved = try resolve(volume: volume, root: root, rawPath: rawPath, allowMissing: false)
        let stat = try volume.stat(resolved.full)
        guard stat.isDirectory else {
            throw LocalVolumeError.invalidPath("\(resolved.display) не каталог")
        }
        let entries = try volume.listDirectory(resolved.full)
        var result: [DockerVolumeFileEntry] = []
        for entry in entries {
            let full = resolved.full == "/" ? "/" + entry.name : resolved.full + "/" + entry.name
            let display = resolved.display == "/" ? "/" + entry.name : resolved.display + "/" + entry.name
            if let item = try? Self.entryInfo(volume: volume, full: full, display: display, name: entry.name) {
                result.append(item)
            }
        }
        result.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name < rhs.name
        }
        return DockerVolumeListing(
            volume: name,
            path: resolved.display,
            entries: result,
            sizeBytes: Self.directorySize(volume: volume, path: root)
        )
    }

    public func statFile(volume name: String, path rawPath: String) throws -> DockerVolumeFileEntry {
        let volume = try open()
        defer { try? volume.unmount() }
        let root = try volumeRoot(volume: volume, name: name)
        let resolved = try resolve(volume: volume, root: root, rawPath: rawPath, allowMissing: false)
        if resolved.display == "/" {
            return try Self.entryInfo(volume: volume, full: root, display: "/", name: "")
        }
        return try Self.entryInfo(
            volume: volume,
            full: resolved.full,
            display: resolved.display,
            name: resolved.display.split(separator: "/").last.map(String.init) ?? ""
        )
    }

    public func readFile(volume name: String, path rawPath: String) throws -> Data {
        let volume = try open()
        defer { try? volume.unmount() }
        let root = try volumeRoot(volume: volume, name: name)
        let resolved = try resolve(volume: volume, root: root, rawPath: rawPath, allowMissing: false)
        guard resolved.display != "/" else {
            throw LocalVolumeError.invalidPath("нужно указать путь к файлу")
        }
        let stat = try volume.stat(resolved.full)
        if stat.isDirectory { throw LocalVolumeError.invalidPath("\(resolved.display) — каталог, а не файл") }
        guard stat.isRegular, !stat.isSymlink else {
            throw LocalVolumeError.invalidPath("поддерживаются только обычные файлы")
        }
        if Int64(stat.size) > Self.maxFileBytes {
            throw LocalVolumeError.tooLarge(
                "файл \(resolved.display) больше \(Self.maxFileBytes >> 20) МиБ"
            )
        }
        return try volume.readFile(resolved.full)
    }

    @discardableResult
    public func writeFile(
        volume name: String,
        path rawPath: String,
        data: Data
    ) throws -> DockerVolumeWriteResult {
        guard Int64(data.count) <= Self.maxFileBytes else {
            throw LocalVolumeError.tooLarge(
                "файл больше \(Self.maxFileBytes >> 20) МиБ; уменьшите размер"
            )
        }
        let volume = try open()
        defer { try? volume.unmount() }
        let root = try volumeRoot(volume: volume, name: name)
        let resolved = try resolve(volume: volume, root: root, rawPath: rawPath, allowMissing: true)
        guard resolved.display != "/" else {
            throw LocalVolumeError.invalidPath("нельзя записать файл по пути корня тома")
        }
        var mode: UInt16 = 0o644
        if resolved.exists {
            let stat = try volume.stat(resolved.full)
            if stat.isDirectory { throw LocalVolumeError.conflict("\(resolved.display) — каталог") }
            guard stat.isRegular, !stat.isSymlink else {
                throw LocalVolumeError.invalidPath("поддерживаются только обычные файлы")
            }
            mode = stat.permissions
        }
        let parent = Self.parentPath(resolved.full)
        try volume.ensureDirectory(parent)
        let temp = parent + "/.stead-tmp-" + UUID().uuidString.lowercased()
        do {
            try volume.writeFile(temp, data: data)
            try? volume.setMode(temp, mode: Int(mode))
            try volume.rename(from: temp, to: resolved.full)
        } catch {
            try? volume.removeFile(temp)
            throw error
        }
        let stat = try volume.stat(resolved.full)
        return DockerVolumeWriteResult(
            path: resolved.display,
            sizeBytes: Int64(data.count),
            mode: Self.modeString(stat)
        )
    }

    public func createDirectory(volume name: String, path rawPath: String) throws {
        let volume = try open()
        defer { try? volume.unmount() }
        let root = try volumeRoot(volume: volume, name: name)
        let resolved = try resolve(volume: volume, root: root, rawPath: rawPath, allowMissing: true)
        if resolved.exists {
            let stat = try volume.stat(resolved.full)
            if !stat.isDirectory {
                throw LocalVolumeError.conflict("\(resolved.display) уже существует и не каталог")
            }
            return
        }
        try volume.ensureDirectory(resolved.full)
        try? volume.setMode(resolved.full, mode: 0o755)
    }

    public func deletePath(volume name: String, path rawPath: String, recursive: Bool) throws {
        let volume = try open()
        defer { try? volume.unmount() }
        let root = try volumeRoot(volume: volume, name: name)
        let resolved = try resolve(volume: volume, root: root, rawPath: rawPath, allowMissing: false)
        guard resolved.display != "/" else {
            throw LocalVolumeError.invalidPath("нельзя удалить корень тома")
        }
        let stat = try volume.stat(resolved.full)
        if stat.isDirectory {
            if recursive {
                try Self.removeRecursive(volume: volume, path: resolved.full)
            } else {
                let children = try volume.listDirectory(resolved.full)
                guard children.isEmpty else {
                    throw LocalVolumeError.conflict("каталог \(resolved.display) не пуст")
                }
                try volume.removeDirectory(resolved.full)
            }
        } else {
            try volume.removeFile(resolved.full)
        }
    }

    @discardableResult
    public func moveOrCopy(
        volume name: String,
        from rawFrom: String,
        to rawTo: String,
        move: Bool,
        overwrite: Bool
    ) throws -> DockerVolumeWriteResult {
        let volume = try open()
        defer { try? volume.unmount() }
        let root = try volumeRoot(volume: volume, name: name)
        let source = try resolve(volume: volume, root: root, rawPath: rawFrom, allowMissing: false)
        guard source.display != "/" else {
            throw LocalVolumeError.invalidPath("нельзя перемещать корень тома")
        }
        let destination = try resolve(volume: volume, root: root, rawPath: rawTo, allowMissing: true)
        guard destination.display != "/" else {
            throw LocalVolumeError.invalidPath("нужно указать путь назначения")
        }
        if destination.exists {
            guard overwrite else { throw LocalVolumeError.conflict("\(destination.display) уже существует") }
            try Self.removeRecursive(volume: volume, path: destination.full)
        }
        try volume.ensureDirectory(Self.parentPath(destination.full))
        if move {
            try volume.rename(from: source.full, to: destination.full)
        } else {
            try Self.copyRecursive(volume: volume, from: source.full, to: destination.full)
        }
        let stat = try volume.stat(destination.full)
        return DockerVolumeWriteResult(
            path: destination.display,
            sizeBytes: stat.isRegular ? Int64(stat.size) : 0,
            mode: Self.modeString(stat)
        )
    }

    // MARK: - Открытие и пути

    private func open() throws -> Ext4Volume {
        guard FileManager.default.fileExists(atPath: disk.path) else {
            throw LocalVolumeError.unavailable("диск данных ещё не создан")
        }
        do {
            return try Ext4Volume(path: disk.path)
        } catch {
            throw LocalVolumeError.io("\(error)")
        }
    }

    private func volumeRoot(volume: Ext4Volume, name: String) throws -> String {
        guard Self.validVolumeName(name) else { throw LocalVolumeError.invalidName(name) }
        let root = Self.volumesRoot + "/" + name
        guard volume.exists(root), let stat = try? volume.stat(root), stat.isDirectory, !stat.isSymlink else {
            throw LocalVolumeError.notFound("том \(name) не найден")
        }
        return root
    }

    private struct Resolved {
        let full: String
        let display: String
        let exists: Bool
    }

    private func resolve(
        volume: Ext4Volume,
        root: String,
        rawPath: String,
        allowMissing: Bool
    ) throws -> Resolved {
        let cleaned = try Self.cleanVolumePath(rawPath)
        if cleaned == "/" {
            return Resolved(full: root, display: "/", exists: true)
        }
        let components = cleaned.split(separator: "/").map(String.init)
        var full = root
        var exists = true
        for (index, component) in components.enumerated() {
            let next = full + "/" + component
            if exists, volume.exists(next) {
                let stat = try volume.stat(next)
                if stat.isSymlink {
                    throw LocalVolumeError.invalidPath(
                        "символические ссылки запрещены: /" + components[0...index].joined(separator: "/")
                    )
                }
                if index < components.count - 1 && !stat.isDirectory {
                    throw LocalVolumeError.invalidPath(
                        "/" + components[0...index].joined(separator: "/") + " не каталог"
                    )
                }
                full = next
            } else {
                exists = false
                guard allowMissing else {
                    throw LocalVolumeError.notFound("файл или каталог не найден")
                }
                full = next
            }
        }
        return Resolved(full: full, display: cleaned, exists: exists)
    }

    static func cleanVolumePath(_ raw: String) throws -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { text = "/" }
        if text.contains("\0") { throw LocalVolumeError.invalidPath("в пути есть NUL") }
        text = text.replacingOccurrences(of: "\\", with: "/")
        if !text.hasPrefix("/") { text = "/" + text }
        var parts: [String] = []
        for segment in text.split(separator: "/") {
            if segment == ".." { throw LocalVolumeError.invalidPath("путь выходит за пределы тома") }
            if segment == "." || segment.isEmpty { continue }
            parts.append(String(segment))
        }
        return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
    }

    private static func validVolumeName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 128 else { return false }
        for scalar in name.unicodeScalars {
            let value = scalar.value
            let letters = (value >= 97 && value <= 122) || (value >= 65 && value <= 90)
            let digits = value >= 48 && value <= 57
            if letters || digits || value == 45 || value == 95 || value == 46 { continue }
            return false
        }
        return true
    }

    private static func parentPath(_ path: String) -> String {
        guard let index = path.lastIndex(of: "/") else { return "/" }
        if index == path.startIndex { return "/" }
        return String(path[..<index])
    }

    private static func entryInfo(
        volume: Ext4Volume,
        full: String,
        display: String,
        name: String
    ) throws -> DockerVolumeFileEntry {
        let stat = try volume.stat(full)
        var symlink: String?
        if stat.isSymlink {
            symlink = try? volume.readLink(full)
        }
        return DockerVolumeFileEntry(
            name: name,
            path: display,
            isDirectory: stat.isDirectory,
            sizeBytes: stat.isRegular ? Int64(stat.size) : 0,
            mode: modeString(stat),
            modifiedAt: isoString(unix: stat.mtime),
            symlink: symlink
        )
    }

    private static func directorySize(volume: Ext4Volume, path: String) -> Int64 {
        guard let entries = try? volume.listDirectory(path) else { return 0 }
        var total: Int64 = 0
        for entry in entries {
            let child = path == "/" ? "/" + entry.name : path + "/" + entry.name
            guard let stat = try? volume.stat(child), !stat.isSymlink else { continue }
            if stat.isDirectory {
                total += directorySize(volume: volume, path: child)
            } else if stat.isRegular {
                total += Int64(stat.size)
            }
        }
        return total
    }

    private static func removeRecursive(volume: Ext4Volume, path: String) throws {
        guard volume.exists(path) else { return }
        let stat = try volume.stat(path)
        if stat.isDirectory && !stat.isSymlink {
            let children = try volume.listDirectory(path)
            for child in children {
                let childPath = path == "/" ? "/" + child.name : path + "/" + child.name
                try removeRecursive(volume: volume, path: childPath)
            }
            try volume.removeDirectory(path)
        } else {
            try volume.removeFile(path)
        }
    }

    private static func copyRecursive(volume: Ext4Volume, from source: String, to destination: String) throws {
        let stat = try volume.stat(source)
        if stat.isDirectory {
            try volume.ensureDirectory(destination)
            for child in try volume.listDirectory(source) {
                try copyRecursive(
                    volume: volume,
                    from: source + "/" + child.name,
                    to: destination + "/" + child.name
                )
            }
        } else if stat.isSymlink {
            let target = try volume.readLink(source)
            try volume.createSymlink(target: target, at: destination)
        } else {
            let data = try volume.readFile(source)
            try volume.writeFile(destination, data: data)
            try? volume.setMode(destination, mode: Int(stat.permissions))
        }
    }

    private static func modeString(_ stat: Ext4FileStat) -> String {
        let type: Character = stat.isDirectory ? "d" : (stat.isSymlink ? "l" : "-")
        var text = String(type)
        let permissions = stat.isSymlink ? 0o7777 : stat.permissions
        let flags = [(0o400, "r"), (0o200, "w"), (0o100, "x"), (0o040, "r"), (0o020, "w"), (0o010, "x"), (0o004, "r"), (0o002, "w"), (0o001, "x")]
        for (bit, symbol) in flags {
            text += (Int(permissions) & bit) != 0 ? symbol : "-"
        }
        return text
    }

    private static func isoString(unix: UInt32) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(unix))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    // MARK: - Метаданные тома

    private struct VolumeMeta: Codable {
        var name: String
        var createdAt: String
        var labels: [String: String]

        private enum CodingKeys: String, CodingKey {
            case name, createdAt, labels
        }

        init(name: String, createdAt: String, labels: [String: String]) {
            self.name = name
            self.createdAt = createdAt
            self.labels = labels
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
            createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
            labels = try container.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        }
    }

    private func readMeta(volume: Ext4Volume, name: String) -> VolumeMeta {
        let path = Self.metaRoot + "/" + name + ".json"
        guard let data = try? volume.readFile(path),
              let meta = try? JSONDecoder().decode(VolumeMeta.self, from: data) else {
            return VolumeMeta(name: name, createdAt: "", labels: [:])
        }
        var result = meta
        result.name = name
        return result
    }

    private func writeMeta(volume: Ext4Volume, meta: VolumeMeta) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(meta)
        try volume.ensureDirectory(Self.metaRoot)
        try volume.writeFile(Self.metaRoot + "/" + meta.name + ".json", data: data)
    }
}
