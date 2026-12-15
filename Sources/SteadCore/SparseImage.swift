import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if canImport(Darwin)
private let seekDataFlag = Int32(4)
private let seekHoleFlag = Int32(3)
#else
private let seekDataFlag = Int32(3)
private let seekHoleFlag = Int32(4)
#endif

public enum SparseImageError: Error, CustomStringConvertible {
    case openFailed(String, Int32)
    case readFailed(String, Int32)
    case writeFailed(String, Int32)
    case badMap(String)
    case truncated(String)

    public var description: String {
        switch self {
        case .openFailed(let path, let code): return "не открывается образ \(path) (код \(code))"
        case .readFailed(let path, let code): return "не читается образ \(path) (код \(code))"
        case .writeFailed(let path, let code): return "не пишется образ \(path) (код \(code))"
        case .badMap(let why): return "карта разреженного образа испорчена: \(why)"
        case .truncated(let why): return "поток разреженного образа оборван: \(why)"
        }
    }
}

/// Карта занятых участков образа: `runs` — пары `[смещение, длина]` в байтах,
/// в том порядке, в каком они лежат в zlib-потоке. Формат совпадает с
/// `scripts/pack-sparse.py` (`data.img.map.json`).
public struct SparseMap: Codable, Equatable, Sendable {
    public struct Extent: Equatable, Sendable {
        public let offset: Int64
        public let length: Int64
    }

    public var size: Int64
    public var blockSize: Int
    public var runs: [[Int64]]

    enum CodingKeys: String, CodingKey {
        case size
        case blockSize = "block_size"
        case runs
    }

    public init(size: Int64, blockSize: Int = 4096, runs: [[Int64]]) {
        self.size = size
        self.blockSize = blockSize
        self.runs = runs
    }

    public var extents: [Extent] {
        runs.compactMap { run in
            guard run.count == 2, run[0] >= 0, run[1] > 0 else { return nil }
            return Extent(offset: run[0], length: run[1])
        }
    }

    public var totalLength: Int64 {
        extents.reduce(0) { $0 + $1.length }
    }

    public func validate() throws {
        guard size > 0 else { throw SparseImageError.badMap("нулевой размер образа") }
        guard extents.count == runs.count else {
            throw SparseImageError.badMap("участок не из двух чисел или пустой")
        }
        var previousEnd: Int64 = 0
        for extent in extents {
            guard extent.offset >= 0, extent.length > 0 else {
                throw SparseImageError.badMap("отрицательное смещение или длина")
            }
            guard extent.offset >= previousEnd else {
                throw SparseImageError.badMap("участки перекрываются или идут не по порядку")
            }
            guard extent.offset + extent.length <= size else {
                throw SparseImageError.badMap("участок за пределами образа")
            }
            previousEnd = extent.offset + extent.length
        }
    }
}

/// Разреженный образ: zlib-поток занятых участков + карта.
///
/// Так на устройстве хранится и шаблон диска данных, и снимок диска данных
/// внутри золотого снапшота: нулевые участки многогигабайтного образа не
/// читаются и не пишутся.
public enum SparseImage {
    public static let chunkSize = 1 << 20
    private static let progressStep: Int64 = 256 << 20

    /// Сжимает образ: в поток попадают только ненулевые участки (кусками по 1 МиБ).
    @discardableResult
    public static func pack(
        image: URL,
        stream: URL,
        map: URL,
        progress: ((Int64, Int64) -> Void)? = nil
    ) throws -> SparseMap {
        let attributes = try FileManager.default.attributesOfItem(atPath: image.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw SparseImageError.badMap("пустой образ") }
        let reader = open(image.path, O_RDONLY)
        guard reader >= 0 else { throw SparseImageError.openFailed(image.path, errno) }
        defer { close(reader) }

        var runs: [[Int64]] = []
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        let zeros = [UInt8](repeating: 0, count: chunkSize)
        let ranges = try scanRanges(descriptor: reader, path: image.path, size: size)
        let totalScan = ranges.reduce(Int64(0)) { $0 + ($1.upperBound - $1.lowerBound) }
        var scanned: Int64 = 0
        var nextProgress = progressStep
        for range in ranges {
            var offset = range.lowerBound
            while offset < range.upperBound {
                let want = Int(min(Int64(chunkSize), range.upperBound - offset))
                let got = buffer.withUnsafeMutableBufferPointer { buf in
                    pread(reader, buf.baseAddress, want, off_t(offset))
                }
                if got < 0 { throw SparseImageError.readFailed(image.path, errno) }
                if got == 0 { break }
                let nonZero = buffer.withUnsafeBytes { raw in
                    zeros.withUnsafeBytes { zeroRaw in
                        memcmp(raw.baseAddress!, zeroRaw.baseAddress!, got) != 0
                    }
                }
                if nonZero {
                    if let last = runs.last, last[0] + last[1] == offset {
                        runs[runs.count - 1][1] += Int64(got)
                    } else {
                        runs.append([offset, Int64(got)])
                    }
                }
                offset += Int64(got)
                scanned += Int64(got)
                if scanned >= nextProgress {
                    progress?(scanned, totalScan)
                    nextProgress = scanned + progressStep
                }
            }
        }
        let result = SparseMap(size: size, runs: runs)

        let deflater = try ZlibDeflater(url: stream)
        for extent in result.extents {
            var position = extent.offset
            var remaining = extent.length
            while remaining > 0 {
                let want = Int(min(Int64(chunkSize), remaining))
                let got = buffer.withUnsafeMutableBufferPointer { buf in
                    pread(reader, buf.baseAddress, want, off_t(position))
                }
                if got < 0 { throw SparseImageError.readFailed(image.path, errno) }
                if got == 0 { throw SparseImageError.truncated("образ кончился раньше карты") }
                try deflater.write(Data(buffer[0..<got]))
                position += Int64(got)
                remaining -= Int64(got)
            }
        }
        try deflater.finish()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(result).write(to: map, options: .atomic)
        return result
    }

