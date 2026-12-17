import Foundation

/// Каталоги и файлы Stead на устройстве.
///
/// Всё принадлежащее Stead лежит в одном корне (Application Support/Stead):
/// гостевые диски, золотой снапшот и логи. Корень задаёт приложение — ядро
/// ничего не знает про UIKit и легко тестируется во временном каталоге.
public struct SteadPaths: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Гостевые ресурсы: ядро, initramfs, диски, консоль.
    public var guestDir: URL { root.appendingPathComponent("Guest", isDirectory: true) }
    /// Золотой снапшот.
    public var snapshotsDir: URL { root.appendingPathComponent("Snapshots", isDirectory: true) }
    /// Сессии логов (по файлу на запуск приложения).
    public var logsDir: URL { root.appendingPathComponent("Logs", isDirectory: true) }
    /// Данные на iPhone: OCI-образы и контейнеры приложения (доступны без Docker).
    public var storeDir: URL { root.appendingPathComponent("Store", isDirectory: true) }

    public var kernel: URL { guestDir.appendingPathComponent("vmlinuz") }
    public var initramfs: URL { guestDir.appendingPathComponent("initramfs-virt") }
    /// Корневой диск гостя (Alpine, только чтение после загрузки).
    public var guestDisk: URL { guestDir.appendingPathComponent("guest.img") }
    /// Отпечаток сборки, из которой распакован корневой диск на устройстве.
    public var guestStamp: URL { guestDir.appendingPathComponent("guest.img.stamp") }
    /// Диск данных (`/var/lib/docker`).
    public var dataDisk: URL { guestDir.appendingPathComponent("data.img") }
    /// Диск образов и контейнеров (`/var/lib/containerd`, отдельный ext4).
    public var imagesDisk: URL { guestDir.appendingPathComponent("images.img") }
    /// Рабочий qcow2-диск состояния QEMU (внутренние снимки `snapshot-save/load`).
    public var stateWork: URL { guestDir.appendingPathComponent("state-work.qcow2") }
    /// Консоль гостя за текущий запуск (`-serial file:…`).
    public var consoleLog: URL { guestDir.appendingPathComponent("console.log") }
    /// Диагностический вывод QEMU (stderr/stdout: `exit()`, ошибки устройств,
    /// блокировок и сети). Живёт рядом с консолью гостя.
    public var qemuLog: URL { guestDir.appendingPathComponent("qemu.log") }

    public var goldenDir: URL { snapshotsDir.appendingPathComponent("golden", isDirectory: true) }
    public var goldenVMState: URL { goldenDir.appendingPathComponent("vmstate.bin") }
    /// Внутренний снимок состояния QEMU в qcow2 (для восстановления в том же
    /// процессе через `snapshot-load`). Неизменяемый, как и `vmstate.bin`.
    public var goldenState: URL { goldenDir.appendingPathComponent("state.qcow2") }
    public var goldenMeta: URL { goldenDir.appendingPathComponent("meta.json") }

    public func ensureDirectories() throws {
        let manager = FileManager.default
        for dir in [root, guestDir, snapshotsDir, logsDir] {
            try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
