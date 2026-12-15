import CZlib
import Foundation

public enum ZlibError: Error, CustomStringConvertible {
    case initFailed(Int32)
    case deflateFailed(Int32)
    case inflateFailed(Int32)
    case truncated
    case fileFailed(String)

    public var description: String {
        switch self {
        case .initFailed(let code): return "zlib: не инициализируется (код \(code))"
        case .deflateFailed(let code): return "zlib: ошибка сжатия (код \(code))"
        case .inflateFailed(let code): return "zlib: ошибка распаковки (код \(code))"
        case .truncated: return "zlib: поток оборван"
        case .fileFailed(let path): return "zlib: не открывается файл \(path)"
        }
    }
}

public enum Zlib {
    public static let bufferSize = 1 << 20
}

/// Сжатие в zlib-поток (один поток на файл, максимальный уровень).
public final class ZlibDeflater {
    private var stream = z_stream()
    private let handle: FileHandle
    private var output: [UInt8]
    private var started = false
    private var finished = false

    public init(url: URL) throws {
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: url) else {
            throw ZlibError.fileFailed(url.path)
        }
        self.handle = handle
        self.output = [UInt8](repeating: 0, count: Zlib.bufferSize)
    }

    public func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        try ensureStarted()
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(raw.count)
            try drain(finish: false)
        }
    }

    public func finish() throws {
        try ensureStarted()
        try drain(finish: true)
        deflateEnd(&stream)
        finished = true
        try? handle.close()
    }

    private func ensureStarted() throws {
        guard !started else { return }
        let rc = deflateInit_(&stream, Z_BEST_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard rc == Z_OK else { throw ZlibError.initFailed(rc) }
        started = true
    }

    private func drain(finish: Bool) throws {
        try output.withUnsafeMutableBufferPointer { buffer in
            while true {
                stream.next_out = buffer.baseAddress
                stream.avail_out = uInt(buffer.count)
                let rc = deflate(&stream, finish ? Z_FINISH : Z_NO_FLUSH)
                if rc == Z_STREAM_ERROR {
                    throw ZlibError.deflateFailed(rc)
                }
                let produced = buffer.count - Int(stream.avail_out)
                if produced > 0 {
                    handle.write(Data(buffer[0..<produced]))
                }
                if finish {
                    if rc == Z_STREAM_END { break }
                } else if stream.avail_in == 0 {
                    break
                }
            }
        }
    }

    deinit {
        if started && !finished {
            deflateEnd(&stream)
            try? handle.close()
        }
    }
}

/// Распаковка zlib-потока по частям.
public final class ZlibReader {
    private var stream = z_stream()
    private let handle: FileHandle
    private var input: [UInt8]
    private var output: [UInt8]
    private var inputExhausted = false
    private var ended = false

    public init(url: URL) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw ZlibError.fileFailed(url.path)
        }
        self.handle = handle
        self.input = [UInt8](repeating: 0, count: Zlib.bufferSize)
        self.output = [UInt8](repeating: 0, count: Zlib.bufferSize)
        let rc = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard rc == Z_OK else { throw ZlibError.initFailed(rc) }
    }

    public var streamEnded: Bool { ended }

    /// Читает до `count` байт распакованного потока. Пустой результат — конец.
    public func read(upTo count: Int) throws -> Data {
        guard count > 0, !ended else { return Data() }
        var result = Data()
        result.reserveCapacity(min(count, Zlib.bufferSize))
        var stalls = 0
        while result.count < count, !ended {
            if stream.avail_in == 0, !inputExhausted {
                try refill()
            }
            let want = min(output.count, count - result.count)
            var produced = 0
            var rc: Int32 = Z_OK
            output.withUnsafeMutableBufferPointer { buffer in
                stream.next_out = buffer.baseAddress
                stream.avail_out = uInt(want)
                rc = inflate(&stream, Z_NO_FLUSH)
                produced = want - Int(stream.avail_out)
                if produced > 0 {
                    result.append(contentsOf: buffer[0..<produced])
                }
            }
            switch rc {
            case Z_STREAM_END:
                ended = true
            case Z_OK:
                if produced == 0 {
                    stalls += 1
                    if inputExhausted, stream.avail_in == 0 {
                        throw ZlibError.truncated
                    }
                    if stalls > 2 {
                        throw ZlibError.truncated
                    }
                } else {
                    stalls = 0
                }
            case Z_BUF_ERROR:
                if produced == 0, inputExhausted, stream.avail_in == 0 {
                    throw ZlibError.truncated
                }
            default:
                throw ZlibError.inflateFailed(rc)
            }
        }
        return result
    }

    /// Дочитывает поток до конца и требует, чтобы он был целым.
    public func expectEnd() throws {
        while !ended {
            let piece = try read(upTo: Zlib.bufferSize)
            if piece.isEmpty, !ended {
                throw ZlibError.truncated
            }
        }
    }

    private func refill() throws {
        let data = try handle.read(upToCount: input.count) ?? Data()
        if data.isEmpty {
            inputExhausted = true
            return
        }
        input.withUnsafeMutableBufferPointer { buffer in
            data.copyBytes(to: buffer, count: min(data.count, buffer.count))
            stream.next_in = buffer.baseAddress
        }
        stream.avail_in = uInt(data.count)
    }

    deinit {
        inflateEnd(&stream)
        try? handle.close()
    }
}

public enum ZlibFile {
    /// Разжимает zlib-файл целиком в файл. Возвращает размер результата.
    @discardableResult
    public static func inflate(from source: URL, to destination: URL, progress: ((Int64) -> Void)? = nil) throws -> Int64 {
        let reader = try ZlibReader(url: source)
        let manager = FileManager.default
        if manager.fileExists(atPath: destination.path) {
            try manager.removeItem(at: destination)
        }
        _ = manager.createFile(atPath: destination.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: destination) else {
            throw ZlibError.fileFailed(destination.path)
        }
        defer { try? handle.close() }
        var total: Int64 = 0
        while true {
            let piece = try reader.read(upTo: Zlib.bufferSize)
            if piece.isEmpty { break }
            handle.write(piece)
            total += Int64(piece.count)
            progress?(total)
        }
        return total
    }
}
