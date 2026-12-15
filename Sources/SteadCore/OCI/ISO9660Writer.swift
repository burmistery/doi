// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

public enum ISO9660WriterError: Error, Equatable, CustomStringConvertible {
    case badPath(String)
    case duplicatePath(String)
    case nameTooLong(String)
    case fileTooLarge(String)
    case io(String)

    public var description: String {
        switch self {
        case .badPath(let path): return "недопустимый путь для ISO: \(path)"
        case .duplicatePath(let path): return "путь в ISO повторяется: \(path)"
        case .nameTooLong(let name): return "имя не влезает в ISO: \(name)"
        case .fileTooLarge(let path): return "файл больше 4 ГиБ: \(path)"
        case .io(let reason): return "ошибка записи ISO: \(reason)"
        }
    }
}

/// Минимальный писатель ISO 9660 Level 3 без Joliet и Rock Ridge.
///
/// Нужен один сценарий: положить OCI-расклад (`index.json`, `oci-layout`,
/// `blobs/sha256/<hex>`) на read-only диск. Имена — ASCII, верхний регистр;
/// у файлов суффикс `;1`. Содержимое файлов читается и пишется потоком по 1 МиБ,
/// в памяти держатся только дескрипторы, path table и каталоги.
public enum ISO9660Writer {
    public static let blockSize = 2048
    private static let chunkSize = 1 << 20

