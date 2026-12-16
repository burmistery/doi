import CZlib
import Foundation
import CodecKit
import Ext4Kit
import OCIKit

/// Распаковка OCI-слоя прямо в `fs` снапшота на `images.img` без
/// промежуточного tar-файла: gzip-поток читается кусками, tar разбирается
/// последовательно, содержимое каждого файла пишется в ext4 через
/// `Ext4Volume.writeFile(_:chunks:)`, а sha256 распакованного слоя сверяется
/// с `diff_id` из конфига образа после чтения всего потока.
public enum StreamingLayerExtractor {
    public static func apply(
        volume: Ext4Volume,
        root: String,
        layerURL: URL,
        expectedDiffID: String,
        whiteoutMode: LayerWhiteoutMode = .native
    ) throws -> LayerApplyReport {
        let stream = try DecompressedStream(url: layerURL)
        defer { stream.close() }
        let extractor = StreamingExtraction(volume: volume, root: root, stream: stream, whiteoutMode: whiteoutMode)
        let report = try extractor.run()
        let actual = try stream.finishAndHash()
        let expected = expectedDiffID.hasPrefix("sha256:") ? expectedDiffID : "sha256:\(expectedDiffID)"
        guard actual == expected else {
            throw ContainerdSyncError.layerDiffIDMismatch(
                layer: layerURL.lastPathComponent,
                expected: expected,
                actual: actual
            )
        }
        return report
    }
}

/// Поток распакованных байт слоя с подсчётом sha256 всего потока.
private final class DecompressedStream {
    private let url: URL
    private let handle: FileHandle
    private let gzip: Bool
    private var zstream = z_stream()
    private var initialized = false
    private var eof = false
    private var buffer = Data()
    private var offset = 0
    private var available: Int { buffer.count - offset }
    private var hasher = SHA256.Hasher()
    private var finishedHash: String?

    init(url: URL) throws {
        self.url = url
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw LayerApplyError.unreadableFile(url.path)
        }
        let head = (try? handle.read(upToCount: 4)) ?? Data()
        let bytes = [UInt8](head)
        let isGzip = bytes.count >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B
        let isZstd = bytes.count >= 4 && bytes[0] == 0x28 && bytes[1] == 0xB5 && bytes[2] == 0x2F && bytes[3] == 0xFD
        if isZstd {
            try? handle.close()
            throw LayerApplyError.unsupportedCompression("zstd: слой \(url.lastPathComponent) не распаковывается встроенным zlib")
        }
        gzip = isGzip
        try handle.seek(toOffset: 0)
        if gzip {
            let rc = inflateInit2_(&zstream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            guard rc == Z_OK else {
                try? handle.close()
                throw LayerApplyError.malformedArchive("zlib не инициализируется (\(rc))")
            }
            initialized = true
        }
    }

    func close() {
        if initialized {
            inflateEnd(&zstream)
            initialized = false
        }
        try? handle.close()
    }

    deinit {
        close()
    }

    /// Дочитать распакованный поток до конца и вернуть sha256 всего содержимого.
    func finishAndHash() throws -> String {
        if let finishedHash { return finishedHash }
        while !eof {
            try fill()
        }
        let digest = "sha256:\(hasher.finalizeHex())"
        finishedHash = digest
        return digest
    }

    private func compactBuffer() {
        guard offset > 0 else { return }
        if offset >= buffer.count {
            buffer = Data()
        } else {
            buffer = Data(buffer[offset...])
        }
        offset = 0
    }

