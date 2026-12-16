// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Запись распакованного OCI-слоя прямо в ext4-образ через lwext4.
///
/// Повторяет правила `LayerApplier` (перекрытие файлов, whiteout, opaque,
/// симлинки, хардлинки, xattr, права/uid/gid/mtime), но пишет в подкаталог
/// образа. Файлы пишутся кусками (`Ext4Volume.writeFile(_:bytes:)`), без
/// копии всего файла в памяти.
///
/// Два режима whiteout (`LayerWhiteoutMode`):
/// - `.flatten` — как в `LayerApplier`: удалить запись нижнего слоя;
/// - `.native` — форма, которую ждёт overlayfs-snapshotter containerd:
///   `.wh.<name>` заменяется символьным устройством 0:0 с именем `<name>`
///   (маркер overlayfs, префикс `.wh.` снимается), `.wh..wh..opq` ставит
///   xattr `trusted.overlay.opaque=y` на каталог (его содержимое не удаляется).
///
/// Ограничения lwext4, выясненные практикой (фиксируются в отчёте):
/// - `ext4_fsymlink`/`ext4_flink`/`ext4_mknod`/`ext4_setxattr` работают,
///   включая индекс `trusted` (проверено `debugfs ea_get`);
/// - метаданные симлинков и xattr на симлинках lwext4 может не принимать —
///   такие ошибки идут в `warnings`, слой не роняется.
public struct Ext4LayerWriter {
    public let volume: Ext4Volume
    /// Подкаталог образа, куда раскладывается слой (`/` — корень образа).
    public let root: String

    public init(volume: Ext4Volume, root: String = "/") {
        self.volume = volume
        var normalized = root
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        if !normalized.hasPrefix("/") { normalized = "/" + normalized }
        self.root = normalized
    }

    /// Применить слой из файла (tar, `.tar.gz`/`.tgz`).
    @discardableResult
    public func apply(layerAt url: URL, compression: LayerCompression = .auto, whiteoutMode: LayerWhiteoutMode = .native) throws -> LayerApplyReport {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw LayerApplyError.unreadableFile(url.path)
        }
        return try apply(data: data, compression: compression, whiteoutMode: whiteoutMode)
    }

    /// Применить слой из распакованного tar-файла, читая его с диска кусками:
    /// гигабайтный слой не попадает в память целиком.
    @discardableResult
    public func apply(
        unpackedFileAt url: URL,
        whiteoutMode: LayerWhiteoutMode = .native
    ) throws -> LayerApplyReport {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attributes[.size] as? NSNumber else {
            throw LayerApplyError.unreadableFile(url.path)
        }
        let size = number.intValue
        let entries = try TarParser.parse(fileAt: url, size: size)
        try volume.ensureDirectory(root)
        let extraction = Ext4Extraction(
            volume: volume,
            root: root,
            bytes: [],
            sourceFile: (url, size),
            whiteoutMode: whiteoutMode
        )
        return try extraction.apply(entries)
    }

    /// Применить слой из памяти.
    @discardableResult
    public func apply(data: Data, compression: LayerCompression = .auto, whiteoutMode: LayerWhiteoutMode = .native) throws -> LayerApplyReport {
        var bytes = [UInt8](data)
        bytes = try LayerApplier.decompress(bytes, compression: compression)
        let entries = try TarParser.parse(bytes)
        try volume.ensureDirectory(root)
        let extraction = Ext4Extraction(
            volume: volume,
            root: root,
            bytes: bytes,
            sourceFile: nil,
            whiteoutMode: whiteoutMode
        )
        return try extraction.apply(entries)
    }
}

private final class Ext4Extraction {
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
    let bytes: [UInt8]
    let sourceFile: (url: URL, size: Int)?
    let whiteoutMode: LayerWhiteoutMode
    var report = LayerApplyReport()
    var pendingDirectories: [String: PendingDirectory] = [:]
    var directoryOrder: [String] = []

    init(
        volume: Ext4Volume,
        root: String,
        bytes: [UInt8],
        sourceFile: (url: URL, size: Int)?,
        whiteoutMode: LayerWhiteoutMode
    ) {
        self.volume = volume
        self.root = root
        self.bytes = bytes
        self.sourceFile = sourceFile
        self.whiteoutMode = whiteoutMode
    }

    func apply(_ entries: [TarEntry]) throws -> LayerApplyReport {
        for entry in entries {
            try applyEntry(entry)
        }
        for path in directoryOrder {
            guard let meta = pendingDirectories[path] else { continue }
            applyDirectoryMetadata(meta)
        }
        report.appliedEntries = max(0, report.appliedEntries)
        return report
    }

    private func applyEntry(_ entry: TarEntry) throws {
        guard let components = normalize(entry.path) else {
            report.warnings.append(LayerApplyWarning(kind: .unsafePath, path: entry.path))
            return
        }
        guard let name = components.last else {
            report.ignoredEntries += 1
            return
        }
        let parentComponents = Array(components.dropLast())

        if name == ".wh..wh..opq" {
            try applyOpaque(parentComponents: parentComponents, originalPath: entry.path)
            return
        }
        if name.hasPrefix(".wh.") {
            let targetName = String(name.dropFirst(4))
            guard !targetName.isEmpty, !targetName.contains("/") else {
                report.warnings.append(LayerApplyWarning(kind: .unsafePath, path: entry.path))
                return
            }
            try applyWhiteout(parentComponents: parentComponents, targetName: targetName)
            return
        }

        switch entry.kind {
        case .directory:
            try applyDirectory(components: components, entry: entry)
        case .file:
            try applyFile(components: components, entry: entry)
        case .symlink:
            try applySymlink(components: components, entry: entry)
        case .hardlink:
            try applyHardlink(components: components, entry: entry)
        case .other:
            report.ignoredEntries += 1
            report.warnings.append(LayerApplyWarning(
                kind: .unsupportedEntry,
                path: entry.path,
                detail: "unsupported tar entry type"
            ))
        }
    }

    // MARK: - Whiteouts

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

    // MARK: - Entries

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

    private func applyFile(components: [String], entry: TarEntry) throws {
        let path = resolve(components)
        try ensureParentDirectories(of: components)
        if volume.exists(path) {
            try removeRecursive(path)
        }
        if let sourceFile {
            guard entry.payload.lowerBound >= 0, entry.payload.upperBound <= sourceFile.size else {
                throw LayerApplyError.malformedArchive("содержимое файла \(entry.path) за пределами слоя")
            }
            try volume.writeFile(
                path,
                streamFrom: sourceFile.url,
                offset: UInt64(entry.payload.lowerBound),
                length: entry.payload.count
            )
        } else {
            let slice = bytes[entry.payload]
            try volume.writeFile(path, bytes: slice)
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

    // MARK: - Metadata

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

    // MARK: - Paths and removal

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
}
