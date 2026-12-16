import Foundation
import CodecKit
import Ext4Kit

/// Файлы золотого образа в бандле приложения.
public struct GuestTemplates: Sendable {
    public let kernel: URL
    public let initramfs: URL
    public let guestDiskZlib: URL
    public let dataDiskZlib: URL
    public let dataDiskMap: URL
    public let imagesDiskZlib: URL
    public let imagesDiskMap: URL
    public let stamp: URL

    public init(
        kernel: URL,
        initramfs: URL,
        guestDiskZlib: URL,
        dataDiskZlib: URL,
        dataDiskMap: URL,
        imagesDiskZlib: URL,
        imagesDiskMap: URL,
        stamp: URL
    ) {
        self.kernel = kernel
        self.initramfs = initramfs
        self.guestDiskZlib = guestDiskZlib
        self.dataDiskZlib = dataDiskZlib
        self.dataDiskMap = dataDiskMap
        self.imagesDiskZlib = imagesDiskZlib
        self.imagesDiskMap = imagesDiskMap
        self.stamp = stamp
    }
}

extension GuestTemplates {
    /// Шаблоны из бандла приложения (ресурсы лежат в корне `.app`).
    public static func inBundle(_ bundle: Bundle = .main) -> GuestTemplates? {
        func asset(_ name: String) -> URL? {
            bundle.url(forResource: name, withExtension: nil)
        }
        guard
            let kernel = asset("vmlinuz"),
            let initramfs = asset("initramfs-virt"),
            let guestDisk = asset("guest.img.zlib"),
            let dataDisk = asset("data.img.zlib"),
            let dataMap = asset("data.img.map.json"),
            let imagesDisk = asset("images.img.zlib"),
            let imagesMap = asset("images.img.map.json")
        else { return nil }
        // Штампа в бандле может не быть: тогда отпечаток считается по размеру диска.
        let stamp = asset("guest.img.stamp")
            ?? bundle.bundleURL.appendingPathComponent("guest.img.stamp")
        return GuestTemplates(
            kernel: kernel,
            initramfs: initramfs,
            guestDiskZlib: guestDisk,
            dataDiskZlib: dataDisk,
            dataDiskMap: dataMap,
            imagesDiskZlib: imagesDisk,
            imagesDiskMap: imagesMap,
            stamp: stamp
        )
    }
}

/// Гость в рабочем каталоге приложения: разворачивает шаблоны из бандла
/// (первый запуск) и следит, чтобы ядро и диски были на месте.
public struct GuestAssets: Sendable {
    public let paths: SteadPaths
    private let log: @Sendable (String) -> Void

    public init(paths: SteadPaths, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.paths = paths
        self.log = log
    }

