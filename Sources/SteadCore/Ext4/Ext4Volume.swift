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

    /// Открывает образ и монтирует его rw (или только чтение).
    /// - Parameters:
    ///   - path: путь к файлу образа.
    ///   - partitionOffset: смещение раздела в байтах (кратно 512).
    ///   - partitionSize: размер раздела в байтах, 0 — до конца файла.
    ///   - readOnly: смонтировать только для чтения (для проверок).
    public init(
        path: String,
        partitionOffset: UInt64 = 0,
        partitionSize: UInt64 = 0,
        readOnly: Bool = false
    ) throws {
        self.path = path
        Self.lock.lock()
        defer { Self.lock.unlock() }

        guard !Self.active else { throw Ext4Error.invalidArgument }

        file_dev_name_set(path)
        file_dev_part_offset_set(partitionOffset)
        file_dev_part_size_set(partitionSize)

        var rc = ext4_device_register(file_dev_get(), Self.deviceName)
        guard rc == EOK else { throw Ext4Error(code: rc) }

        rc = ext4_mount(Self.deviceName, Self.mountPoint, readOnly)
        guard rc == EOK else {
            _ = ext4_device_unregister(Self.deviceName)
            throw Ext4Error(code: rc)
        }

        if !readOnly {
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
        }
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
        let rc = ext4_dir_open(&dir, Self.fullPath(path))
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
        let rc = ext4_fopen2(&file, Self.fullPath(path), O_RDONLY)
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

    /// Потоковая запись файла: срез байтов пишется кусками, без копии всего
    /// файла в память (важно для 8+ МиБ слоёв и image-слоёв).
    public func writeFile(_ path: String, bytes: ArraySlice<UInt8>, chunkSize: Int = 64 * 1024) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)

        let step = max(4096, chunkSize)
        try withWriteHandle(path) { file in
            var offset = bytes.startIndex
            while offset < bytes.endIndex {
                let end = min(offset + step, bytes.endIndex)
                let chunk = Array(bytes[offset..<end])
                try chunk.withUnsafeBytes { raw in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    var done = 0
                    while done < raw.count {
                        var written = 0
                        let rc = ext4_fwrite(&file, base + done, raw.count - done, &written)
                        guard rc == EOK else { throw Ext4Error(code: rc) }
                        guard written > 0 else { throw Ext4Error.io }
                        done += written
                    }
                }
                offset = end
            }
        }
    }

    /// Потоковая запись файла из участка другого файла: tar-запись слоя
    /// копируется в ext4 кусками, без загрузки всего слоя в память.
    public func writeFile(
        _ path: String,
        streamFrom source: URL,
        offset: UInt64,
        length: Int,
        chunkSize: Int = 256 * 1024
    ) throws {
        guard length >= 0 else { throw Ext4Error.invalidArgument }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try input.seek(toOffset: offset)
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        let step = max(4096, chunkSize)
        try withWriteHandle(path) { file in
            var left = length
            while left > 0 {
                let want = min(step, left)
                let chunk = try input.read(upToCount: want) ?? Data()
                guard !chunk.isEmpty else {
                    throw Ext4Error.io
                }
                left -= chunk.count
                try chunk.withUnsafeBytes { raw in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    var done = 0
                    while done < raw.count {
                        var written = 0
                        let rc = ext4_fwrite(&file, base + done, raw.count - done, &written)
                        guard rc == EOK else { throw Ext4Error(code: rc) }
                        guard written > 0 else { throw Ext4Error.io }
                        done += written
                    }
                }
            }
        }
    }

    /// Потоковая запись файла с хоста в ext4 образа: читает кусками и считает
    /// sha256 содержимого, чтобы вызывающий сравнил его с digest блоба до того,
    /// как признать расклад готовым. Возвращает число байт и hex sha256.
    public func writeFile(_ path: String, streamFrom source: URL) throws -> (bytes: Int, sha256: String) {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        var hasher = SHA256.Hasher()
        var total = 0
        try withWriteHandle(path) { file in
            while true {
                let chunk = try input.read(upToCount: 256 * 1024) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(chunk)
                total += chunk.count
                try chunk.withUnsafeBytes { raw in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    var done = 0
                    while done < raw.count {
                        var written = 0
                        let rc = ext4_fwrite(&file, base + done, raw.count - done, &written)
                        guard rc == EOK else { throw Ext4Error(code: rc) }
                        guard written > 0 else { throw Ext4Error.io }
                        done += written
                    }
                }
            }
        }
        return (total, hasher.finalizeHex())
    }

    private func withWriteHandle(_ path: String, _ body: (inout ext4_file) throws -> Void) throws {
        var file = ext4_file()
        let flags = O_CREAT | O_TRUNC | O_RDWR
        let rc = ext4_fopen2(&file, Self.fullPath(path), flags)
        guard rc == EOK else { throw Ext4Error(code: rc) }
        var closed = false
        defer { if !closed { _ = ext4_fclose(&file) } }
        try body(&file)
        let closeRC = ext4_fclose(&file)
        closed = true
        guard closeRC == EOK else { throw Ext4Error(code: closeRC) }
    }

    /// Создать симлинк `path` с целью `target` (`ext4_fsymlink`).
    public func createSymlink(target: String, at path: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        let rc = target.withCString { targetPtr in
            Self.fullPath(path).withCString { pathPtr in
                ext4_fsymlink(targetPtr, pathPtr)
            }
        }
        guard rc == EOK else { throw Ext4Error(code: rc) }
    }

    /// Создать хардлинк `destination` на существующий `source` (`ext4_flink`).
    public func createHardlink(from source: String, to destination: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        let rc = Self.fullPath(source).withCString { sourcePtr in
            Self.fullPath(destination).withCString { destinationPtr in
                ext4_flink(sourcePtr, destinationPtr)
            }
        }
        guard rc == EOK else { throw Ext4Error(code: rc) }
    }

    /// Создать специальный узел (`ext4_mknod`). Для whiteout overlayfs —
    /// символьное устройство 0:0 (`major:minor`).
    public func createCharDevice(at path: String, major: UInt32 = 0, minor: UInt32 = 0) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        let dev = (major << 8) | (minor & 0xFF)
        let rc = Self.fullPath(path).withCString { pathPtr in
            ext4_mknod(pathPtr, Int32(EXT4_DE_CHRDEV), dev)
        }
        guard rc == EOK else { throw Ext4Error(code: rc) }
    }

    public func setMode(_ path: String, mode: Int) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        let rc = Self.fullPath(path).withCString { pathPtr in
            ext4_mode_set(pathPtr, UInt32(mode) & 0o7777)
        }
        guard rc == EOK else { throw Ext4Error(code: rc) }
    }

    public func setOwner(_ path: String, uid: UInt32, gid: UInt32) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        let rc = Self.fullPath(path).withCString { pathPtr in
            ext4_owner_set(pathPtr, uid, gid)
        }
        guard rc == EOK else { throw Ext4Error(code: rc) }
    }

    /// Установить atime/mtime/ctime (секунды Unix). На симлинках и node-узлах
    /// lwext4 может не уметь менять время — ошибка честно возвращается.
    public func setTimes(_ path: String, mtime: UInt32) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        let full = Self.fullPath(path)
        let r1 = full.withCString { ext4_atime_set($0, mtime) }
        let r2 = full.withCString { ext4_mtime_set($0, mtime) }
        let r3 = full.withCString { ext4_ctime_set($0, mtime) }
        let rc = [r1, r2, r3].first { $0 != EOK } ?? EOK
        guard rc == EOK else { throw Ext4Error(code: rc) }
    }

    /// Установить xattr по полному имени (`trusted.overlay.opaque`, `user.*`,
    /// `security.capability`). lwext4 разбирает префикс в индекс xattr.
    public func setXattr(_ path: String, name: String, value: Data) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        let rc = Self.fullPath(path).withCString { pathPtr in
            name.withCString { namePtr in
                value.withUnsafeBytes { raw in
                    ext4_setxattr(
                        pathPtr,
                        namePtr,
                        name.utf8.count,
                        raw.baseAddress,
                        value.count
                    )
                }
            }
        }
        guard rc == EOK else { throw Ext4Error(code: rc) }
    }

    public func exists(_ path: String) -> Bool {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard mounted else { return false }
        return Self.fullPath(path).withCString { pathPtr in
            ext4_inode_exist(pathPtr, Int32(EXT4_DE_UNKNOWN)) == EOK
        }
    }

    public func isDirectory(_ path: String) -> Bool {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard mounted else { return false }
        return Self.fullPath(path).withCString { pathPtr in
            ext4_inode_exist(pathPtr, Int32(EXT4_DE_DIR)) == EOK
        }
    }

    public func readLink(_ path: String) throws -> String {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        var buffer = [CChar](repeating: 0, count: 4096)
        var count = 0
        let rc = Self.fullPath(path).withCString { pathPtr in
            ext4_readlink(pathPtr, &buffer, buffer.count - 1, &count)
        }
        guard rc == EOK else { throw Ext4Error(code: rc) }
        let bytes = buffer[0..<count].map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    public func mkdir(_ path: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        try Self.ensureMounted(self)
        let rc = ext4_dir_mk(Self.fullPath(path))
        guard rc == EOK || rc == EEXIST else { throw Ext4Error(code: rc) }
    }

    /// Рекурсивно создать каталог (`/a/b/c`), существующие не трогает.
    public func ensureDirectory(_ path: String) throws {
        var components: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            components.append(String(part))
        }
        if components.isEmpty { return }
        var current = ""
        for component in components {
            current += "/" + component
            if !exists(current) {
                try mkdir(current)
            }
        }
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
