import Foundation
import CLEXT4

/// Ошибка работы с ext4-образом. Коды — положительные errno из lwext4.
public enum Ext4Error: Error, Equatable, CustomStringConvertible {
    case noEntry
    case exists
    case notDirectory
    case isDirectory
    case notEmpty
    case noSpace
    case invalidArgument
    case readOnly
    case unsupported
    case io
    case other(Int32)

    init(code: Int32) {
        switch code {
        case ENOENT: self = .noEntry
        case EEXIST: self = .exists
        case ENOTDIR: self = .notDirectory
        case EISDIR: self = .isDirectory
        case ENOTEMPTY: self = .notEmpty
        case ENOSPC: self = .noSpace
        case EINVAL: self = .invalidArgument
        case EROFS: self = .readOnly
        case ENOTSUP, ENOSYS: self = .unsupported
        case EIO: self = .io
        default: self = .other(code)
        }
    }

    public var description: String {
        switch self {
        case .noEntry: return "файл или каталог не найден"
        case .exists: return "уже существует"
        case .notDirectory: return "не каталог"
        case .isDirectory: return "это каталог"
        case .notEmpty: return "каталог не пуст"
        case .noSpace: return "нет места в образе"
        case .invalidArgument: return "недопустимый аргумент"
        case .readOnly: return "образ только для чтения"
        case .unsupported: return "операция не поддерживается"
        case .io: return "ошибка ввода-вывода"
        case .other(let code): return "ошибка ext4 (\(code))"
        }
    }
}

/// Запись каталога ext4.
public struct Ext4Entry: Equatable {
    public let name: String
    public let isDirectory: Bool

    public init(name: String, isDirectory: Bool) {
        self.name = name
        self.isDirectory = isDirectory
    }
}

/// rw-объём ext4-образа (спайк).
///
/// lwext4 хранит блок-устройство и точку монтирования в статических
/// переменных, поэтому одновременно открыт только один том. Все вызовы
/// сериализуются общим замком.
public final class Ext4Volume {
    private static let lock = NSLock()
    private static let mountPoint = "/"
    private static let deviceName = "steadimg"
    // Доступ защищён Self.lock.
    nonisolated(unsafe) private static var active = false

    private let path: String
    private var mounted = false
    private var journalStarted = false

    /// Открывает образ и монтирует его rw.
    /// - Parameters:
    ///   - path: путь к файлу образа.
    ///   - partitionOffset: смещение раздела в байтах (кратно 512).
    ///   - partitionSize: размер раздела в байтах, 0 — до конца файла.
    public init(path: String, partitionOffset: UInt64 = 0, partitionSize: UInt64 = 0) throws {
        self.path = path
        Self.lock.lock()
        defer { Self.lock.unlock() }

        guard !Self.active else { throw Ext4Error.invalidArgument }

        file_dev_name_set(path)
        file_dev_part_offset_set(partitionOffset)
        file_dev_part_size_set(partitionSize)

        var rc = ext4_device_register(file_dev_get(), Self.deviceName)
        guard rc == EOK else { throw Ext4Error(code: rc) }

        rc = ext4_mount(Self.deviceName, Self.mountPoint, false)
        guard rc == EOK else {
            _ = ext4_device_unregister(Self.deviceName)
            throw Ext4Error(code: rc)
        }

        rc = ext4_recover(Self.mountPoint)
        if rc != EOK && rc != ENOTSUP {
            _ = ext4_umount(Self.mountPoint)
            _ = ext4_device_unregister(Self.deviceName)
            throw Ext4Error(code: rc)
        }

        rc = ext4_journal_start(Self.mountPoint)
        if rc != EOK && rc != ENOTSUP {
            _ = ext4_umount(Self.mountPoint)
            _ = ext4_device_unregister(Self.deviceName)
            throw Ext4Error(code: rc)
        }
        journalStarted = (rc == EOK)
        mounted = true
        Self.active = true
    }