    private func fill() throws {
        guard !eof else { return }
        while available < 512 * 1024 && !eof {
            let chunk = try handle.read(upToCount: 256 * 1024) ?? Data()
            if !gzip {
                if chunk.isEmpty {
                    eof = true
                    return
                }
                hasher.update(chunk)
                buffer.append(chunk)
                // Для несжатого слоя одного чтения достаточно: не копим
                // весь слой в памяти, вызывающий вычитывает буфер.
                return
            }
            if chunk.isEmpty {
                throw LayerApplyError.malformedArchive("gzip слоя \(url.lastPathComponent) оборван")
            }
            var input = [UInt8](chunk)
            var output = [UInt8](repeating: 0, count: 256 * 1024)
            var stop = false
            try input.withUnsafeMutableBufferPointer { inputPointer in
                zstream.next_in = inputPointer.baseAddress
                zstream.avail_in = uInt(inputPointer.count)
                while !stop {
                    let produced: Int = try output.withUnsafeMutableBufferPointer { outputPointer in
                        zstream.next_out = outputPointer.baseAddress
                        zstream.avail_out = uInt(outputPointer.count)
                        let rc = inflate(&zstream, Z_NO_FLUSH)
                        let count = outputPointer.count - Int(zstream.avail_out)
                        if count > 0 {
                            let data = Data(outputPointer[0..<count])
                            hasher.update(data)
                            buffer.append(data)
                        }
                        if rc == Z_STREAM_END {
                            stop = true
                            eof = true
                        } else if rc != Z_OK {
                            if rc == Z_BUF_ERROR && count == 0 {
                                stop = true
                            } else {
                                let message = zstream.msg.map { String(cString: $0) } ?? "код \(rc)"
                                throw LayerApplyError.malformedArchive("gzip слоя \(url.lastPathComponent): \(message)")
                            }
                        }
                        return count
                    }
                    if stop { break }
                    if zstream.avail_in == 0 && zstream.avail_out != 0 { break }
                    if produced == 0 && zstream.avail_in == 0 { break }
                }
            }
            if available >= 512 * 1024 {
                break
            }
        }
    }

    private func ensureBuffer(_ count: Int) throws {
        while available < count && !eof {
            try fill()
        }
        if available < count {
            throw LayerApplyError.malformedArchive("слой \(url.lastPathComponent) оборван")
        }
    }

    func readExact(_ count: Int) throws -> Data {
        guard count >= 0 else { throw LayerApplyError.malformedArchive("отрицательная длина чтения") }
        if count == 0 { return Data() }
        try ensureBuffer(count)
        let result = Data(buffer[offset..<(offset + count)])
        offset += count
        if offset >= 512 * 1024 || offset == buffer.count {
            compactBuffer()
        }
        return result
    }

    func readUpTo(_ maxCount: Int) throws -> Data? {
        if available == 0 && !eof {
            try fill()
        }
        if available == 0 {
            return eof ? nil : Data()
        }
        let take = min(maxCount, available)
        let result = Data(buffer[offset..<(offset + take)])
        offset += take
        if offset >= 512 * 1024 || offset == buffer.count {
            compactBuffer()
        }
        return result
    }

    func skip(_ count: Int) throws {
        var left = count
        while left > 0 {
            if available == 0 {
                try fill()
                if available == 0 {
                    if eof { throw LayerApplyError.malformedArchive("слой \(url.lastPathComponent) оборван") }
                    continue
                }
            }
            let take = min(left, available)
            offset += take
            left -= take
        }
        if offset >= 512 * 1024 || offset == buffer.count {
            compactBuffer()
        }
    }
}

private final class StreamingExtraction {
    struct PendingDirectory {
        let path: String
        let mode: Int
        let uid: Int
        let gid: Int
        let mtime: Double
        let xattrs: [String: Data]
    }

    let volume: Ext4Volume
    let root: String
    let stream: DecompressedStream
    let whiteoutMode: LayerWhiteoutMode
    var report = LayerApplyReport()
    var pendingDirectories: [String: PendingDirectory] = [:]
    var directoryOrder: [String] = []
    var globalPax: [String: Data] = [:]
    var nextPax: [String: Data] = [:]
    var nextLongName: String?
    var nextLongLink: String?

