// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

public enum ISO9660Error: Error, Equatable, CustomStringConvertible {
    /// Путь пустой, абсолютный, содержит `.`/`..` или пустой компонент.
    case badPath(String)
    /// Два файла дают один путь (или одно имя после нормализации ISO).
    case duplicatePath(String)
    /// Имя не влезает в поле записи каталога (ISO — 207 байт, Joliet — 110 UCS-2).
    case nameTooLong(String)
    /// Файл больше 4 ГиБ: multi-extent не пишем — блобы OCI меньше.
    case fileTooLarge(String)
    case io(String)

    public var description: String {
        switch self {
        case .badPath(let path):
            return "недопустимый путь для ISO: \(path)"
        case .duplicatePath(let path):
            return "путь в ISO повторяется: \(path)"
        case .nameTooLong(let name):
            return "имя не влезает в запись каталога ISO: \(name)"
        case .fileTooLarge(let path):
            return "файл больше 4 ГиБ, multi-extent не поддерживается: \(path)"
        case .io(let reason):
            return "ошибка записи ISO: \(reason)"
        }
    }
}

/// Один файл будущего ISO-образа: путь внутри образа и откуда взять содержимое.
public struct ISO9660File: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        /// Файл на диске (блоб в `Store/oci/blobs/sha256/`); читается потоком.
        case file(URL)
        /// Небольшое содержимое в памяти (`index.json`, `oci-layout`).
        case data(Data)
    }

    public var path: String
    public var source: Source

    public init(path: String, source: Source) {
        self.path = path
        self.source = source
    }

    public init(path: String, fileURL: URL) {
        self.init(path: path, source: .file(fileURL))
    }

    public init(path: String, data: Data) {
        self.init(path: path, source: .data(data))
    }
}

/// Что получилось: для журнала и проверок.
public struct ISO9660Contents: Equatable, Sendable {
    public var fileCount: Int
    public var directoryCount: Int
    /// Всего логических блоков по 2048 байт.
    public var sectorCount: Int
    /// Размер образа в байтах (`sectorCount * 2048`).
    public var byteCount: Int64

    public init(fileCount: Int, directoryCount: Int, sectorCount: Int, byteCount: Int64) {
        self.fileCount = fileCount
        self.directoryCount = directoryCount
        self.sectorCount = sectorCount
        self.byteCount = byteCount
    }
}

/// Писатель ISO 9660 Level 3 + Joliet (SVD) без внешних утилит.
///
/// Формат из `docs/architecture/immutable-vm.md`: ядро Alpine читает `isofs`
/// с Joliet (`ISO9660=m`, `JOLIET=y`), QEMU отдаёт диск как read-only
/// virtio-blk — поэтому образ собирается на телефоне на Swift, а не `mkisofs`.
///
/// - сектора по 2048 байт, файлы пишутся подряд (level 3: имена до 207 байт,
///   один extent до 4 ГиБ — блобы OCI до 2 ГиБ);
/// - дерево каталогов произвольной глубины (`blobs/sha256/` и т.д.);
/// - две таблицы каталогов: PVD в d-символах (верхний регистр, `;1`) и
///   Joliet в UCS-2BE (имена до 110 символов; 64-hex digest + `;1` влезает),
///   обе указывают на одни и те же данные файлов;
/// - даты и флаги фиксированные (2026-01-01 00:00:00 UTC), порядок записей
///   зависит только от путей — одинаковый вход даёт байт-в-байт одинаковый образ.
///   POSIX-прав в ISO 9660 без Rock Ridge нет: Linux даёт 0444 у файлов и 0555
///   у каталогов (mount-опции `mode`/`uid`/`gid` при необходимости).
public enum ISO9660Image {
    /// Логический блок ISO 9660 — 2048 байт.
    public static let blockSize = 2048
    /// Сектор системной области: 16 блоков до первого дескриптора тома.
    private static let systemAreaSectors = 16
    /// Год, месяц… фиксированной даты записей.
    private static let fixedYear = 2026

