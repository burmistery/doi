// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import CISO
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Сборка `Store/oci.iso` из OCI-расклада (`Store/oci`).
///
/// Писатель — C-функция `ciso_write` (ISO 9660 Level 3, только primary tree:
/// Linux iso9660 в режиме `map=normal` отдаёт имена нижним регистром без
/// суффикса `;1`, поэтому гостю видны `index.json`, `oci-layout` и
/// `blobs/sha256/<hex>`). Образ пишется потоково во временный файл и
/// переименовывается атомарно: оборванная сборка не оставляет битый `oci.iso`.
/// Если хеш набора файлов не изменился, образ не пересобирается.
public struct ImageISO: Sendable {
    public static let fileName = "oci.iso"
    public static let stampFileName = "oci.iso.stamp"

    public let layout: ImageLayout

    public init(layout: ImageLayout) {
        self.layout = layout
    }

    public var isoURL: URL {
        layout.root.deletingLastPathComponent().appendingPathComponent(Self.fileName)
    }

    public var stampURL: URL {
        layout.root.deletingLastPathComponent().appendingPathComponent(Self.stampFileName)
    }

    /// Хеш текущего набора файлов расклада (`oci-layout`, `index.json`,
    /// `blobs/sha256/*`) или `nil`, если расклада ещё нет.
    public func currentStamp() -> String? {
        guard let files = try? collectFiles(), !files.isEmpty else { return nil }
        return stamp(for: files)
    }

    /// Собирает ISO, если его нет или хеш набора изменился. Возвращает URL
    /// готового образа; `nil` — в раскладе нет образов, образ удалён.
    @discardableResult
    public func buildIfNeeded() throws -> URL? {
        let files = try collectFiles()
        guard !files.isEmpty else {
            try? FileManager.default.removeItem(at: isoURL)
            try? FileManager.default.removeItem(at: stampURL)
            return nil
        }
        let stamp = stamp(for: files)
        let existingSize = (try? isoURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if let saved = try? String(contentsOf: stampURL, encoding: .utf8),
           saved.trimmingCharacters(in: .whitespacesAndNewlines) == stamp,
           existingSize > 0 {
            return isoURL
        }

        let fm = FileManager.default
        try fm.createDirectory(at: isoURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tempURL = isoURL.deletingLastPathComponent()
            .appendingPathComponent(".oci.iso.\(UUID().uuidString).tmp")
        let writeContext = try ISOWriteContext(url: tempURL)

        var paths: [UnsafeMutablePointer<CChar>] = []
        var readers: [ISOReadContext] = []
        defer {
            for pointer in paths { free(pointer) }
            for reader in readers { reader.finish() }
        }
        var cFiles: [ciso_file] = []
        cFiles.reserveCapacity(files.count)
        for file in files {
            let reader = try ISOReadContext(url: file.url)
            readers.append(reader)
            guard let path = strdup(file.path) else {
                throw ImageISOError.io("нет памяти под путь \(file.path)")
            }
            paths.append(path)
            cFiles.append(ciso_file(
                path: path,
                data: nil,
                size: reader.size,
                read: isoRead,
                read_ctx: Unmanaged.passUnretained(reader).toOpaque()
            ))
        }

        let rc = cFiles.withUnsafeBufferPointer { buffer in
            ciso_write(
                buffer.baseAddress,
                buffer.count,
                isoWrite,
                Unmanaged.passUnretained(writeContext).toOpaque()
            )
        }
        writeContext.finish()
        guard rc == CISO_OK else {
            try? fm.removeItem(at: tempURL)
            throw ImageISOError.write(Int(rc))
        }
        guard rename(tempURL.path, isoURL.path) == 0 else {
            let code = errno
            try? fm.removeItem(at: tempURL)
            throw ImageISOError.io("rename не удался (errno \(code))")
        }
        try Data(stamp.utf8).write(to: stampURL, options: .atomic)
        return isoURL
    }

    /// Пустой ISO-образ (без файлов) — постоянный ro-диск `vdc` движка.
    ///
    /// Нужен, когда образов на iPhone нет: диск всё равно подключается, и
    /// набор устройств QEMU одинаков при снятии и восстановлении снимка.
    /// Собирается атомарно; существующий непустой образ не трогается.
    @discardableResult
    public func buildPlaceholder() throws -> URL {
        let fm = FileManager.default
        let existingSize = (try? isoURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if existingSize > 0 { return isoURL }
        try fm.createDirectory(at: isoURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tempURL = isoURL.deletingLastPathComponent()
            .appendingPathComponent(".oci.iso.\(UUID().uuidString).tmp")
        let writeContext = try ISOWriteContext(url: tempURL)
        let rc = ciso_write(nil, 0, isoWrite, Unmanaged.passUnretained(writeContext).toOpaque())
        writeContext.finish()
        guard rc == CISO_OK else {
            try? fm.removeItem(at: tempURL)
            throw ImageISOError.write(Int(rc))
        }
        guard rename(tempURL.path, isoURL.path) == 0 else {
            let code = errno
            try? fm.removeItem(at: tempURL)
            throw ImageISOError.io("rename не удался (errno \(code))")
        }
        return isoURL
    }

    // MARK: - Расклад

    private struct SourceFile {
        let path: String
        let url: URL
        let size: UInt64
    }

    private func collectFiles() throws -> [SourceFile] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: layout.indexURL.path) else { return [] }
        var files: [SourceFile] = []
        for (name, url) in [("oci-layout", layout.layoutURL), ("index.json", layout.indexURL)] {
            guard fm.fileExists(atPath: url.path) else { return [] }
            files.append(SourceFile(path: name, url: url, size: try fileSize(url)))
        }
        let blobDir = layout.blobDirectory
        let names = (try? fm.contentsOfDirectory(atPath: blobDir.path)) ?? []
        for name in names.sorted() {
            guard name.count == 64, name.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { continue }
            let url = blobDir.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                continue
            }
            files.append(SourceFile(
                path: "blobs/sha256/\(name)",
                url: url,
                size: try fileSize(url)
            ))
        }
        return files
    }

    private func fileSize(_ url: URL) throws -> UInt64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return UInt64(values.fileSize ?? 0)
    }