    init(volume: Ext4Volume, root: String, stream: DecompressedStream, whiteoutMode: LayerWhiteoutMode) {
        self.volume = volume
        self.root = root
        self.stream = stream
        self.whiteoutMode = whiteoutMode
    }

    func run() throws -> LayerApplyReport {
        try volume.ensureDirectory(root)
        while true {
            let header = try stream.readExact(512)
            if header.allSatisfy({ $0 == 0 }) { break }
            let bytes = [UInt8](header)
            guard let storedChecksum = number(bytes, 148, 8) else {
                throw LayerApplyError.malformedArchive("нет контрольной суммы заголовка")
            }
            var sum = 0
            for i in 0..<512 {
                sum += (148..<156).contains(i) ? 32 : Int(bytes[i])
            }
            guard storedChecksum == sum else {
                throw LayerApplyError.malformedArchive("не сходится контрольная сумма заголовка")
            }
            let typeflag = bytes[156]
            let headerSize = number(bytes, 124, 12) ?? 0
            guard headerSize >= 0 else {
                throw LayerApplyError.malformedArchive("отрицательный размер записи tar")
            }
            var headerName = tarString(bytes, 0, 100)
            if let prefix = optionalTarString(bytes, 345, 155), !prefix.isEmpty {
                headerName = prefix + "/" + headerName
            }
            var linkname = tarString(bytes, 157, 100)
            let mode = number(bytes, 100, 8) ?? 0
            var uid = number(bytes, 108, 8) ?? 0
            var gid = number(bytes, 116, 8) ?? 0
            let headerMtime = number(bytes, 136, 12) ?? 0
            var mtime = Double(headerMtime)
            var size = headerSize
            let paddedPayload = ((headerSize + 511) / 512) * 512

            let pax = globalPax.merging(nextPax) { _, new in new }
            var xattrs: [String: Data] = [:]
            for (key, value) in pax {
                if key == "path" {
                    headerName = String(decoding: value, as: UTF8.self)
                } else if key == "linkpath" {
                    linkname = String(decoding: value, as: UTF8.self)
                } else if key == "size", let text = String(data: value, encoding: .utf8), let parsed = Int(text) {
                    size = parsed
                } else if key == "uid", let text = String(data: value, encoding: .utf8), let parsed = Int(text) {
                    uid = parsed
                } else if key == "gid", let text = String(data: value, encoding: .utf8), let parsed = Int(text) {
                    gid = parsed
                } else if key == "mtime", let text = String(data: value, encoding: .utf8), let parsed = Double(text) {
                    mtime = parsed
                } else if key.hasPrefix("SCHILY.xattr.") {
                    xattrs[String(key.dropFirst("SCHILY.xattr.".count))] = value
                } else if key.hasPrefix("LIBARCHIVE.xattr.") {
                    let name = String(key.dropFirst("LIBARCHIVE.xattr.".count))
                    let text = String(decoding: value, as: UTF8.self)
                    xattrs[name] = Data(base64Encoded: text) ?? value
                }
            }
            if let long = nextLongName {
                headerName = long
                nextLongName = nil
            }
            if let long = nextLongLink {
                linkname = long
                nextLongLink = nil
            }
            nextPax = [:]

            switch typeflag {
            case 120, 103, 76, 75:
                guard size <= 16 << 20 else {
                    throw LayerApplyError.malformedArchive("слишком большой служебный заголовок tar")
                }
                let payload = size > 0 ? try stream.readExact(size) : Data()
                let padding = ((size + 511) / 512) * 512 - size
                if padding > 0 { try stream.skip(padding) }
                let slice = Array(payload)
                switch typeflag {
                case 120:
                    nextPax = parsePax(slice[...])
                case 103:
                    globalPax = parsePax(slice[...])
                case 76:
                    var trimmed = slice
                    while trimmed.last == 0 { trimmed.removeLast() }
                    nextLongName = String(decoding: trimmed, as: UTF8.self)
                default:
                    var trimmed = slice
                    while trimmed.last == 0 { trimmed.removeLast() }
                    nextLongLink = String(decoding: trimmed, as: UTF8.self)
                }
                continue
            default:
                break
            }

            let kind: TarEntryKind
            switch typeflag {
            case 0, 48, 55:
                kind = headerName.hasSuffix("/") ? .directory : .file
            case 49:
                kind = .hardlink
            case 50:
                kind = .symlink
            case 53:
                kind = .directory
            default:
                kind = .other
            }
            let payloadSize = (kind == .file) ? size : 0
            let extraPayload = (kind == .file) ? 0 : size
            let padding = ((payloadSize + 511) / 512) * 512 - payloadSize

            let entry = TarEntry(
                path: headerName,
                kind: kind,
                mode: mode,
                uid: uid,
                gid: gid,
                mtime: mtime,
                linkname: linkname,
                xattrs: xattrs,
                payload: 0..<payloadSize
            )
            try applyEntry(entry, payloadSize: payloadSize, padding: padding, extraPayload: extraPayload)
            _ = paddedPayload
        }
        for path in directoryOrder {
            guard let meta = pendingDirectories[path] else { continue }
            applyDirectoryMetadata(meta)
        }
        return report
    }