    /// Отпечаток золотого образа: текст `guest.img.stamp` (sha256 файлов гостя).
    /// Нет стампа — отпечаток по размеру корневого диска.
    public func guestIdentity(templates: GuestTemplates) -> String {
        if let text = try? String(contentsOf: templates.stamp, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return "guest-zlib-\(GuestAssets.fileSize(templates.guestDiskZlib))"
    }

    public var isComplete: Bool {
        let required: [(URL, Int64)] = [
            (paths.kernel, 1),
            (paths.initramfs, 1),
            (paths.guestDisk, 1 << 20),
            (paths.dataDisk, 1 << 20),
            (paths.imagesDisk, 1 << 20)
        ]
        for (url, minimum) in required where GuestAssets.fileSize(url) < minimum {
            return false
        }
        return true
    }

    /// Доготовить гостя: чего-то нет — развернуть из шаблонов.
    public func prepare(templates: GuestTemplates) throws {
        let manager = FileManager.default
        try paths.ensureDirectories()
        log("гость: проверяю ресурсы")

        for (source, destination, name) in [
            (templates.kernel, paths.kernel, "ядро"),
            (templates.initramfs, paths.initramfs, "initramfs")
        ] {
            let have = GuestAssets.fileSize(destination)
            let want = GuestAssets.fileSize(source)
            if have != want || want == 0 {
                if manager.fileExists(atPath: destination.path) {
                    try manager.removeItem(at: destination)
                }
                try manager.copyItem(at: source, to: destination)
                log("гость: \(name) скопирован (\(want / 1024) КБ)")
            }
        }

        let bundledIdentity = guestIdentity(templates: templates)
        let installedIdentity = (try? String(contentsOf: paths.guestStamp, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let guestMissing = GuestAssets.fileSize(paths.guestDisk) < (1 << 20)
        if guestMissing || installedIdentity != bundledIdentity {
            let updating = !guestMissing
            if updating {
                log("гость: корневой диск от другой сборки — распаковываю из шаблона")
            } else {
                log("гость: распаковываю сжатый корневой диск из сборки (guest.img.zlib → guest.img) — разово при первом запуске, это долго")
            }
            let started = Date()
            let temporary = paths.guestDir.appendingPathComponent("guest.img.tmp")
            try? manager.removeItem(at: temporary)
            let size = try ZlibFile.inflate(from: templates.guestDiskZlib, to: temporary)
            if manager.fileExists(atPath: paths.guestDisk.path) {
                try manager.removeItem(at: paths.guestDisk)
            }
            try manager.moveItem(at: temporary, to: paths.guestDisk)
            try Data((bundledIdentity + "\n").utf8).write(to: paths.guestStamp, options: .atomic)
            let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
            log("гость: корневой диск готов, \(size / (1 << 20)) МБ за \(seconds) с")
        }

        // Если приложение прервалось между подменой диска снапшотом и удалением
        // прошлой копии, возвращаем рабочий диск из `.old`, чтобы не разворачивать
        // шаблон и не терять данные.
        for (disk, name) in [(paths.dataDisk, "диск данных"), (paths.imagesDisk, "диск образов")] {
            let old = disk.appendingPathExtension("old")
            let temporary = disk.appendingPathExtension("restore")
            try? manager.removeItem(at: temporary)
            let have = GuestAssets.fileSize(disk)
            if have < (1 << 20), manager.fileExists(atPath: old.path) {
                try? manager.removeItem(at: disk)
                try manager.moveItem(at: old, to: disk)
                log("гость: \(name) восстановлен из прошлой копии после прерванного снапшота")
            } else if have >= (1 << 20) {
                try? manager.removeItem(at: old)
            }
        }

        if GuestAssets.fileSize(paths.dataDisk) < (1 << 20) {
            log("гость: разворачиваю диск данных из шаблона")
            let started = Date()
            try SparseImage.unpack(
                stream: templates.dataDiskZlib,
                map: templates.dataDiskMap,
                image: paths.dataDisk
            )
            let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
            log("гость: диск данных готов, \(GuestAssets.fileSize(paths.dataDisk) / (1 << 20)) МБ за \(seconds) с")
        }

        if GuestAssets.fileSize(paths.imagesDisk) < (1 << 20) {
            log("гость: разворачиваю диск образов из шаблона")
            let started = Date()
            try SparseImage.unpack(
                stream: templates.imagesDiskZlib,
                map: templates.imagesDiskMap,
                image: paths.imagesDisk
            )
            let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
            log("гость: диск образов готов, \(GuestAssets.fileSize(paths.imagesDisk) / (1 << 20)) МБ за \(seconds) с")
        } else if let mapData = try? Data(contentsOf: templates.imagesDiskMap),
                  let map = try? JSONDecoder().decode(SparseMap.self, from: mapData),
                  map.size > 0 {
            // Новые сборки увеличивают диск образов: старый файл дополняем
            // разреженными нулями, а ext4 внутри расширит гость при
            // монтировании (`resize2fs /dev/vdc`). Данные не теряются.
            let have = GuestAssets.fileSize(paths.imagesDisk)
            if have < map.size {
                let handle = try FileHandle(forUpdating: paths.imagesDisk)
                try handle.truncate(atOffset: UInt64(map.size))
                try handle.close()
                log("гость: диск образов увеличен с \(have / (1 << 20)) до \(map.size / (1 << 20)) МБ")
            }
        }

    }

    public static func fileSize(_ url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attributes[.size] as? NSNumber else { return 0 }
        return number.int64Value
    }
}
