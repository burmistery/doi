import CZlib
import Foundation
import SteadCore
import os

private let imageLog = Logger(subsystem: "dev.stead.app", category: "image")

/// Готовит гостевую среду: ядро и системный образ из бандла, диск данных —
/// разреженный файл, собранный из упакованных участков.
///
/// Системный образ (Alpine и `dockerd`) лежит в бандле сжатым целиком.
/// Диск данных в 64 ГБ в бандл не влезает, поэтому в бандл идут только занятые
/// участки пустой ext4 плюс карта смещений: на устройстве они разворачиваются
/// в разреженный файл, и файловая система уже готова к монтированию.
enum GuestImage {
    enum PrepareError: Error, CustomStringConvertible {
        case missingAsset(String)
        case cannotCreate(String)
        case decompressionFailed(String)
        case corruptManifest
        case dataDiskUnreadable(String)

        var description: String {
            switch self {
            case .missingAsset(let name):
                return "в бандле нет \(name)"
            case .cannotCreate(let path):
                return "не удалось создать \(path)"
            case .decompressionFailed(let reason):
                return "не удалось распаковать системный образ: \(reason)"
            case .corruptManifest:
                return "карта диска данных повреждена"
            case .dataDiskUnreadable(let path):
                return GuestDisk.Failure.dataDiskUnreadable(path).description
            }
        }
    }

    // Имена — из `GuestDisk`: сброс «распакованного» живёт в SteadCore и обязан
    // знать, какой файл трогать нельзя, теми же словами, что и распаковка.
    static let diskFileName = GuestDisk.diskFileName
    static let dataFileName = GuestDisk.dataFileName
    static let compressedAsset = "guest.img.zlib"
    static let dataStreamAsset = "data.img.zlib"
    static let dataMapAsset = "data.img.map.json"
    static let kernelAsset = "vmlinuz"
    static let initramfsAsset = "initramfs-virt"
    static let stampFileName = GuestDisk.stampFileName

    static func kernelURL() throws -> URL {
        guard let url = Bundle.main.url(forResource: kernelAsset, withExtension: nil) else {
            throw PrepareError.missingAsset(kernelAsset)
        }
        return url
    }

    /// Initramfs с модулями virtio_blk и ext4: ядро linux-virt держит их
    /// снаружи, и без initramfs гость не видит ни одного диска.
    static func initramfsURL() throws -> URL {
        guard let url = Bundle.main.url(forResource: initramfsAsset, withExtension: nil) else {
            throw PrepareError.missingAsset(initramfsAsset)
        }
        return url
    }

    /// Системный образ, распакованный в Application Support.
    ///
    /// Готовым считается только образ осмысленного размера: прерванная
    /// распаковка иначе оставляет пустой файл, и следующий запуск решает,
    /// что среда уже есть, — ровно так «готова за 0.0 с: система 0 МБ».
    ///
    /// Образ привязан к сборке штампом: после переустановки приложения его
    /// данные остаются на месте, и без штампа новый код запускал старый
    /// распакованный rootfs — гость падал в kernel panic, а «лечилось» это
    /// только ручным удалением каталога Guest.
    static func diskURL() throws -> URL {
        let directory = try workingDirectory()
        let target = directory.appendingPathComponent(diskFileName)
        let stampURL = directory.appendingPathComponent(stampFileName)
        let expected = bundleStamp()
        let stored = (try? String(contentsOf: stampURL, encoding: .utf8)) ?? ""
        if allocatedSize(of: target) > 32 << 20, stored == expected {
            return target
        }
        if stored != expected, allocatedSize(of: target) > 0 {
            imageLog.notice("образ от другой сборки (\(stored, privacy: .public)) — распаковываю заново")
        }
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.removeItem(at: stampURL)
        guard let source = Bundle.main.url(forResource: compressedAsset, withExtension: nil) else {
            throw PrepareError.missingAsset(compressedAsset)
        }
        let reader = try InflateReader(url: source)
        defer { reader.close() }

        let partial = directory.appendingPathComponent(diskFileName + ".part")
        try? FileManager.default.removeItem(at: partial)
        guard FileManager.default.createFile(atPath: partial.path, contents: nil) else {
            throw PrepareError.cannotCreate(partial.path)
        }
        let output = try FileHandle(forWritingTo: partial)
        var written: Int64 = 0
        do {
            while let chunk = try reader.read(upTo: 1 << 20), !chunk.isEmpty {
                output.write(chunk)
                written += Int64(chunk.count)
            }
            output.synchronizeFile()
            try output.close()
            imageLog.notice("распаковано \(written) байт в \(partial.lastPathComponent, privacy: .public)")
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        imageLog.notice("занято на диске \(self.allocatedSize(of: partial)) байт")
        guard allocatedSize(of: partial) > 32 << 20 else {
            try? FileManager.default.removeItem(at: partial)
            throw PrepareError.decompressionFailed("получился пустой образ")
        }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: partial, to: target)
        try? expected.write(to: stampURL, atomically: true, encoding: .utf8)
        return target
    }