    private func applyEntry(_ entry: TarEntry, payloadSize: Int, padding: Int, extraPayload: Int) throws {
        defer {
            // Для записей без содержимого (каталоги, ссылки, whiteout) в
            // архиве может быть ненулевой размер у неизвестного типа — его
            // тоже нужно пропустить, чтобы не сбить разбор tar.
        }
        guard let components = normalize(entry.path) else {
            report.warnings.append(LayerApplyWarning(kind: .unsafePath, path: entry.path))
            try skipEntryPayload(entry: entry, payloadSize: payloadSize, padding: padding, extraPayload: extraPayload)
            return
        }
        guard let name = components.last else {
            report.ignoredEntries += 1
            try skipEntryPayload(entry: entry, payloadSize: payloadSize, padding: padding, extraPayload: extraPayload)
            return
        }
        let parentComponents = Array(components.dropLast())

        if name == ".wh..wh..opq" {
            try applyOpaque(parentComponents: parentComponents, originalPath: entry.path)
            try skipEntryPayload(entry: entry, payloadSize: payloadSize, padding: padding, extraPayload: extraPayload)
            return
        }
        if name.hasPrefix(".wh.") {
            let targetName = String(name.dropFirst(4))
            guard !targetName.isEmpty, !targetName.contains("/") else {
                report.warnings.append(LayerApplyWarning(kind: .unsafePath, path: entry.path))
                try skipEntryPayload(entry: entry, payloadSize: payloadSize, padding: padding, extraPayload: extraPayload)
                return
            }
            try applyWhiteout(parentComponents: parentComponents, targetName: targetName)
            try skipEntryPayload(entry: entry, payloadSize: payloadSize, padding: padding, extraPayload: extraPayload)
            return
        }

        switch entry.kind {
        case .directory:
            try applyDirectory(components: components, entry: entry)
            if extraPayload > 0 { try skipPayload(payloadSize: extraPayload) }
        case .file:
            try applyFile(components: components, entry: entry, payloadSize: payloadSize, padding: padding)
        case .symlink:
            try applySymlink(components: components, entry: entry)
            if extraPayload > 0 { try skipPayload(payloadSize: extraPayload) }
        case .hardlink:
            try applyHardlink(components: components, entry: entry)
            if extraPayload > 0 { try skipPayload(payloadSize: extraPayload) }
        case .other:
            report.ignoredEntries += 1
            report.warnings.append(LayerApplyWarning(
                kind: .unsupportedEntry,
                path: entry.path,
                detail: "unsupported tar entry type"
            ))
            if extraPayload > 0 { try skipPayload(payloadSize: extraPayload) }
        }
    }