    public static func unpack(
        stream: URL,
        map: URL,
        image: URL,
        progress: ((Int64, Int64) -> Void)? = nil
    ) throws {
        let decoded = try JSONDecoder().decode(SparseMap.self, from: Data(contentsOf: map))
        try unpack(stream: stream, map: decoded, image: image, progress: progress)
    }

    public static func unpack(
        stream: URL,
        map: SparseMap,
        image: URL,
        progress: ((Int64, Int64) -> Void)? = nil
    ) throws {
        try map.validate()
        let descriptor = open(image.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard descriptor >= 0 else { throw SparseImageError.openFailed(image.path, errno) }
        defer { close(descriptor) }
        guard ftruncate(descriptor, off_t(map.size)) == 0 else {
            throw SparseImageError.writeFailed(image.path, errno)
        }
        let reader = try ZlibReader(url: stream)
        let total = map.totalLength
        var written: Int64 = 0
        var nextProgress = progressStep
        for extent in map.extents {
            var position = extent.offset
            var remaining = extent.length
            while remaining > 0 {
                let piece = try reader.read(upTo: Int(min(remaining, Int64(chunkSize))))
                if piece.isEmpty {
                    throw SparseImageError.truncated("поток кончился раньше карты")
                }
                try piece.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    guard var pointer = raw.baseAddress else { return }
                    var offset = position
                    var left = raw.count
                    while left > 0 {
                        let done = pwrite(descriptor, pointer, left, off_t(offset))
                        if done <= 0 { throw SparseImageError.writeFailed(image.path, errno) }
                        left -= done
                        offset += Int64(done)
                        pointer = pointer.advanced(by: done)
                    }
                }
                position += Int64(piece.count)
                remaining -= Int64(piece.count)
                written += Int64(piece.count)
                if written >= nextProgress {
                    progress?(written, total)
                    nextProgress = written + progressStep
                }
            }
        }
        try reader.expectEnd()
    }

    /// Возвращает диапазоны файла, где вообще могут быть данные, выровненные по
    /// 1 МиБ. На поддерживающих файловых системах (APFS, ext4) дыры пропускаются
    /// через SEEK_DATA/SEEK_HOLE; если файловая система их не понимает — читаем
    /// весь образ. Сами диапазоны всё равно проверяются на ненулевые куски.
    private static func scanRanges(descriptor: Int32, path: String, size: Int64) throws -> [Range<Int64>] {
        var allocated: [Range<Int64>] = []
        var position: Int64 = 0
        while position < size {
            let data = lseek(descriptor, off_t(position), seekDataFlag)
            if data < 0 {
                let code = errno
                if code == ENXIO { break }
                if code == EINVAL || code == ENOTSUP || code == ENOSYS {
                    return [0..<size]
                }
                throw SparseImageError.readFailed(path, code)
            }
            let start = Int64(data)
            if start >= size { break }
            let hole = lseek(descriptor, off_t(start), seekHoleFlag)
            let end: Int64
            if hole < 0 {
                let code = errno
                if code == ENXIO {
                    end = size
                } else if code == EINVAL || code == ENOTSUP || code == ENOSYS {
                    return [0..<size]
                } else {
                    throw SparseImageError.readFailed(path, code)
                }
            } else {
                end = min(Int64(hole), size)
            }
            guard end > start else { return [0..<size] }
            allocated.append(start..<end)
            position = end
        }

        var ranges: [Range<Int64>] = []
        let chunk = Int64(chunkSize)
        for range in allocated {
            let start = (range.lowerBound / chunk) * chunk
            let end = min(size, ((range.upperBound - 1) / chunk + 1) * chunk)
            if let last = ranges.last, start <= last.upperBound {
                ranges[ranges.count - 1] = last.lowerBound..<max(last.upperBound, end)
            } else {
                ranges.append(start..<end)
            }
        }
        return ranges
    }
}