    /// Отпечаток гостевых артефактов из бандла: размеры сжатого образа,
    /// initramfs и ядра. Меняется при каждой пересборке гостя.
    ///
    /// Тот же отпечаток входит в условие восстановления из снимка: состояние
    /// машины, снятое с другим rootfs, не поднимется.
    static func bundleStamp() -> String {
        [compressedAsset, initramfsAsset, kernelAsset].map { asset in
            "\(asset):\(fileSize(of: Bundle.main.url(forResource: asset, withExtension: nil)))"
        }.joined(separator: "|")
    }

    private static func fileSize(of url: URL?) -> Int {
        guard let url,
              let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else { return 0 }
        return size
    }

    /// Каталог среды — для экрана диагностики и сброса.
    static func guestDirectory() -> URL? {
        try? workingDirectory()
    }

    /// Что лежит в каталоге среды: имя, логический и занятый размер.
    static func describeContents() -> [String] {
        guard let directory = guestDirectory(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return ["каталог Docker недоступен"]
        }
        if names.isEmpty { return ["каталог Docker пуст"] }
        return names.sorted().map { name in
            let url = directory.appendingPathComponent(name)
            let logical = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let allocated = allocatedSize(of: url)
            return "\(name): \(logical / 1_000_000) МБ (занято \(allocated / 1_000_000) МБ)"
        }
    }

    /// Готова ли среда: образ осмысленного размера и распакован из этой сборки.
    static func isPrepared() -> Bool {
        guard let directory = try? workingDirectory() else { return false }
        let stampURL = directory.appendingPathComponent(stampFileName)
        let stored = (try? String(contentsOf: stampURL, encoding: .utf8)) ?? ""
        guard stored == bundleStamp() else { return false }
        return allocatedSize(of: directory.appendingPathComponent(diskFileName)) > 32 << 20
    }

    /// Диск данных: разреженный файл с уже готовой ext4.
    ///
    /// Здесь один раз уже стёрли всё, что было: при `allocatedSize == 0` файл
    /// считался отсутствующим, удалялся и разворачивался из шаблона заново
    /// (13.12.2026, вместе с 64 ГиБ контейнеров, образов и томов). Поэтому:
    /// существующий файл не удаляется никогда, а «есть содержимое, нет блоков»
    /// — это сбой чтения и ошибка, а не повод начать с чистого листа.
    static func dataDiskURL() throws -> URL {
        let directory = try workingDirectory()
        let target = directory.appendingPathComponent(dataFileName)
        switch GuestDisk.state(of: target) {
        case .ready:
            return target
        case .unreadable:
            imageLog.error("диск данных есть, но блоки не читаются — не трогаю")
            throw PrepareError.dataDiskUnreadable(target.path)
        case .missing, .empty:
            break
        }
        guard let streamURL = Bundle.main.url(forResource: dataStreamAsset, withExtension: nil),
              let mapURL = Bundle.main.url(forResource: dataMapAsset, withExtension: nil) else {
            throw PrepareError.missingAsset(dataStreamAsset)
        }
        let manifestData = try Data(contentsOf: mapURL)
        guard let manifest = try? JSONDecoder().decode(SparseManifest.self, from: manifestData) else {
            throw PrepareError.corruptManifest
        }

        let reader = try InflateReader(url: streamURL)
        defer { reader.close() }

        // Пустой файл — не removeItem, а запись поверх: тот же inode, и «сброс»
        // не превращается в пересоздание диска.
        if !FileManager.default.fileExists(atPath: target.path) {
            guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
                throw PrepareError.cannotCreate(target.path)
            }
        }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }

        // Сначала задаём полный размер, потом пишем занятые участки по смещениям:
        // всё, что не записано, остаётся дырой и места не занимает.
        try output.truncate(atOffset: UInt64(manifest.size))
        for run in manifest.runs {
            guard run.count == 2 else { throw PrepareError.corruptManifest }
            let offset = run[0], length = run[1]
            try output.seek(toOffset: UInt64(offset))
            var remaining = length
            while remaining > 0 {
                guard let chunk = try reader.read(upTo: Int(min(remaining, 1 << 20))), !chunk.isEmpty else {
                    throw PrepareError.decompressionFailed("поток кончился раньше карты")
                }
                output.write(chunk)
                remaining -= Int64(chunk.count)
            }
        }
        return target
    }

    /// Сколько блоков файл реально занимает: разреженный образ на 64 ГБ
    /// может лежать пустым, и «файл существует» ничего не доказывает.
    private static func allocatedSize(of url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.fileAllocatedSizeKey, .totalFileAllocatedSizeKey]) else {
            return 0
        }
        let size = values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0
        return Int64(size)
    }

    private static func workingDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = base.appendingPathComponent("Guest", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                throw PrepareError.cannotCreate(directory.path)
            }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableDirectory = directory
            try? mutableDirectory.setResourceValues(values)
        }
        return directory
    }

    private struct SparseManifest: Decodable {
        let size: Int64
        let runs: [[Int64]]
    }
}

