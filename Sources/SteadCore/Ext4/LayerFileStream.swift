import CZlib
import Foundation

/// Потоковая распаковка слоёв OCI с диска: gzip-поток читается кусками по
/// 256 КиБ и пишется во временный файл, поэтому слой в гигабайты не попадает
/// в память целиком. Возвращает sha256 распакованного содержимого (`diff_id`),
/// который вызывающий обязан сверить с конфигом образа.
public enum LayerFileStream {
    public enum Error: Swift.Error, Equatable, CustomStringConvertible {
        case unreadable(String)
        case corrupt(String)
        case truncated(String)

        public var description: String {
            switch self {
            case .unreadable(let path): return "слой не читается: \(path)"
            case .corrupt(let reason): return "слой повреждён: \(reason)"
            case .truncated(let reason): return "слой оборван: \(reason)"
            }
        }
    }

    /// Первые четыре байта файла: по ним определяется сжатие слоя.
    public static func prefix(of source: URL, count: Int = 4) throws -> [UInt8] {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: source)
        } catch {
            throw Error.unreadable(source.path)
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: count) ?? Data()
        return [UInt8](data)
    }

    /// Распаковать один gzip-поток в `target`, не держа слой в памяти.
    /// Возвращает `sha256:<hex>` распакованных байт.
    public static func gunzip(from source: URL, to target: URL) throws -> String {
        let input: FileHandle
        do {
            input = try FileHandle(forReadingFrom: source)
        } catch {
            throw Error.unreadable(source.path)
        }
        defer { try? input.close() }
        let head = try input.read(upToCount: 2) ?? Data()
        let magic = [UInt8](head)
        guard magic.count == 2, magic[0] == 0x1F, magic[1] == 0x8B else {
            throw Error.corrupt("\(source.lastPathComponent): нет заголовка gzip")
        }
        try input.seek(toOffset: 0)

        let manager = FileManager.default
        try? manager.removeItem(at: target)
        guard manager.createFile(atPath: target.path, contents: nil) else {
            throw Error.unreadable(target.path)
        }
        let output: FileHandle
        do {
            output = try FileHandle(forWritingTo: target)
        } catch {
            throw Error.unreadable(target.path)
        }
        defer { try? output.close() }

        var stream = z_stream()
        let initRC = inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initRC == Z_OK else {
            throw Error.corrupt("zlib не инициализируется (\(initRC))")
        }
        defer { inflateEnd(&stream) }

        let inputChunk = 256 * 1024
        let outputChunk = 256 * 1024
        var inputBuffer = [UInt8](repeating: 0, count: inputChunk)
        var outputBuffer = [UInt8](repeating: 0, count: outputChunk)
        var hasher = SHA256.Hasher()
        var reachedEnd = false

        while !reachedEnd {
            let chunk = try input.read(upToCount: inputChunk) ?? Data()
            if chunk.isEmpty { break }
            chunk.copyBytes(to: &inputBuffer, count: chunk.count)

            try inputBuffer.withUnsafeMutableBufferPointer { inputPointer in
                stream.next_in = inputPointer.baseAddress
                stream.avail_in = uInt(chunk.count)
                while true {
                    let rc: Int32 = try outputBuffer.withUnsafeMutableBufferPointer { outputPointer in
                        stream.next_out = outputPointer.baseAddress
                        stream.avail_out = uInt(outputPointer.count)
                        let code = inflate(&stream, Z_NO_FLUSH)
                        let produced = outputPointer.count - Int(stream.avail_out)
                        if produced > 0 {
                            let data = Data(outputPointer[0..<produced])
                            hasher.update(data)
                            try output.write(contentsOf: data)
                        }
                        return code
                    }
                    if rc == Z_STREAM_END {
                        reachedEnd = true
                        break
                    }
                    if rc != Z_OK {
                        let message = stream.msg.map { String(cString: $0) } ?? "код \(rc)"
                        throw Error.corrupt(message)
                    }
                    if stream.avail_in == 0 && stream.avail_out != 0 {
                        break
                    }
                }
            }
            if reachedEnd { break }
        }
        guard reachedEnd else {
            throw Error.truncated("gzip-поток \(source.lastPathComponent) не закончился")
        }
        try output.synchronize()
        return "sha256:\(hasher.finalizeHex())"
    }
}