    /// Размонтирует образ. Идемпотентно.
    public func unmount() throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.unmountLocked(self)
    }

    deinit {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try? Self.unmountLocked(self)
    }

    private static func unmountLocked(_ volume: Ext4Volume) throws {
        guard volume.mounted else { return }
        var firstError: Int32 = EOK
        if volume.journalStarted {
            let rc = ext4_journal_stop(mountPoint)
            if rc != EOK { firstError = rc }
            volume.journalStarted = false
        }
        let rc = ext4_umount(mountPoint)
        if rc != EOK && firstError == EOK { firstError = rc }
        let rc2 = ext4_device_unregister(deviceName)
        if rc2 != EOK && firstError == EOK { firstError = rc2 }
        volume.mounted = false
        active = false
        if firstError != EOK { throw Ext4Error(code: firstError) }
    }

    // MARK: - Операции

    public func listDirectory(_ path: String) throws -> [Ext4Entry] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)

        var dir = ext4_dir()
        var rc = ext4_dir_open(&dir, Self.fullPath(path))
        guard rc == EOK else { throw Ext4Error(code: rc) }
        defer { ext4_dir_close(&dir) }

        var result: [Ext4Entry] = []
        while let entry = ext4_dir_entry_next(&dir) {
            let length = Int(entry.pointee.name_length)
            guard length > 0 else { continue }
            let bytes = withUnsafeBytes(of: entry.pointee.name) { raw in
                Array(raw.prefix(length))
            }
            guard let entryName = String(bytes: bytes, encoding: .utf8) else { continue }
            if entryName == "." || entryName == ".." { continue }
            result.append(Ext4Entry(
                name: entryName,
                isDirectory: entry.pointee.inode_type == EXT4_DE_DIR
            ))
        }
        return result
    }

    public func readFile(_ path: String) throws -> Data {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)

        var file = ext4_file()
        var rc = ext4_fopen2(&file, Self.fullPath(path), O_RDONLY)
        guard rc == EOK else { throw Ext4Error(code: rc) }
        defer { ext4_fclose(&file) }

        let size = Int(ext4_fsize(&file))
        var data = Data(count: size)
        var offset = 0
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            while offset < size {
                var readCount = 0
                let rc = ext4_fread(&file, base + offset, size - offset, &readCount)
                guard rc == EOK else { throw Ext4Error(code: rc) }
                if readCount == 0 { break }
                offset += readCount
            }
        }
        if offset < size { data = data.prefix(offset) }
        return data
    }

    public func writeFile(_ path: String, data: Data) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)

        var file = ext4_file()
        let flags = O_CREAT | O_TRUNC | O_RDWR
        var rc = ext4_fopen2(&file, Self.fullPath(path), flags)
        guard rc == EOK else { throw Ext4Error(code: rc) }
        defer { ext4_fclose(&file) }

        try data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = 0
            let total = data.count
            while offset < total {
                var written = 0
                let rc = ext4_fwrite(&file, base + offset, total - offset, &written)
                guard rc == EOK else { throw Ext4Error(code: rc) }
                guard written > 0 else { throw Ext4Error.io }
                offset += written
            }
        }
        rc = ext4_fclose(&file)
        guard rc == EOK else { throw Ext4Error(code: rc) }
    }

    public func mkdir(_ path: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        let rc = ext4_dir_mk(Self.fullPath(path))
        guard rc == EOK || rc == EEXIST else { throw Ext4Error(code: rc) }
    }

    public func removeFile(_ path: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        let rc = ext4_fremove(Self.fullPath(path))
        guard rc == EOK else { throw Ext4Error(code: rc) }
    }

    public func removeDirectory(_ path: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        let rc = ext4_dir_rm(Self.fullPath(path))
        guard rc == EOK else { throw Ext4Error(code: rc) }
    }

    /// Удаляет файл или пустой каталог.
    public func remove(_ path: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        let full = Self.fullPath(path)
        var rc = ext4_fremove(full)
        if rc == EISDIR || rc == EPERM {
            rc = ext4_dir_rm(full)
        }
        guard rc == EOK else { throw Ext4Error(code: rc) }
    }

    /// Свободное/занятое место в образе (байты).
    public func stats() throws -> (blocks: UInt64, freeBlocks: UInt64, blockSize: UInt32) {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        var stats = ext4_mount_stats()
        let rc = ext4_mount_point_stats(Self.mountPoint, &stats)
        guard rc == EOK else { throw Ext4Error(code: rc) }
        return (stats.blocks_count, stats.free_blocks_count, stats.block_size)
    }

    private static func ensureMounted(_ volume: Ext4Volume) throws {
        guard volume.mounted else { throw Ext4Error.invalidArgument }
    }

    private static func fullPath(_ path: String) -> String {
        if path.hasPrefix("/") { return path }
        return "/" + path
    }
}