    private func skipPayload(payloadSize: Int) throws {
        if payloadSize > 0 { try stream.skip(payloadSize) }
        let padding = ((payloadSize + 511) / 512) * 512 - payloadSize
        if padding > 0 { try stream.skip(padding) }
    }

    private func skipEntryPayload(entry: TarEntry, payloadSize: Int, padding: Int, extraPayload: Int) throws {
        if entry.kind == .file {
            if payloadSize > 0 { try stream.skip(payloadSize) }
            if padding > 0 { try stream.skip(padding) }
        } else if extraPayload > 0 {
            try skipPayload(payloadSize: extraPayload)
        }
    }

    private func applyOpaque(parentComponents: [String], originalPath: String) throws {
        let directory = resolve(parentComponents)
        try volume.ensureDirectory(directory)
        switch whiteoutMode {
        case .native:
            do {
                try volume.setXattr(directory, name: "trusted.overlay.opaque", value: Data("y".utf8))
                report.xattrsApplied += 1
            } catch {
                report.warnings.append(LayerApplyWarning(
                    kind: .xattrFailed,
                    path: originalPath,
                    detail: "trusted.overlay.opaque: \(error)"
                ))
            }
        case .flatten:
            for child in try volume.listDirectory(directory) {
                try removeRecursive(directory + "/" + child.name)
                report.removedEntries += 1
            }
        }
        report.appliedEntries += 1
    }

    private func applyWhiteout(parentComponents: [String], targetName: String) throws {
        let parent = resolve(parentComponents)
        try volume.ensureDirectory(parent)
        let targetPath = parent == "/" ? "/" + targetName : parent + "/" + targetName
        switch whiteoutMode {
        case .flatten:
            if volume.exists(targetPath) {
                try removeRecursive(targetPath)
                report.removedEntries += 1
            }
        case .native:
            if volume.exists(targetPath) {
                try removeRecursive(targetPath)
            }
            try volume.createCharDevice(at: targetPath, major: 0, minor: 0)
            report.appliedEntries += 1
        }
    }

    private func applyDirectory(components: [String], entry: TarEntry) throws {
        let path = resolve(components)
        try ensureParentDirectories(of: components)
        if volume.exists(path) {
            if !volume.isDirectory(path) {
                try removeRecursive(path)
                try volume.mkdir(path)
            }
        } else {
            try volume.mkdir(path)
        }
        if pendingDirectories[path] == nil {
            directoryOrder.append(path)
        }
        pendingDirectories[path] = PendingDirectory(
            path: path,
            mode: entry.mode,
            uid: entry.uid,
            gid: entry.gid,
            mtime: entry.mtime,
            xattrs: entry.xattrs
        )
        report.appliedEntries += 1
    }

    private func applyFile(components: [String], entry: TarEntry, payloadSize: Int, padding: Int) throws {
        let path = resolve(components)
        try ensureParentDirectories(of: components)
        if volume.exists(path) {
            try removeRecursive(path)
        }
        if payloadSize > 0 {
            var remaining = payloadSize
            try volume.writeFile(path, chunks: {
                guard remaining > 0 else { return nil }
                let want = min(remaining, 256 * 1024)
                guard let chunk = try stream.readUpTo(want), !chunk.isEmpty else {
                    throw LayerApplyError.malformedArchive("файл \(entry.path) оборван в слое")
                }
                remaining -= chunk.count
                return chunk
            })
            guard remaining == 0 else {
                throw LayerApplyError.malformedArchive("файл \(entry.path) короче заголовка tar")
            }
            if padding > 0 { try stream.skip(padding) }
        } else {
            try volume.writeFile(path, chunks: { nil })
        }
        report.appliedEntries += 1
        applyMetadata(path: path, entry: entry, allowTimes: true)
    }