    /// Пишет образ в новый файл `url` (существующий перезаписывается).
    ///
    /// При ошибке недописанный файл удаляется, чтобы не подсунуть гостю
    /// обрезанный ISO.
    @discardableResult
    public static func write(_ files: [ISO9660File], to url: URL) throws -> ISO9660Contents {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw ISO9660Error.io("не удалось создать \(url.lastPathComponent)")
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw ISO9660Error.io(error.localizedDescription)
        }
        do {
            let contents = try write(files, to: handle)
            try handle.close()
            return contents
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Пишет образ в открытый `FileHandle` (не закрывает его).
    ///
    /// Заголовок (дескрипторы, path table, каталоги) собирается в памяти —
    /// он маленький; содержимое файлов идёт потоком кусками по 1 МиБ.
    @discardableResult
    public static func write(_ files: [ISO9660File], to handle: FileHandle) throws -> ISO9660Contents {
        let plan = try Plan(files: files)
        do {
            try handle.write(contentsOf: plan.header)
            for entry in plan.files {
                try writeContents(of: entry, to: handle)
            }
        } catch let error as ISO9660Error {
            throw error
        } catch {
            throw ISO9660Error.io(error.localizedDescription)
        }
        return plan.contents
    }

    // MARK: - План образа

    /// Всё, что можно посчитать до записи: где лежит каждый каталог и файл.
    private struct Plan {
        let header: Data
        let files: [FileEntry]
        let contents: ISO9660Contents

        init(files inputs: [ISO9660File]) throws {
            let builder = TreeBuilder()
            let root = try builder.build(files: inputs)
            let directories = builder.orderedDirectories(root: root)
            let allFiles = builder.sortedFiles

            // Длины записей каталогов и path table зависят только от имён,
            // поэтому считаются до распределения секторов.
            for directory in directories {
                directory.isoDataLength = ISO9660Image.directoryBytes(directory, joliet: false)
                directory.jolietDataLength = ISO9660Image.directoryBytes(directory, joliet: true)
            }
            let isoPathTableBytes = ISO9660Image.pathTableBytes(directories, joliet: false)
            let jolietPathTableBytes = ISO9660Image.pathTableBytes(directories, joliet: true)

            // Раскладка: 16 системных секторов, PVD, SVD, терминатор,
            // path table (L и M для каждого дерева), каталоги, затем файлы.
            var next = ISO9660Image.systemAreaSectors + 3
            let isoSectors = ISO9660Image.sectorCount(isoPathTableBytes)
            let jolietSectors = ISO9660Image.sectorCount(jolietPathTableBytes)
            let isoPathTableLBA = try Self.lba(next)
            next += isoSectors
            let isoPathTableMBA = try Self.lba(next)
            next += isoSectors
            let jolietPathTableLBA = try Self.lba(next)
            next += jolietSectors
            let jolietPathTableMBA = try Self.lba(next)
            next += jolietSectors

            for directory in directories {
                directory.isoExtent = try Self.lba(next)
                next += ISO9660Image.sectorCount(Int(directory.isoDataLength))
            }
            for directory in directories {
                directory.jolietExtent = try Self.lba(next)
                next += ISO9660Image.sectorCount(Int(directory.jolietDataLength))
            }
            for entry in allFiles {
                entry.extent = try Self.lba(next)
                next += (Int(entry.size) + ISO9660Image.blockSize - 1) / ISO9660Image.blockSize
            }
            guard let totalSectors = UInt32(exactly: next) else {
                throw ISO9660Error.io("образ не влезает в 32-битный размер ISO 9660")
            }

            let isoPathTable = ISO9660Image.pathTable(
                directories,
                joliet: false,
                bigEndian: false
            )
            let isoPathTableM = ISO9660Image.pathTable(
                directories,
                joliet: false,
                bigEndian: true
            )
            let jolietPathTable = ISO9660Image.pathTable(
                directories,
                joliet: true,
                bigEndian: false
            )
            let jolietPathTableM = ISO9660Image.pathTable(
                directories,
                joliet: true,
                bigEndian: true
            )

            let isoRoot = ISO9660Image.directoryRecord(
                identifier: [0x00],
                extent: root.isoExtent,
                dataLength: root.isoDataLength,
                isDirectory: true
            )
            let jolietRoot = ISO9660Image.directoryRecord(
                identifier: [0x00],
                extent: root.jolietExtent,
                dataLength: root.jolietDataLength,
                isDirectory: true
            )

            var header = Data(count: ISO9660Image.systemAreaSectors * ISO9660Image.blockSize)
            header.append(ISO9660Image.volumeDescriptor(
                type: 1,
                joliet: false,
                totalSectors: totalSectors,
                pathTableSize: UInt32(isoPathTableBytes),
                pathTableL: isoPathTableLBA,
                pathTableM: isoPathTableMBA,
                rootRecord: isoRoot
            ))
            header.append(ISO9660Image.volumeDescriptor(
                type: 2,
                joliet: true,
                totalSectors: totalSectors,
                pathTableSize: UInt32(jolietPathTableBytes),
                pathTableL: jolietPathTableLBA,
                pathTableM: jolietPathTableMBA,
                rootRecord: jolietRoot
            ))
            header.append(ISO9660Image.terminator())
            ISO9660Image.appendPadded(&header, isoPathTable)
            ISO9660Image.appendPadded(&header, isoPathTableM)
            ISO9660Image.appendPadded(&header, jolietPathTable)
            ISO9660Image.appendPadded(&header, jolietPathTableM)
            for directory in directories {
                ISO9660Image.appendPadded(
                    &header,
                    ISO9660Image.directoryData(directory, joliet: false)
                )
            }
            for directory in directories {
                ISO9660Image.appendPadded(
                    &header,
                    ISO9660Image.directoryData(directory, joliet: true)
                )
            }

            self.header = header
            self.files = allFiles
            self.contents = ISO9660Contents(
                fileCount: allFiles.count,
                directoryCount: directories.count,
                sectorCount: next,
                byteCount: Int64(next) * Int64(ISO9660Image.blockSize)
            )
        }

        private static func lba(_ value: Int) throws -> UInt32 {
            guard let lba = UInt32(exactly: value) else {
                throw ISO9660Error.io("слишком большой образ")
            }
            return lba
        }
    }

    // MARK: - Дерево и имена

    private final class FileEntry {
        let name: String
        let input: ISO9660File
        let size: Int64
        var isoIdentifier: [UInt8] = []
        var jolietIdentifier: [UInt8] = []
        var extent: UInt32 = 0

        init(name: String, input: ISO9660File, size: Int64) {
            self.name = name
            self.input = input
            self.size = size
        }
    }

    private final class DirectoryNode {
        let name: String
        weak var parent: DirectoryNode?
        var subdirectories: [String: DirectoryNode] = [:]
        var files: [FileEntry] = []
        var fileNames: Set<String> = []
        var number = 0
        var isoIdentifier: [UInt8] = []
        var jolietIdentifier: [UInt8] = []
        var isoExtent: UInt32 = 0
        var jolietExtent: UInt32 = 0
        var isoDataLength: UInt32 = 0
        var jolietDataLength: UInt32 = 0

        init(name: String) {
            self.name = name
        }
    }

    private final class TreeBuilder {
        private(set) var sortedFiles: [FileEntry] = []

        func build(files inputs: [ISO9660File]) throws -> DirectoryNode {
            let root = DirectoryNode(name: "")
            root.isoIdentifier = [0x00]
            root.jolietIdentifier = [0x00]
            for input in inputs {
                let components = try Self.components(of: input.path)
                var directory = root
                for component in components.dropLast() {
                    if let existing = directory.subdirectories[component] {
                        directory = existing
                    } else {
                        let child = DirectoryNode(name: component)
                        child.parent = directory
                        directory.subdirectories[component] = child
                        directory = child
                    }
                }
                let name = components[components.count - 1]
                if directory.fileNames.contains(name)
                    || directory.subdirectories[name] != nil {
                    throw ISO9660Error.duplicatePath(input.path)
                }
                let size = try Self.size(of: input)
                guard size <= Int64(UInt32.max) else {
                    throw ISO9660Error.fileTooLarge(input.path)
                }
                directory.files.append(FileEntry(name: name, input: input, size: size))
                directory.fileNames.insert(name)
            }

            try Self.assignIdentifiers(root: root)
            return root
        }

        func orderedDirectories(root: DirectoryNode) -> [DirectoryNode] {
            // Порядок path table: родитель раньше детей, внутри уровня — по
            // ISO-имени (спецификация требует упорядоченности таблицы).
            var ordered: [DirectoryNode] = []
            var queue: [DirectoryNode] = [root]
            var number = 1
            root.number = 1
            while !queue.isEmpty {
                let directory = queue.removeFirst()
                ordered.append(directory)
                let children = directory.subdirectories.values.sorted {
                    $0.isoIdentifier.lexicographicallyPrecedes($1.isoIdentifier)
                }
                for child in children {
                    number += 1
                    child.number = number
                    queue.append(child)
                }
            }
            sortedFiles = Self.collectFiles(root: root).sorted { $0.input.path < $1.input.path }
            return ordered
        }

        private static func collectFiles(root: DirectoryNode) -> [FileEntry] {
            var result: [FileEntry] = []
            var stack = [root]
            while let directory = stack.popLast() {
                result.append(contentsOf: directory.files)
                stack.append(contentsOf: directory.subdirectories.values)
            }
            return result
        }

        private static func components(of path: String) throws -> [String] {
            guard !path.isEmpty, !path.hasPrefix("/"), !path.hasSuffix("/") else {
                throw ISO9660Error.badPath(path)
            }
            let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            for component in components {
                if component.isEmpty || component == "." || component == ".." || component.contains("\\") {
                    throw ISO9660Error.badPath(path)
                }
            }
            return components
        }

        private static func size(of input: ISO9660File) throws -> Int64 {
            switch input.source {
            case .data(let data):
                return Int64(data.count)
            case .file(let url):
                do {
                    let values = try url.resourceValues(forKeys: [.fileSizeKey])
                    guard let size = values.fileSize else {
                        throw ISO9660Error.io("нет размера у \(url.lastPathComponent)")
                    }
                    return Int64(size)
                } catch let error as ISO9660Error {
                    throw error
                } catch {
                    throw ISO9660Error.io("\(input.path): \(error.localizedDescription)")
                }
            }
        }

        private static func assignIdentifiers(root: DirectoryNode) throws {
            var stack = [root]
            while let directory = stack.popLast() {
                var isoIDs = Set<[UInt8]>()
                var jolietIDs = Set<[UInt8]>()
                for (name, child) in directory.subdirectories {
                    let iso = try isoIdentifier(name, isDirectory: true)
                    let joliet = try jolietIdentifier(name, isDirectory: true)
                    guard isoIDs.insert(iso).inserted, jolietIDs.insert(joliet).inserted else {
                        throw ISO9660Error.duplicatePath(directoryPath(directory) + name)
                    }
                    child.isoIdentifier = iso
                    child.jolietIdentifier = joliet
                    stack.append(child)
                }
                for file in directory.files {
                    let iso = try isoIdentifier(file.name, isDirectory: false)
                    let joliet = try jolietIdentifier(file.name, isDirectory: false)
                    guard isoIDs.insert(iso).inserted, jolietIDs.insert(joliet).inserted else {
                        throw ISO9660Error.duplicatePath(directoryPath(directory) + file.name)
                    }
                    file.isoIdentifier = iso
                    file.jolietIdentifier = joliet
                }
            }
        }

        private static func directoryPath(_ directory: DirectoryNode) -> String {
            var names: [String] = []
            var node: DirectoryNode? = directory
            while let current = node, current.parent != nil {
                names.append(current.name)
                node = current.parent
            }
            return names.reversed().joined(separator: "/") + (names.isEmpty ? "" : "/")
        }

        /// Имя в PVD: d-символы верхнего регистра; у файлов суффикс версии `;1`.
        private static func isoIdentifier(_ name: String, isDirectory: Bool) throws -> [UInt8] {
            var bytes: [UInt8] = []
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
            guard bytes.count <= 207, bytes.count <= 250 else {
                throw ISO9660Error.nameTooLong(name)
            }
            return bytes
        }

        /// Имя в Joliet: UCS-2BE; у файлов суффикс `;1` (Linux его снимает).
        private static func jolietIdentifier(_ name: String, isDirectory: Bool) throws -> [UInt8] {
            let text = isDirectory ? name : name + ";1"
            var bytes: [UInt8] = []
            bytes.reserveCapacity(text.utf16.count * 2)
            for unit in text.utf16 {
                bytes.append(UInt8(unit >> 8))
                bytes.append(UInt8(unit & 0xFF))
            }
            guard bytes.count <= ISO9660Image.maxJolietIdentifierBytes else {
                throw ISO9660Error.nameTooLong(name)
            }
            return bytes
        }
    }

    /// Проверка длины Joliet-имени вынесена отдельно: 33 байта заголовка
    /// записи + идентификатор + возможный паддинг должны влезть в 255 байт,
    /// то есть идентификатор не длиннее 221 байта (110 символов UCS-2).
    private static let maxJolietIdentifierBytes = 221

    // MARK: - Записи каталогов и path table

    private static let fixedDate: [UInt8] = [
        UInt8(fixedYear - 1900), 1, 1, 0, 0, 0, 0,
    ]

    private static func directoryRecordLength(identifier: [UInt8]) -> Int {
        // 33 байта полей + идентификатор + байт паддинга при чётной длине.
        33 + identifier.count + (identifier.count % 2 == 0 ? 1 : 0)
    }

    private static func directoryRecord(
        identifier: [UInt8],
        extent: UInt32,
        dataLength: UInt32,
        isDirectory: Bool,
        date: [UInt8] = fixedDate
    ) -> [UInt8] {
        let length = directoryRecordLength(identifier: identifier)
        var record = [UInt8](repeating: 0, count: length)
        record[0] = UInt8(length)
        record[1] = 0
        putBoth32(extent, &record, 2)
        putBoth32(dataLength, &record, 10)
        for (offset, byte) in date.enumerated() {
            record[18 + offset] = byte
        }
        record[25] = isDirectory ? 0x02 : 0x00
        record[26] = 0
        record[27] = 0
        putBoth16(1, &record, 28)
        record[32] = UInt8(identifier.count)
        for (offset, byte) in identifier.enumerated() {
            record[33 + offset] = byte
        }
        return record
    }

    private struct ChildRecord {
        let identifier: [UInt8]
        let isDirectory: Bool
        let directory: DirectoryNode?
        let file: FileEntry?
    }

    private static func childRecords(_ directory: DirectoryNode, joliet: Bool) -> [ChildRecord] {
        var children: [ChildRecord] = []
        for child in directory.subdirectories.values {
            children.append(ChildRecord(
                identifier: joliet ? child.jolietIdentifier : child.isoIdentifier,
                isDirectory: true,
                directory: child,
                file: nil
            ))
        }
        for file in directory.files {
            children.append(ChildRecord(
                identifier: joliet ? file.jolietIdentifier : file.isoIdentifier,
                isDirectory: false,
                directory: nil,
                file: file
            ))
        }
        children.sort { $0.identifier.lexicographicallyPrecedes($1.identifier) }
        return children
    }

    /// Сумма длин записей с учётом правила ECMA-119: запись каталога не
    /// пересекает границу логического блока (2048 байт), остаток блока
    /// добивается нулями.
    private static func paddedDirectoryLength(_ lengths: [Int]) -> Int {
        var total = 0
        for length in lengths {
            let offsetInBlock = total % blockSize
            if offsetInBlock != 0 && offsetInBlock + length > blockSize {
                total += blockSize - offsetInBlock
            }
            total += length
        }
        return total
    }

    private static func appendRecord(_ record: [UInt8], to bytes: inout [UInt8]) {
        let offsetInBlock = bytes.count % blockSize
        if offsetInBlock != 0 && offsetInBlock + record.count > blockSize {
            bytes.append(contentsOf: [UInt8](repeating: 0, count: blockSize - offsetInBlock))
        }
        bytes.append(contentsOf: record)
    }

    private static func directoryBytes(_ directory: DirectoryNode, joliet: Bool) -> UInt32 {
        var lengths = [
            directoryRecordLength(identifier: [0x00]),
            directoryRecordLength(identifier: [0x01]),
        ]
        for child in childRecords(directory, joliet: joliet) {
            lengths.append(directoryRecordLength(identifier: child.identifier))
        }
        return UInt32(paddedDirectoryLength(lengths))
    }

    private static func directoryData(_ directory: DirectoryNode, joliet: Bool) -> [UInt8] {
        var bytes: [UInt8] = []
        let extent = joliet ? directory.jolietExtent : directory.isoExtent
        let dataLength = joliet ? directory.jolietDataLength : directory.isoDataLength
        appendRecord(directoryRecord(
            identifier: [0x00],
            extent: extent,
            dataLength: dataLength,
            isDirectory: true
        ), to: &bytes)
        let parent = directory.parent ?? directory
        appendRecord(directoryRecord(
            identifier: [0x01],
            extent: joliet ? parent.jolietExtent : parent.isoExtent,
            dataLength: joliet ? parent.jolietDataLength : parent.isoDataLength,
            isDirectory: true
        ), to: &bytes)
        for child in childRecords(directory, joliet: joliet) {
            if let childDirectory = child.directory {
                appendRecord(directoryRecord(
                    identifier: child.identifier,
                    extent: joliet ? childDirectory.jolietExtent : childDirectory.isoExtent,
                    dataLength: joliet
                        ? childDirectory.jolietDataLength
                        : childDirectory.isoDataLength,
                    isDirectory: true
                ), to: &bytes)
            } else if let file = child.file {
                appendRecord(directoryRecord(
                    identifier: child.identifier,
                    extent: file.extent,
                    dataLength: UInt32(file.size),
                    isDirectory: false
                ), to: &bytes)
            }
        }
        return bytes
    }

    private static func pathTableRecordLength(identifier: [UInt8]) -> Int {
        // 8 байт полей + идентификатор + паддинг при нечётной длине.
        8 + identifier.count + (identifier.count % 2 == 1 ? 1 : 0)
    }

    private static func pathTableBytes(_ directories: [DirectoryNode], joliet: Bool) -> Int {
        directories.reduce(0) { total, directory in
            let identifier = joliet ? directory.jolietIdentifier : directory.isoIdentifier
            return total + pathTableRecordLength(identifier: identifier)
        }
    }

    private static func pathTable(
        _ directories: [DirectoryNode],
        joliet: Bool,
        bigEndian: Bool
    ) -> [UInt8] {
        var bytes: [UInt8] = []
        for directory in directories {
            let identifier = joliet ? directory.jolietIdentifier : directory.isoIdentifier
            let length = pathTableRecordLength(identifier: identifier)
            var record = [UInt8](repeating: 0, count: length)
            record[0] = UInt8(identifier.count)
            record[1] = 0
            let extent = joliet ? directory.jolietExtent : directory.isoExtent
            if bigEndian {
                putBE32(extent, &record, 2)
                putBE16(UInt16(directory.parent?.number ?? 1), &record, 6)
            } else {
                putLE32(extent, &record, 2)
                putLE16(UInt16(directory.parent?.number ?? 1), &record, 6)
            }
            for (offset, byte) in identifier.enumerated() {
                record[8 + offset] = byte
            }
            bytes.append(contentsOf: record)
        }
        return bytes
    }

    // MARK: - Дескрипторы тома

    private static func volumeDescriptor(
        type: UInt8,
        joliet: Bool,
        totalSectors: UInt32,
        pathTableSize: UInt32,
        pathTableL: UInt32,
        pathTableM: UInt32,
        rootRecord: [UInt8]
    ) -> Data {
        var bytes = [UInt8](repeating: 0, count: blockSize)
        bytes[0] = type
        write("CD001", into: &bytes, at: 1, length: 5)
        bytes[6] = 1
        if joliet {
            // UCS-2 уровень 3: escape-последовательность `%/E`.
            bytes[88] = 0x25
            bytes[89] = 0x2F
            bytes[90] = 0x45
            fillJolietSpaces(&bytes, at: 8, length: 32)
            fillJolietSpaces(&bytes, at: 40, length: 32)
            writeJoliet("STEAD_OCI", into: &bytes, at: 40, length: 32)
            fillJolietSpaces(&bytes, at: 190, length: 512)
            fillJolietSpaces(&bytes, at: 702, length: 111)
        } else {
            fillSpaces(&bytes, at: 8, length: 32)
            fillSpaces(&bytes, at: 40, length: 32)
            write("STEAD_OCI", into: &bytes, at: 40, length: 32)
            fillSpaces(&bytes, at: 190, length: 512)
            fillSpaces(&bytes, at: 702, length: 111)
        }
        putBoth32(totalSectors, &bytes, 80)
        putBoth16(1, &bytes, 120)
        putBoth16(1, &bytes, 124)
        putBoth16(UInt16(blockSize), &bytes, 128)
        putBoth32(pathTableSize, &bytes, 132)
        putLE32(pathTableL, &bytes, 140)
        putLE32(0, &bytes, 144)
        putBE32(pathTableM, &bytes, 148)
        putBE32(0, &bytes, 152)
        for (offset, byte) in rootRecord.enumerated() {
            bytes[156 + offset] = byte
        }
        // Фиксированные даты: 2026-01-01 00:00:00 UTC, зона — 0.
        let date = Array("2026010100000000".utf8) + [UInt8(0)]
        for offset in [813, 830] {
            for (index, byte) in date.enumerated() {
                bytes[offset + index] = byte
            }
        }
        let unset = Array(String(repeating: "0", count: 16).utf8) + [UInt8(0)]
        for offset in [847, 864] {
            for (index, byte) in unset.enumerated() {
                bytes[offset + index] = byte
            }
        }
        bytes[881] = 1
        return Data(bytes)
    }

    private static func terminator() -> Data {
        var bytes = [UInt8](repeating: 0, count: blockSize)
        bytes[0] = 255
        write("CD001", into: &bytes, at: 1, length: 5)
        bytes[6] = 1
        return Data(bytes)
    }

    // MARK: - Запись

    private static func writeContents(of entry: FileEntry, to handle: FileHandle) throws {
        var written: Int64 = 0
        switch entry.input.source {
        case .data(let data):
            if !data.isEmpty {
                try handle.write(contentsOf: data)
            }
            written = Int64(data.count)
        case .file(let url):
            let reader: FileHandle
            do {
                reader = try FileHandle(forReadingFrom: url)
            } catch {
                throw ISO9660Error.io("\(entry.input.path): \(error.localizedDescription)")
            }
            defer { try? reader.close() }
            while written < entry.size {
                let remaining = entry.size - written
                let request = Int(min(Int64(1 << 20), remaining))
                let chunk: Data
                do {
                    chunk = try reader.read(upToCount: request) ?? Data()
                } catch {
                    throw ISO9660Error.io("\(entry.input.path): \(error.localizedDescription)")
                }
                if chunk.isEmpty { break }
                try handle.write(contentsOf: chunk)
                written += Int64(chunk.count)
            }
        }
        guard written == entry.size else {
            throw ISO9660Error.io("файл \(entry.input.path) изменился во время записи")
        }
        let remainder = Int(entry.size % Int64(blockSize))
        if remainder != 0 {
            try handle.write(contentsOf: Data(count: blockSize - remainder))
        }
    }

    private static func sectorCount(_ byteCount: Int) -> Int {
        max(1, (byteCount + blockSize - 1) / blockSize)
    }

    private static func appendPadded(_ data: inout Data, _ bytes: [UInt8]) {
        data.append(contentsOf: bytes)
        let remainder = bytes.count % blockSize
        if remainder != 0 {
            data.append(Data(count: blockSize - remainder))
        }
    }

    // MARK: - Байтовые поля

    private static func write(_ text: String, into bytes: inout [UInt8], at offset: Int, length: Int) {
        let source = Array(text.utf8)
        for index in 0..<min(source.count, length) {
            bytes[offset + index] = source[index]
        }
    }

    private static func fillSpaces(_ bytes: inout [UInt8], at offset: Int, length: Int) {
        for index in 0..<length {
            bytes[offset + index] = 0x20
        }
    }

    private static func fillJolietSpaces(_ bytes: inout [UInt8], at offset: Int, length: Int) {
        guard length >= 2 else { return }
        var index = 0
        while index + 1 < length {
            bytes[offset + index] = 0x00
            bytes[offset + index + 1] = 0x20
            index += 2
        }
    }

    private static func writeJoliet(
        _ text: String,
        into bytes: inout [UInt8],
        at offset: Int,
        length: Int
    ) {
        var index = 0
        for unit in text.utf16 where index + 1 < length {
            bytes[offset + index] = UInt8(unit >> 8)
            bytes[offset + index + 1] = UInt8(unit & 0xFF)
            index += 2
        }
    }

    private static func putLE16(_ value: UInt16, _ bytes: inout [UInt8], _ offset: Int) {
        bytes[offset] = UInt8(value & 0xFF)
        bytes[offset + 1] = UInt8(value >> 8)
    }

    private static func putBE16(_ value: UInt16, _ bytes: inout [UInt8], _ offset: Int) {
        bytes[offset] = UInt8(value >> 8)
        bytes[offset + 1] = UInt8(value & 0xFF)
    }

    private static func putBoth16(_ value: UInt16, _ bytes: inout [UInt8], _ offset: Int) {
        putLE16(value, &bytes, offset)
        putBE16(value, &bytes, offset + 2)
    }

    private static func putLE32(_ value: UInt32, _ bytes: inout [UInt8], _ offset: Int) {
        bytes[offset] = UInt8(value & 0xFF)
        bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 2] = UInt8((value >> 16) & 0xFF)
        bytes[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    private static func putBE32(_ value: UInt32, _ bytes: inout [UInt8], _ offset: Int) {
        bytes[offset] = UInt8((value >> 24) & 0xFF)
        bytes[offset + 1] = UInt8((value >> 16) & 0xFF)
        bytes[offset + 2] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 3] = UInt8(value & 0xFF)
    }

    private static func putBoth32(_ value: UInt32, _ bytes: inout [UInt8], _ offset: Int) {
        putLE32(value, &bytes, offset)
        putBE32(value, &bytes, offset + 4)
    }
}