    /// Пишет образ в новый файл `to` (существующий перезаписывается).
    public static func write(files: [(path: String, url: URL)], to url: URL) throws {
        let tree = try Tree(files: files)
        let layout = try Layout(tree: tree)

        let directory = url.deletingLastPathComponent()
        if !directory.path.isEmpty {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw ISO9660WriterError.io("не удалось создать \(url.lastPathComponent)")
        }
        let output: FileHandle
        do {
            output = try FileHandle(forWritingTo: url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw ISO9660WriterError.io(error.localizedDescription)
        }

        do {
            try output.write(contentsOf: layout.header())
            var writtenSector: UInt32 = layout.firstFileSector
            for file in layout.orderedFiles {
                guard UInt32(writtenSector) == file.extent else {
                    throw ISO9660WriterError.io("сбой раскладки файлов")
                }
                try copy(file: file, to: output)
                let remainder = Int(file.size % Int64(blockSize))
                if remainder != 0 {
                    try output.write(contentsOf: Data(count: blockSize - remainder))
                }
                writtenSector += UInt32((file.size + Int64(blockSize) - 1) / Int64(blockSize))
            }
            try output.close()
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func copy(file: File, to output: FileHandle) throws {
        let input: FileHandle
        do {
            input = try FileHandle(forReadingFrom: file.url)
        } catch {
            throw ISO9660WriterError.io("\(file.path): \(error.localizedDescription)")
        }
        defer { try? input.close() }
        var copied: Int64 = 0
        while let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
            copied += Int64(chunk.count)
        }
        guard copied == file.size else {
            throw ISO9660WriterError.io("\(file.path): размер изменился при записи")
        }
    }
}

// MARK: - Дерево путей

private final class Directory {
    let identifier: [UInt8]
    weak var parent: Directory?
    var subdirectories: [String: Directory] = [:]
    var files: [File] = []
    var extent: UInt32 = 0
    var length: UInt32 = 0
    var number: Int = 0

    init(identifier: [UInt8], parent: Directory?) {
        self.identifier = identifier
        self.parent = parent
    }
}

private struct File {
    let path: String
    let url: URL
    let size: Int64
    let identifier: [UInt8]
    var extent: UInt32 = 0
}

private struct Tree {
    let root: Directory
    let files: [File]

    init(files input: [(path: String, url: URL)]) throws {
        let root = Directory(identifier: [0], parent: nil)
        var flat: [File] = []
        for item in input {
            let components = try Tree.components(of: item.path)
            var current = root
            for component in components.dropLast() {
                let id = try Tree.identifier(component, isDirectory: true)
                let key = String(decoding: id, as: UTF8.self)
                if let existing = current.subdirectories[key] {
                    current = existing
                } else {
                    let child = Directory(identifier: id, parent: current)
                    current.subdirectories[key] = child
                    current = child
                }
            }
            let size = try Tree.size(of: item.url, path: item.path)
            let id = try Tree.identifier(components[components.count - 1], isDirectory: false)
            let key = String(decoding: id, as: UTF8.self)
            guard !current.subdirectories.keys.contains(key),
                  !current.files.contains(where: { $0.identifier == id }) else {
                throw ISO9660WriterError.duplicatePath(item.path)
            }
            let file = File(path: item.path, url: item.url, size: size, identifier: id)
            current.files.append(file)
            flat.append(file)
        }
        self.root = root
        self.files = flat
    }

    private static func components(of path: String) throws -> [String] {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasSuffix("/") else {
            throw ISO9660WriterError.badPath(path)
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for part in parts where part.isEmpty || part == "." || part == ".." || part.contains("\\") {
            throw ISO9660WriterError.badPath(path)
        }
        return parts
    }

    private static func size(of url: URL, path: String) throws -> Int64 {
        let value: Int
        do {
            value = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        } catch {
            throw ISO9660WriterError.io("\(path): \(error.localizedDescription)")
        }
        guard value >= 0 else {
            throw ISO9660WriterError.io("\(path): нет размера файла")
        }
        let size = Int64(value)
        guard size <= Int64(UInt32.max) else {
            throw ISO9660WriterError.fileTooLarge(path)
        }
        return size
    }

    /// ISO 9660: заглавные A-Z, 0-9, `_`; точка и дефис оставлены для
    /// `index.json` и `oci-layout` (их так же понимает Linux isofs).
    private static func identifier(_ name: String, isDirectory: Bool) throws -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(name.utf8.count + 2)
        for scalar in name.unicodeScalars {
            let value = scalar.value
            if value >= 0x61 && value <= 0x7A {
                bytes.append(UInt8(value - 0x20))
            } else if (value >= 0x41 && value <= 0x5A)
                || (value >= 0x30 && value <= 0x39)
                || value == 0x5F || value == 0x2D || value == 0x2E {
                bytes.append(UInt8(value))
            } else {
                bytes.append(UInt8(ascii: "_"))
            }
        }
        if !isDirectory {
            bytes.append(contentsOf: Array(";1".utf8))
        }
        guard !bytes.isEmpty, bytes.count <= 207 else {
            throw ISO9660WriterError.nameTooLong(name)
        }
        return bytes
    }
}

// MARK: - Раскладка и байты формата

private struct Layout {
    let root: Directory
    let orderedDirectories: [Directory]
    let orderedFiles: [File]
    let pathTableSize: Int
    let pathTableSectors: Int
    let pathTableLSector: UInt32
    let pathTableMSector: UInt32
    let totalSectors: UInt32
    let firstFileSector: UInt32

    private let pathTable: Data
    private let directoryBytes: [ObjectIdentifier: Data]

    init(tree: Tree) throws {
        root = tree.root
        let directories = Layout.breadthFirst(root)
        orderedDirectories = directories
        for (index, directory) in directories.enumerated() {
            directory.number = index + 1
        }

        var tableSize = 0
        for directory in directories {
            let identifierCount = Layout.pathTableIdentifier(directory).count
            tableSize += 8 + identifierCount + (identifierCount % 2 == 1 ? 1 : 0)
        }
        pathTableSize = tableSize
        pathTableSectors = max(1, (tableSize + ISO9660Writer.blockSize - 1) / ISO9660Writer.blockSize)
        pathTableLSector = 18
        pathTableMSector = 18 + UInt32(pathTableSectors)

        var nextSector: UInt32 = pathTableMSector + UInt32(pathTableSectors)
        for directory in directories {
            directory.extent = nextSector
            directory.length = UInt32(Layout.directoryLength(directory, directories: directories))
            nextSector += directory.length / UInt32(ISO9660Writer.blockSize)
        }

        for directory in directories {
            for index in directory.files.indices {
                let fileSize = directory.files[index].size
                directory.files[index].extent = nextSector
                nextSector += UInt32((fileSize + Int64(ISO9660Writer.blockSize) - 1) / Int64(ISO9660Writer.blockSize))
            }
            directory.files.sort { $0.identifier.lexicographicallyPrecedes($1.identifier) }
        }
        orderedFiles = directories.flatMap(\.files).sorted { $0.extent < $1.extent }
        firstFileSector = directories.reduce(pathTableMSector + UInt32(pathTableSectors)) { partial, directory in
            partial + directory.length / UInt32(ISO9660Writer.blockSize)
        }
        totalSectors = nextSector

        var l = Data()
        var m = Data()
        for directory in directories {
            let id = Layout.pathTableIdentifier(directory)
            let parent = directory.parent?.number ?? 1
            l.append(UInt8(id.count))
            l.append(0)
            l.appendLE32(directory.extent)
            l.appendLE16(UInt16(parent))
            l.append(contentsOf: id)
            if id.count % 2 == 1 { l.append(0) }

            m.append(UInt8(id.count))
            m.append(0)
            m.appendBE32(directory.extent)
            m.appendBE16(UInt16(parent))
            m.append(contentsOf: id)
            if id.count % 2 == 1 { m.append(0) }
        }
        l.append(contentsOf: Data(count: pathTableSectors * ISO9660Writer.blockSize - l.count))
        m.append(contentsOf: Data(count: pathTableSectors * ISO9660Writer.blockSize - m.count))
        pathTable = l + m

        var dirData: [ObjectIdentifier: Data] = [:]
        for directory in directories {
            dirData[ObjectIdentifier(directory)] = Layout.directoryData(directory, directories: directories)
        }
        directoryBytes = dirData
    }

    private static func breadthFirst(_ root: Directory) -> [Directory] {
        var result: [Directory] = []
        var queue: [Directory] = [root]
        while !queue.isEmpty {
            let directory = queue.removeFirst()
            result.append(directory)
            let children = directory.subdirectories.values.sorted {
                $0.identifier.lexicographicallyPrecedes($1.identifier)
            }
            queue.append(contentsOf: children)
        }
        return result
    }

    private static func pathTableIdentifier(_ directory: Directory) -> [UInt8] {
        directory.parent == nil ? [0] : directory.identifier
    }

    private struct Record {
        let identifier: [UInt8]
        let directory: Directory?
        let file: File?
        var length: Int {
            33 + identifier.count + (identifier.count % 2 == 0 ? 1 : 0)
        }
    }

    private static func records(_ directory: Directory) -> [Record] {
        var result: [Record] = []
        for child in directory.subdirectories.values {
            result.append(Record(identifier: child.identifier, directory: child, file: nil))
        }
        for file in directory.files {
            result.append(Record(identifier: file.identifier, directory: nil, file: file))
        }
        result.sort { $0.identifier.lexicographicallyPrecedes($1.identifier) }
        return result
    }

    private static func directoryLength(_ directory: Directory, directories: [Directory]) -> Int {
        var offset = 0
        let lengths = [34, 34] + records(directory).map(\.length)
        for length in lengths {
            let position = offset % ISO9660Writer.blockSize
            if position + length > ISO9660Writer.blockSize {
                offset += ISO9660Writer.blockSize - position
            }
            offset += length
        }
        return ((offset + ISO9660Writer.blockSize - 1) / ISO9660Writer.blockSize) * ISO9660Writer.blockSize
    }

    private static func directoryRecord(identifier: [UInt8], extent: UInt32, size: UInt32, isDirectory: Bool) -> Data {
        let length = 33 + identifier.count + (identifier.count % 2 == 0 ? 1 : 0)
        var record = Data(count: length)
        record[0] = UInt8(length)
        record[1] = 0
        record.appendBoth32(extent, at: 2)
        record.appendBoth32(size, at: 10)
        let date: [UInt8] = [126, 1, 1, 0, 0, 0, 0]
        record.replaceSubrange(18..<25, with: date)
        record[25] = isDirectory ? 0x02 : 0x00
        record[26] = 0
        record[27] = 0
        record.appendBoth16(1, at: 28)
        record[32] = UInt8(identifier.count)
        record.replaceSubrange(33..<(33 + identifier.count), with: identifier)
        return record
    }

    private static func directoryData(_ directory: Directory, directories: [Directory]) -> Data {
        var data = Data()
        let parent = directory.parent ?? directory
        func append(_ record: Data) {
            let position = data.count % ISO9660Writer.blockSize
            if position + record.count > ISO9660Writer.blockSize {
                data.append(contentsOf: Data(count: ISO9660Writer.blockSize - position))
            }
            data.append(record)
        }
        append(directoryRecord(identifier: [0], extent: directory.extent, size: directory.length, isDirectory: true))
        append(directoryRecord(identifier: [1], extent: parent.extent, size: parent.length, isDirectory: true))
        for record in records(directory) {
            if let child = record.directory {
                append(directoryRecord(identifier: record.identifier, extent: child.extent, size: child.length, isDirectory: true))
            } else if let file = record.file {
                append(directoryRecord(identifier: record.identifier, extent: file.extent, size: UInt32(file.size), isDirectory: false))
            }
        }
        data.append(contentsOf: Data(count: Int(directory.length) - data.count))
        return data
    }

    func header() -> Data {
        var header = Data(count: Int(firstFileSector) * ISO9660Writer.blockSize)
        header.replaceSubrange(16 * ISO9660Writer.blockSize..<(16 * ISO9660Writer.blockSize + ISO9660Writer.blockSize),
                               with: primaryVolumeDescriptor())
        header.replaceSubrange(17 * ISO9660Writer.blockSize..<(17 * ISO9660Writer.blockSize + ISO9660Writer.blockSize),
                               with: terminator())
        let tableStart = Int(pathTableLSector) * ISO9660Writer.blockSize
        header.replaceSubrange(tableStart..<(tableStart + pathTable.count), with: pathTable)
        for directory in orderedDirectories {
            guard let data = directoryBytes[ObjectIdentifier(directory)] else { continue }
            let start = Int(directory.extent) * ISO9660Writer.blockSize
            header.replaceSubrange(start..<(start + data.count), with: data)
        }
        return header
    }

    private func primaryVolumeDescriptor() -> Data {
        var pvd = Data(count: ISO9660Writer.blockSize)
        pvd[0] = 1
        pvd.replaceSubrange(1..<6, with: Array("CD001".utf8))
        pvd[6] = 1
        pvd.replaceSubrange(8..<40, with: [UInt8](repeating: 0x20, count: 32))
        let volume = Array("STEAD_OCI".utf8)
        pvd.replaceSubrange(40..<72, with: volume + [UInt8](repeating: 0x20, count: 32 - volume.count))
        pvd.appendBoth32(totalSectors, at: 80)
        pvd.appendBoth16(1, at: 120)
        pvd.appendBoth16(1, at: 124)
        pvd.appendBoth16(UInt16(ISO9660Writer.blockSize), at: 128)
        pvd.appendBoth32(UInt32(pathTableSize), at: 132)
        pvd.writeLE32(pathTableLSector, at: 140)
        pvd.writeBE32(pathTableMSector, at: 148)
        let rootRecord = Layout.directoryRecord(identifier: [0], extent: root.extent, size: root.length, isDirectory: true)
        pvd.replaceSubrange(156..<190, with: rootRecord)
        for range in [190..<318, 318..<446, 446..<574, 574..<702, 702..<739, 739..<776, 776..<813] {
            pvd.replaceSubrange(range, with: [UInt8](repeating: 0x20, count: range.count))
        }
        let date = Array("2026010100000000".utf8) + [UInt8(0)]
        for start in [813, 830, 847, 864] {
            pvd.replaceSubrange(start..<(start + 17), with: date)
        }
        pvd[881] = 1
        return pvd
    }

    private func terminator() -> Data {
        var data = Data(count: ISO9660Writer.blockSize)
        data[0] = 255
        data.replaceSubrange(1..<6, with: Array("CD001".utf8))
        data[6] = 1
        return data
    }
}

// MARK: - Числа в обеих копиях

private extension Data {
    mutating func writeLE16(_ value: UInt16, at offset: Int) {
        self[offset] = UInt8(value & 0xFF)
        self[offset + 1] = UInt8(value >> 8)
    }

    mutating func writeBE16(_ value: UInt16, at offset: Int) {
        self[offset] = UInt8(value >> 8)
        self[offset + 1] = UInt8(value & 0xFF)
    }

    mutating func writeLE32(_ value: UInt32, at offset: Int) {
        for index in 0..<4 { self[offset + index] = UInt8((value >> UInt32(index * 8)) & 0xFF) }
    }

    mutating func writeBE32(_ value: UInt32, at offset: Int) {
        for index in 0..<4 { self[offset + index] = UInt8((value >> UInt32((3 - index) * 8)) & 0xFF) }
    }

    mutating func appendBoth16(_ value: UInt16, at offset: Int) {
        writeLE16(value, at: offset)
        writeBE16(value, at: offset + 2)
    }

    mutating func appendBoth32(_ value: UInt32, at offset: Int) {
        writeLE32(value, at: offset)
        writeBE32(value, at: offset + 4)
    }

    mutating func appendLE16(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8(value >> 8))
    }

    mutating func appendBE16(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xFF))
    }

    mutating func appendLE32(_ value: UInt32) {
        for index in 0..<4 { append(UInt8((value >> UInt32(index * 8)) & 0xFF)) }
    }

    mutating func appendBE32(_ value: UInt32) {
        for index in 0..<4 { append(UInt8((value >> UInt32((3 - index) * 8)) & 0xFF)) }
    }
}
