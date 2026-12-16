import Foundation

/// Описание золотого снапшота.
///
/// `guestIdentity` — отпечаток золотого образа (из `guest.img.stamp`): после
/// пересборки образа старый снапшот перестаёт подходить и не используется.
public struct GoldenMeta: Codable, Equatable, Sendable {
    /// Версия 5: золотой снапшот — это только раннее состояние QEMU до
    /// монтирования рабочих дисков (`vmstate.bin`). Рабочие диски `data.img`
    /// и `images.img` в снапшот не входят и живут постоянно; подготовка
    /// образов происходит на iPhone прямо в `images.img` при выключенной ВМ.
    /// Золотой снапшот после создания не меняется: ни `stale`-меток, ни
    /// перезаписи при синхронизации с Docker.
    public static let currentVersion = 5

    public var version: Int
    public var createdAt: Date
    public var guestIdentity: String
    public var vmstateBytes: Int64
    /// Конфигурация машины, с которой снят vmstate: память (МБ) и число
    /// vCPU. QEMU не примет снимок с другой RAM/CPU, поэтому это часть
    /// пригодности golden. У старых снимков полей нет — они непригодны.
    public var memoryMB: Int?
    public var cpus: Int?

    public init(
        version: Int = GoldenMeta.currentVersion,
        createdAt: Date,
        guestIdentity: String,
        vmstateBytes: Int64,
        memoryMB: Int? = nil,
        cpus: Int? = nil
    ) {
        self.version = version
        self.createdAt = createdAt
        self.guestIdentity = guestIdentity
        self.vmstateBytes = vmstateBytes
        self.memoryMB = memoryMB
        self.cpus = cpus
    }
}

/// Хранилище золотого снапшота в каталоге `Snapshots/golden`.
///
/// Снапшот неизменяемый: после успешного создания код только читает его.
public struct GoldenSnapshotStore: Sendable {
    public let paths: SteadPaths

    public init(paths: SteadPaths) {
        self.paths = paths
    }

    /// Все файлы снапшота на месте: состояние QEMU, qcow2-копия для
    /// восстановления в том же процессе и метаданные.
    public var filesPresent: Bool {
        let manager = FileManager.default
        return manager.fileExists(atPath: paths.goldenVMState.path)
            && manager.fileExists(atPath: paths.goldenState.path)
            && manager.fileExists(atPath: paths.goldenMeta.path)
    }

    public func readMeta() -> GoldenMeta? {
        guard let data = try? Data(contentsOf: paths.goldenMeta) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(GoldenMeta.self, from: data)
    }

    /// Записать метаданные нового снапшота. Вызывается только при сборке
    /// нового каталога `golden.tmp` до его переноса в `golden`.
    public func writeMeta(_ meta: GoldenMeta, to directory: URL? = nil) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let target = (directory ?? paths.goldenDir).appendingPathComponent("meta.json")
        try encoder.encode(meta).write(to: target, options: .atomic)
    }

    public func isUsable(guestIdentity: String, memoryMB: Int, cpus: Int) -> Bool {
        guard filesPresent else { return false }
        guard let meta = readMeta() else { return false }
        guard meta.version == GoldenMeta.currentVersion else { return false }
        guard meta.guestIdentity == guestIdentity else { return false }
        guard meta.memoryMB == memoryMB, meta.cpus == cpus else { return false }
        guard meta.vmstateBytes > 0 else { return false }
        guard GoldenSnapshotStore.stateFileHasMagic(paths.goldenVMState) else { return false }
        guard StateDisk.hasValidHeader(paths.goldenState) else { return false }
        return true
    }

    /// Первые байты файла состояния QEMU — `QEVM`.
    public static func stateFileHasMagic(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4)) ?? Data()
        return head == Data("QEVM".utf8)
    }
}
