import Compression
import Foundation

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

        var description: String {
            switch self {
            case .missingAsset(let name):
                return "в бандле нет \(name)"
            case .cannotCreate(let path):
                return "не удалось создать \(path)"
            case .decompressionFailed(let reason):
                return "не удалось распаковать образ среды: \(reason)"
            case .corruptManifest:
                return "карта диска данных повреждена"
            }
        }
    }

    static let diskFileName = "guest.img"
    static let dataFileName = "docker-data.img"
    static let compressedAsset = "guest.img.zlib"
    static let dataStreamAsset = "data.img.zlib"
    static let dataMapAsset = "data.img.map.json"
    static let kernelAsset = "vmlinuz"

    static func kernelURL() throws -> URL {
        guard let url = Bundle.main.url(forResource: kernelAsset, withExtension: nil) else {
            throw PrepareError.missingAsset(kernelAsset)
        }
        return url
    }

    /// Системный образ, распакованный в Application Support.
    static func diskURL() throws -> URL {
        let directory = try workingDirectory()
        let target = directory.appendingPathComponent(diskFileName)
        if FileManager.default.fileExists(atPath: target.path) {
            return target
        }
        guard let source = Bundle.main.url(forResource: compressedAsset, withExtension: nil) else {
            throw PrepareError.missingAsset(compressedAsset)
        }
        let reader = try InflateReader(url: source)
        defer { reader.close() }

        guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
            throw PrepareError.cannotCreate(target.path)
        }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }

        while let chunk = try reader.read(upTo: 1 << 20), !chunk.isEmpty {
            output.write(chunk)
        }
        return target
    }

    /// Диск данных: разреженный файл с уже готовой ext4.
    static func dataDiskURL() throws -> URL {
        let directory = try workingDirectory()
        let target = directory.appendingPathComponent(dataFileName)
        if FileManager.default.fileExists(atPath: target.path) {
            return target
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

        guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
            throw PrepareError.cannotCreate(target.path)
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

/// Потоковый inflate поверх zlib: держит небольшой буфер и отдаёт ровно
/// столько байт, сколько попросили, чтобы не съесть начало следующего участка.
final class InflateReader {
    private let input: FileHandle
    private let stream: UnsafeMutablePointer<compression_stream>
    private let buffer: UnsafeMutablePointer<UInt8>
    private let bufferSize = 1 << 20
    private var pending = Data()
    private var finished = false

    init(url: URL) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw GuestImage.PrepareError.cannotCreate(url.path)
        }
        input = handle
        stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            == COMPRESSION_STATUS_OK else {
            throw GuestImage.PrepareError.decompressionFailed("не удалось инициализировать декодер")
        }
    }

    deinit {
        compression_stream_destroy(stream)
        stream.deallocate()
        buffer.deallocate()
        try? input.close()
    }

    func close() {
        try? input.close()
    }

    /// Возвращает следующий кусок не длиннее `limit`; пустой Data — конец потока.
    func read(upTo limit: Int) throws -> Data? {
        while pending.count < limit && !finished {
            try pump()
        }
        if pending.isEmpty { return nil }
        let take = min(limit, pending.count)
        let chunk = pending.prefix(take)
        pending.removeFirst(take)
        return Data(chunk)
    }

    private func pump() throws {
        let chunk = input.readData(ofLength: bufferSize)
        if chunk.isEmpty {
            finished = true
            return
        }
        try chunk.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.pointee.src_ptr = base
            stream.pointee.src_size = chunk.count

            while stream.pointee.src_size > 0 {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = bufferSize
                let status = compression_stream_process(stream, 0)
                let produced = bufferSize - stream.pointee.dst_size
                if produced > 0 {
                    pending.append(buffer, count: produced)
                }
                if status == COMPRESSION_STATUS_END {
                    finished = true
                    return
                }
                if status == COMPRESSION_STATUS_ERROR {
                    throw GuestImage.PrepareError.decompressionFailed("поток zlib повреждён")
                }
            }
        }
    }
}