    private func stamp(for files: [SourceFile]) -> String {
        var hasher = SHA256()
        for file in files {
            hasher.update(Data(file.path.utf8))
            hasher.update(Data(":\(file.size)\n".utf8))
        }
        if let index = try? Data(contentsOf: layout.indexURL) {
            hasher.update(index)
        }
        return hasher.ociDigest()
    }
}

public enum ImageISOError: Error, Equatable, CustomStringConvertible {
    case write(Int)
    case io(String)

    public var description: String {
        switch self {
        case .write(let code): return "сборка oci.iso упала (ciso_write rc=\(code))"
        case .io(let text): return "сборка oci.iso: \(text)"
        }
    }
}

// MARK: - Колбэки ciso_write

private final class ISOWriteContext {
    var fd: Int32

    init(url: URL) throws {
        let fd = open(url.path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        guard fd >= 0 else { throw ImageISOError.io("не открылся \(url.path)") }
        self.fd = fd
    }

    func finish() {
        if fd >= 0 {
            closeFD(fd)
            fd = -1
        }
    }

    deinit { finish() }
}

private func closeFD(_ fd: Int32) {
    #if canImport(Darwin)
    _ = Darwin.close(fd)
    #else
    _ = Glibc.close(fd)
    #endif
}

private final class ISOReadContext {
    var fd: Int32
    let size: UInt64

    init(url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw ImageISOError.io("не открылся \(url.path)") }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            closeFD(fd)
            throw ImageISOError.io("stat не удался для \(url.path)")
        }
        self.fd = fd
        self.size = UInt64(max(info.st_size, 0))
    }

    deinit { finish() }

    func finish() {
        if fd >= 0 {
            closeFD(fd)
            fd = -1
        }
    }
}

private func isoWrite(
    _ ctx: UnsafeMutableRawPointer?,
    _ data: UnsafePointer<UInt8>?,
    _ len: Int
) -> Int32 {
    guard let ctx, let data else { return -1 }
    let context = Unmanaged<ISOWriteContext>.fromOpaque(ctx).takeUnretainedValue()
    var written = 0
    while written < len {
        let n = write(context.fd, data.advanced(by: written), len - written)
        if n < 0 {
            if errno == EINTR { continue }
            return -1
        }
        if n == 0 { return -1 }
        written += n
    }
    return 0
}

private func isoRead(
    _ ctx: UnsafeMutableRawPointer?,
    _ offset: UInt64,
    _ buf: UnsafeMutablePointer<UInt8>?,
    _ len: Int
) -> Int32 {
    guard let ctx, let buf else { return -1 }
    let context = Unmanaged<ISOReadContext>.fromOpaque(ctx).takeUnretainedValue()
    var done = 0
    while done < len {
        let n = pread(context.fd, buf.advanced(by: done), len - done, off_t(offset) + off_t(done))
        if n < 0 {
            if errno == EINTR { continue }
            return -1
        }
        if n == 0 { return -1 }
        done += n
    }
    return 0
}