    private func applySymlink(components: [String], entry: TarEntry) throws {
        let path = resolve(components)
        try ensureParentDirectories(of: components)
        if volume.exists(path) {
            try removeRecursive(path)
        }
        do {
            try volume.createSymlink(target: entry.linkname, at: path)
        } catch {
            report.warnings.append(LayerApplyWarning(
                kind: .linkFailed,
                path: entry.path,
                detail: "ext4_fsymlink: \(error)"
            ))
            return
        }
        report.appliedEntries += 1
        if entry.uid != 0 || entry.gid != 0 {
            do {
                try volume.setOwner(path, uid: UInt32(truncatingIfNeeded: entry.uid), gid: UInt32(truncatingIfNeeded: entry.gid))
            } catch {
                report.warnings.append(LayerApplyWarning(
                    kind: .ownershipNotApplied,
                    path: entry.path,
                    detail: "\(error)"
                ))
            }
        }
        applyXattrs(path: path, entry: entry)
        do {
            try volume.setTimes(path, mtime: UInt32(clamping: Int(entry.mtime)))
        } catch {
            report.warnings.append(LayerApplyWarning(
                kind: .timestampFailed,
                path: entry.path,
                detail: "\(error)"
            ))
        }
    }

    private func applyHardlink(components: [String], entry: TarEntry) throws {
        let path = resolve(components)
        guard let targetComponents = normalize(entry.linkname), !targetComponents.isEmpty else {
            report.warnings.append(LayerApplyWarning(
                kind: .missingHardlinkTarget,
                path: entry.path,
                detail: entry.linkname
            ))
            return
        }
        let targetPath = resolve(targetComponents)
        guard volume.exists(targetPath) else {
            report.warnings.append(LayerApplyWarning(
                kind: .missingHardlinkTarget,
                path: entry.path,
                detail: entry.linkname
            ))
            return
        }
        try ensureParentDirectories(of: components)
        if volume.exists(path) {
            try removeRecursive(path)
        }
        do {
            try volume.createHardlink(from: targetPath, to: path)
        } catch {
            report.warnings.append(LayerApplyWarning(
                kind: .linkFailed,
                path: entry.path,
                detail: "ext4_flink: \(error)"
            ))
            return
        }
        report.appliedEntries += 1
    }

    private func applyDirectoryMetadata(_ meta: PendingDirectory) {
        guard volume.exists(meta.path) else { return }
        let entry = TarEntry(
            path: meta.path,
            kind: .directory,
            mode: meta.mode,
            uid: meta.uid,
            gid: meta.gid,
            mtime: meta.mtime,
            linkname: "",
            xattrs: meta.xattrs,
            payload: 0..<0
        )
        applyMetadata(path: meta.path, entry: entry, allowTimes: true)
    }

    private func applyMetadata(path: String, entry: TarEntry, allowTimes: Bool) {
        do {
            try volume.setMode(path, mode: entry.mode)
        } catch {
            report.warnings.append(LayerApplyWarning(
                kind: .writeFailed,
                path: entry.path,
                detail: "chmod: \(error)"
            ))
        }
        do {
            try volume.setOwner(
                path,
                uid: UInt32(truncatingIfNeeded: entry.uid),
                gid: UInt32(truncatingIfNeeded: entry.gid)
            )
        } catch {
            report.warnings.append(LayerApplyWarning(
                kind: .ownershipNotApplied,
                path: entry.path,
                detail: "\(error)"
            ))
        }
        applyXattrs(path: path, entry: entry)
        if allowTimes {
            do {
                try volume.setTimes(path, mtime: UInt32(clamping: Int(entry.mtime)))
            } catch {
                report.warnings.append(LayerApplyWarning(
                    kind: .timestampFailed,
                    path: entry.path,
                    detail: "\(error)"
                ))
            }
        }
    }

