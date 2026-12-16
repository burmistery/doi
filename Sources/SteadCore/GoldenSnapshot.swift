import Foundation

/// Описание золотого снапшота.
///
/// `guestIdentity` — отпечаток золотого образа (из `guest.img.stamp`): после
/// пересборки образа старый снапшот перестаёт подходить и не используется.
public struct GoldenMeta: Codable, Equatable, Sendable {
    /// Версия 3: снимок всей машины — состояние QEMU и оба изменяемых диска
    /// (`data.img` и `images.img`) на один момент времени. Старые снапшоты не
    /// восстанавливаются: они не содержат согласованной копии диска образов.
    public static let currentVersion = 3

    public var version: Int
    public var createdAt: Date
    public var guestIdentity: String
    public var vmstateBytes: Int64
    public var dataBytes: Int64
    public var imagesBytes: Int64

    public init(
        version: Int = GoldenMeta.currentVersion,
        createdAt: Date,
        guestIdentity: String,
        vmstateBytes: Int64,
        dataBytes: Int64,
        imagesBytes: Int64 = 0
    ) {
        self.version = version
        self.createdAt = createdAt
        self.guestIdentity = guestIdentity
        self.vmstateBytes = vmstateBytes
        self.dataBytes = dataBytes
        self.imagesBytes = imagesBytes
    }
}

/// Хранилище золотого снапшота в каталоге `Snapshots/golden`.
public struct GoldenSnapshotStore: Sendable {
    public let paths: SteadPaths

    public init(paths: SteadPaths) {
        self.paths = paths
    }

    /// Все файлы снапшота на месте (без проверки содержимого).
    public var filesPresent: Bool {
        let manager = FileManager.default
        for url in [
            paths.goldenVMState, paths.goldenDataStream, paths.goldenDataMap,
            paths.goldenImagesStream, paths.goldenImagesMap, paths.goldenMeta,
        ] {
            if !manager.fileExists(atPath: url.path) { return false }
        }
        return true
    }

    public func readMeta() -> GoldenMeta? {
        guard let data = try? Data(contentsOf: paths.goldenMeta) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(GoldenMeta.self, from: data)
    }

    public func writeMeta(_ meta: GoldenMeta) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(meta).write(to: paths.goldenMeta, options: .atomic)
    }

    /// Пометка «рабочие диски изменились после съёмки снапшота». Ставится,
    /// когда гость после восстановления или снятия снимка снова запущен:
    /// с этого момента старый снапшот не должен перетирать более новые диски.
    /// Снимается сам собой при следующей успешной съёмке (новый каталог).
    public var isStale: Bool {
        FileManager.default.fileExists(atPath: paths.goldenDir.appendingPathComponent("stale").path)
    }

    public func markStale() {
        let dir = paths.goldenDir
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        try? Data().write(to: dir.appendingPathComponent("stale"))
    }

    /// Снапшот можно восстанавливать: файлы на месте, образ тот же, файл
    /// состояния действительно от QEMU и не пуст, а рабочие диски не новее.
    public func isUsable(guestIdentity: String) -> Bool {
        guard !isStale else { return false }
        guard filesPresent else { return false }
        guard let meta = readMeta() else { return false }
        guard meta.version == GoldenMeta.currentVersion else { return false }
        guard meta.guestIdentity == guestIdentity else { return false }
        guard meta.vmstateBytes > 0, meta.dataBytes > 0, meta.imagesBytes > 0 else { return false }
        guard GoldenSnapshotStore.stateFileHasMagic(paths.goldenVMState) else { return false }
        return true
    }

    public func delete() throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: paths.goldenDir.path) {
            try manager.removeItem(at: paths.goldenDir)
        }
    }

    /// Первые байты файла состояния QEMU — `QEVM`.
    public static func stateFileHasMagic(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4)) ?? Data()
        return head == Data("QEVM".utf8)
    }
}
