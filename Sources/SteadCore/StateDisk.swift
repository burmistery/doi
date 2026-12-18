import Foundation

/// Ошибка служебного qcow2-диска состояния QEMU.
public enum StateDiskError: Error, CustomStringConvertible, Sendable {
    case write(String)

    public var description: String {
        switch self {
        case .write(let reason): return "диск состояния QEMU: \(reason)"
        }
    }
}

/// Минимальный qcow2-диск для внутренних снимков состояния QEMU.
///
/// QMP `snapshot-save`/`snapshot-load` работают только с qcow2, а `savevm` по
/// всем raw-дискам сразу откатывал бы и рабочие диски. Поэтому у QEMU есть
/// отдельный qcow2-диск `/dev/vdd`, который гость не монтирует: в него
/// сохраняется и из него восстанавливается только состояние ВМ, а raw-диски
/// `root/data/images` остаются нетронутыми.
///
/// Файл — пустой qcow2 версии 3 (кластер 64 КиБ, размер 256 МиБ): заголовок,
/// таблица refcount, блок refcount и пустая L1-таблица. Дальше с ним работает
/// сам QEMU.
public enum StateDisk {
    public static let virtualSizeBytes: UInt64 = 256 * 1024 * 1024
    public static let clusterBytes = 65536
    public static let headerBytes = 104
    /// Магия файла qcow2: `QFI\xfb`.
    public static let magic = Data([0x51, 0x46, 0x49, 0xfb])

    /// Готовит рабочий диск состояния: копию неизменяемого golden-снимка или
    /// новый пустой qcow2 для холодной загрузки.
    public static func prepare(work: URL, golden: URL?) throws {
        let manager = FileManager.default
        try? manager.removeItem(at: work)
        try manager.createDirectory(
            at: work.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let golden {
            try copy(from: golden, to: work)
        } else {
            try create(at: work)
        }
    }

    /// Копирует golden-снимок в рабочий файл. На APFS это clonefile: копия
    /// мгновенная и copy-on-write, поэтому `snapshot-load` меняет только
    /// рабочий файл, а golden остаётся неизменяемым.
    public static func copy(from source: URL, to destination: URL) throws {
        #if canImport(Darwin)
        if clonefile(source.path, destination.path, 0) == 0 {
            return
        }
        #endif
        let manager = FileManager.default
        try? manager.removeItem(at: destination)
        do {
            try manager.copyItem(at: source, to: destination)
        } catch {
            throw StateDiskError.write("копирование \(source.lastPathComponent): \(error)")
        }
    }

    /// Создаёт пустой qcow2 версии 3, понятный QEMU.
    public static func create(at url: URL) throws {
        let cluster = clusterBytes
        let clusters = Int(virtualSizeBytes) / cluster
        let entriesPerL1 = cluster / 8
        let l1Size = max(1, (clusters + entriesPerL1 - 1) / entriesPerL1)

        var data = Data(count: cluster * 4)
        writeU32(&data, offset: 0, value: 0x514649fb)        // magic QFI\xfb
        writeU32(&data, offset: 4, value: 3)                 // version
        writeU64(&data, offset: 8, value: 0)                 // backing_file_offset
        writeU32(&data, offset: 16, value: 0)                // backing_file_size
        writeU32(&data, offset: 20, value: 16)               // cluster_bits
        writeU64(&data, offset: 24, value: virtualSizeBytes) // size
        writeU32(&data, offset: 32, value: 0)                // crypt_method
        writeU32(&data, offset: 36, value: UInt32(l1Size))   // l1_size
        writeU64(&data, offset: 40, value: UInt64(3 * cluster)) // l1_table_offset
        writeU64(&data, offset: 48, value: UInt64(1 * cluster)) // refcount_table_offset
        writeU32(&data, offset: 56, value: 1)                // refcount_table_clusters
        writeU32(&data, offset: 60, value: 0)                // nb_snapshots
        writeU64(&data, offset: 64, value: 0)                // snapshots_offset
        writeU64(&data, offset: 72, value: 0)                // incompatible_features
        writeU64(&data, offset: 80, value: 0)                // compatible_features
        writeU64(&data, offset: 88, value: 0)                // autoclear_features
        writeU32(&data, offset: 96, value: 4)                // refcount_order
        writeU32(&data, offset: 100, value: 104)             // header_length

        // Таблица refcount (кластер 1): блок refcount в кластере 2.
        writeU64(&data, offset: cluster, value: UInt64(2 * cluster))
        // Блок refcount (кластер 2): кластеры 0..3 заняты по одному разу.
        for index in 0..<4 {
            writeU16(&data, offset: cluster * 2 + index * 2, value: 1)
        }
        // L1-таблица (кластер 3) остаётся нулевой: данных в диске нет.

        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        } catch {
            throw StateDiskError.write("создание \(url.lastPathComponent): \(error)")
        }
    }

    /// Увеличить разреженный raw-диск (например `data.img`) до `bytes`.
    /// Уменьшение запрещено: данные гостя не должны потеряться. Файл
    /// расширяется через ftruncate, новые блоки не аллоцируются (sparse).
    @discardableResult
    public static func resize(_ url: URL, toBytes target: UInt64) throws -> UInt64 {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else {
            throw StateDiskError.write("диск \(url.lastPathComponent) не найден")
        }
        do {
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            let current = try handle.seekToEnd()
            if target < current {
                throw StateDiskError.write("нельзя уменьшить \(url.lastPathComponent): \(current) → \(target) байт")
            }
            if target > current {
                try handle.truncate(atOffset: target)
            }
            return try handle.seekToEnd()
        } catch let error as StateDiskError {
            throw error
        } catch {
            throw StateDiskError.write("расширение \(url.lastPathComponent): \(error)")
        }
    }

    /// Увеличить диск до размера в гигабайтах (1 ГБ = 1024³ байт).
    @discardableResult
    public static func resize(_ url: URL, toGB gigabytes: Int) throws -> UInt64 {
        guard gigabytes > 0, gigabytes <= 4096 else {
            throw StateDiskError.write("недопустимый размер диска: \(gigabytes) ГБ")
        }
        return try resize(url, toBytes: UInt64(gigabytes) * 1024 * 1024 * 1024)
    }

    /// Похож ли файл на наш служебный qcow2 (магия, версия и заголовок).
    public static func hasValidHeader(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: headerBytes),
              head.count == headerBytes else { return false }
        guard head.prefix(4) == magic else { return false }
        return readU32(head, offset: 4) == 3
            && readU32(head, offset: 20) == 16
            && readU64(head, offset: 24) == virtualSizeBytes
            && readU32(head, offset: 100) == UInt32(headerBytes)
    }

    private static func writeU16(_ data: inout Data, offset: Int, value: UInt16) {
        data[offset] = UInt8((value >> 8) & 0xff)
        data[offset + 1] = UInt8(value & 0xff)
    }

    private static func writeU32(_ data: inout Data, offset: Int, value: UInt32) {
        for index in 0..<4 {
            data[offset + index] = UInt8((value >> UInt32(8 * (3 - index))) & 0xff)
        }
    }

    private static func writeU64(_ data: inout Data, offset: Int, value: UInt64) {
        for index in 0..<8 {
            data[offset + index] = UInt8((value >> UInt64(8 * (7 - index))) & 0xff)
        }
    }

    private static func readU32(_ data: Data, offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<4 {
            value = (value << 8) | UInt32(data[offset + index])
        }
        return value
    }

    private static func readU64(_ data: Data, offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 {
            value = (value << 8) | UInt64(data[offset + index])
        }
        return value
    }
}