    private func applyXattrs(path: String, entry: TarEntry) {
        for (name, value) in entry.xattrs.sorted(by: { $0.key < $1.key }) {
            do {
                try volume.setXattr(path, name: name, value: value)
                report.xattrsApplied += 1
            } catch {
                report.warnings.append(LayerApplyWarning(
                    kind: .xattrFailed,
                    path: entry.path,
                    detail: "\(name): \(error)"
                ))
            }
        }
    }

    private func normalize(_ raw: String) -> [String]? {
        if raw.utf8.contains(0) { return nil }
        if raw.hasPrefix("/") { return nil }
        var components: [String] = []
        for part in raw.split(separator: "/", omittingEmptySubsequences: true) {
            let piece = String(part)
            if piece == "." { continue }
            if piece == ".." { return nil }
            components.append(piece)
        }
        return components
    }

    private func resolve(_ components: [String]) -> String {
        let relative = components.joined(separator: "/")
        if root == "/" {
            return relative.isEmpty ? "/" : "/" + relative
        }
        return relative.isEmpty ? root : root + "/" + relative
    }

    private func ensureParentDirectories(of components: [String]) throws {
        guard components.count > 1 else { return }
        var current = root
        for component in components.dropLast() {
            current = current == "/" ? "/" + component : current + "/" + component
            if !volume.exists(current) {
                try volume.mkdir(current)
            } else if !volume.isDirectory(current) {
                try removeRecursive(current)
                try volume.mkdir(current)
            }
        }
    }

    private func removeRecursive(_ path: String) throws {
        guard volume.exists(path) else { return }
        if volume.isDirectory(path) {
            for child in try volume.listDirectory(path) {
                try removeRecursive(path == "/" ? "/" + child.name : path + "/" + child.name)
            }
            try volume.removeDirectory(path)
        } else {
            try volume.remove(path)
        }
    }

    private func parsePax(_ slice: ArraySlice<UInt8>) -> [String: Data] {
        let bytes = Array(slice)
        var result: [String: Data] = [:]
        var index = 0
        while index < bytes.count {
            var j = index
            while j < bytes.count, bytes[j] >= 48, bytes[j] <= 57 {
                j += 1
            }
            guard j < bytes.count, bytes[j] == 32, j > index,
                  let length = Int(String(decoding: bytes[index..<j], as: UTF8.self)),
                  length > 0 else { break }
            let recordEnd = min(index + length, bytes.count)
            let start = j + 1
            guard start < recordEnd else { break }
            var end = recordEnd
            if end > start, bytes[end - 1] == 10 { end -= 1 }
            if let eq = bytes[start..<end].firstIndex(of: 61) {
                let key = String(decoding: bytes[start..<eq], as: UTF8.self)
                result[key] = Data(bytes[(eq + 1)..<end])
            }
            index = recordEnd
        }
        return result
    }

    private func tarString(_ bytes: [UInt8], _ start: Int, _ length: Int) -> String {
        var end = start
        let limit = min(start + length, bytes.count)
        while end < limit, bytes[end] != 0 {
            end += 1
        }
        return String(decoding: bytes[start..<end], as: UTF8.self)
    }

    private func optionalTarString(_ bytes: [UInt8], _ start: Int, _ length: Int) -> String? {
        let value = tarString(bytes, start, length)
        return value.isEmpty ? nil : value
    }

    private func number(_ bytes: [UInt8], _ start: Int, _ length: Int) -> Int? {
        guard start < bytes.count else { return nil }
        if bytes[start] & 0x80 != 0 {
            var value = 0
            for i in (start + 1)..<min(start + length, bytes.count) {
                value = (value << 8) | Int(bytes[i])
            }
            return value
        }
        var text = ""
        for i in start..<min(start + length, bytes.count) {
            let c = bytes[i]
            if c >= 48, c <= 55 {
                text.append(Character(UnicodeScalar(c)))
            } else if c == 0 || c == 32 {
                if !text.isEmpty { break }
            } else {
                if text.isEmpty { continue }
                break
            }
        }
        if text.isEmpty { return nil }
        return Int(text, radix: 8)
    }
}
