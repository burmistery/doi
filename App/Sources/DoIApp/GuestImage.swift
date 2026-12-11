import Compression
import Foundation

/// Готовит гостевую среду: ядро берётся из бандла, диск распаковывается один раз.
///
/// Диск — образ ext4 с Alpine и `dockerd`. В бандле он лежит сжатым (zlib),
/// потому что 4 ГБ распакованного образа в пакете недопустимы: приложение
/// распаковывает его в Application Support при первом запуске и дальше работает
/// с ним напрямую, как с обычным файлом.
enum GuestImage {
    enum PrepareError: Error, CustomStringConvertible {
        case missingAsset(String)
        case cannotCreate(String)
        case decompressionFailed(String)

        var description: String {
            switch self {
            case .missingAsset(let name):
                return "в бандле нет \(name)"
            case .cannotCreate(let path):
                return "не удалось создать \(path)"
            case .decompressionFailed(let reason):
                return "не удалось распаковать образ среды: \(reason)"
            }
        }
    }

    static let diskFileName = "guest.img"
    static let compressedAsset = "guest.img.zlib"
    static let kernelAsset = "vmlinuz"

    static func kernelURL() throws -> URL {
        guard let url = Bundle.main.url(forResource: kernelAsset, withExtension: nil) else {
            throw PrepareError.missingAsset(kernelAsset)
        }
        return url
    }

    /// Возвращает путь к распакованному диску, готовому к загрузке.
    static func diskURL() throws -> URL {
        let directory = try workingDirectory()
        let target = directory.appendingPathComponent(diskFileName)
        if FileManager.default.fileExists(atPath: target.path) {
            return target
        }
        if let plain = Bundle.main.url(forResource: "guest", withExtension: "img") {
            try FileManager.default.copyItem(at: plain, to: target)
            return target
        }
        guard let source = Bundle.main.url(forResource: compressedAsset, withExtension: nil) else {
            throw PrepareError.missingAsset(compressedAsset)
        }
        try decompress(from: source, to: target)
        return target
    }

    /// Сколько места занимает готовая среда — для проверки перед распаковкой.
    static func requiredSpaceBytes() -> Int64 {
        guard let source = Bundle.main.url(forResource: compressedAsset, withExtension: nil),
              let attributes = try? FileManager.default.attributesOfItem(atPath: source.path),
              let size = attributes[.size] as? NSNumber else {
            return 0
        }
        // Распакованный образ заметно больше сжатого: держим запас в четыре раза.
        return size.int64Value * 4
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

    /// Потоковая распаковка: 4 ГБ в память не поднимаем, идём блоками по 1 МиБ.
    private static func decompress(from source: URL, to target: URL) throws {
        guard let input = try? FileHandle(forReadingFrom: source) else {
            throw PrepareError.cannotCreate(source.path)
        }
        defer { try? input.close() }

        guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
            throw PrepareError.cannotCreate(target.path)
        }
        guard let output = try? FileHandle(forWritingTo: target) else {
            throw PrepareError.cannotCreate(target.path)
        }
        defer { try? output.close() }

        let streamPointer = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPointer.deallocate() }

        guard compression_stream_init(streamPointer, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            == COMPRESSION_STATUS_OK else {
            throw PrepareError.decompressionFailed("не удалось инициализировать декодер")
        }
        defer { compression_stream_destroy(streamPointer) }

        let chunkSize = 1 << 20
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { destination.deallocate() }

        var finished = false
        while !finished {
            let chunk = input.readData(ofLength: chunkSize)
            if chunk.isEmpty { break }

            try chunk.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                guard let base = buffer.bindMemory(to: UInt8.self).baseAddress else { return }
                streamPointer.pointee.src_ptr = base
                streamPointer.pointee.src_size = chunk.count

                while streamPointer.pointee.src_size > 0 {
                    streamPointer.pointee.dst_ptr = destination
                    streamPointer.pointee.dst_size = chunkSize

                    let status = compression_stream_process(streamPointer, 0)
                    let produced = chunkSize - streamPointer.pointee.dst_size
                    if produced > 0 {
                        output.write(Data(bytes: destination, count: produced))
                    }
                    switch status {
                    case COMPRESSION_STATUS_END:
                        finished = true
                        return
                    case COMPRESSION_STATUS_ERROR:
                        throw PrepareError.decompressionFailed("поток zlib повреждён")
                    default:
                        continue
                    }
                }
            }
        }

        // Финальный проход выталкивает хвост потока.
        while !finished {
            streamPointer.pointee.src_ptr = UnsafePointer(destination)
            streamPointer.pointee.src_size = 0
            streamPointer.pointee.dst_ptr = destination
            streamPointer.pointee.dst_size = chunkSize

            let status = compression_stream_process(streamPointer, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            let produced = chunkSize - streamPointer.pointee.dst_size
            if produced > 0 {
                output.write(Data(bytes: destination, count: produced))
            }
            if status == COMPRESSION_STATUS_END || produced == 0 {
                finished = true
            }
        }
    }
}