/// Потоковый inflate поверх zlib.
///
/// libcompression (`Compression.framework`) на этом образе отдавала 76 КБ из
/// двух гигабайт и сообщала конец потока, поэтому распаковка идёт через zlib:
/// поведение совпадает с `python3 -c 'zlib.decompress'`, и его можно проверить
/// на хосте, а не только на телефоне.
final class InflateReader {
    private let input: FileHandle
    private let stream: UnsafeMutablePointer<z_stream>
    private let buffer: UnsafeMutablePointer<UInt8>
    private let bufferSize = 1 << 20
    private var pending = Data()
    private var finished = false
    private var started = false

    init(url: URL) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw GuestImage.PrepareError.cannotCreate(url.path)
        }
        input = handle
        stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
        stream.initialize(to: z_stream())
        buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1 << 20)

        // 15 + 32: окно до 32 КБ и автоматическое распознавание zlib/gzip.
        let status = inflateInit2_(
            stream, 15 + 32, zlibVersion(), Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else {
            throw GuestImage.PrepareError.decompressionFailed("zlib: код \(status)")
        }
        started = true
    }

    deinit {
        if started { inflateEnd(stream) }
        stream.deallocate()
        buffer.deallocate()
        try? input.close()
    }

    func close() {
        try? input.close()
    }

    /// Следующий кусок не длиннее `limit`; nil — поток закончился.
    func read(upTo limit: Int) throws -> Data? {
        while pending.count < limit && !finished {
            try pump()
        }
        if pending.isEmpty { return nil }
        let take = min(limit, pending.count)
        let chunk = Data(pending.prefix(take))
        pending.removeFirst(take)
        return chunk
    }

    private func pump() throws {
        let chunk = input.readData(ofLength: bufferSize)
        if chunk.isEmpty {
            // Вход кончился, а конец потока не объявлен: файл обрезан.
            if !finished {
                throw GuestImage.PrepareError.decompressionFailed(
                    "поток оборван: прочитано \(pending.count) байт на выходе"
                )
            }
            finished = true
            return
        }

        try chunk.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.pointee.next_in = UnsafeMutablePointer(mutating: base)
            stream.pointee.avail_in = uInt(chunk.count)

            while stream.pointee.avail_in > 0 {
                stream.pointee.next_out = buffer
                stream.pointee.avail_out = uInt(bufferSize)

                let status = inflate(stream, Z_NO_FLUSH)
                let produced = bufferSize - Int(stream.pointee.avail_out)
                if produced > 0 {
                    pending.append(buffer, count: produced)
                }
                if status == Z_STREAM_END {
                    finished = true
                    return
                }
                if status != Z_OK && status != Z_BUF_ERROR {
                    throw GuestImage.PrepareError.decompressionFailed("zlib: код \(status)")
                }
                // Дальше не продвинуться: вход исчерпан, выход не появился.
                if stream.pointee.avail_in == 0 && produced == 0 {
                    return
                }
            }
        }
    }
}
