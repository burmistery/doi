import Foundation

/// Минимальный читатель и пересборщик файлов BoltDB (bbolt v1.3), нужный
/// iPhone, чтобы вести метаданные containerd прямо в `images.img` без запуска
/// гостя. Движок bbolt не переносится: существующее дерево bucket'ов/ключей
/// разбирается целиком, неизвестные ключи сохраняются, изменённое дерево
/// записывается новым валидным файлом (meta-страницы, leaf/branch-страницы,
/// checksum FNV-1a).
///
/// Ограничение: файл не открывается конкурентно (вызывающий обязан убедиться,
/// что ВМ выключена и `images.img` не смонтирован в госте).
public enum BoltDBError: Error, Equatable, CustomStringConvertible {
    case tooSmall
    case badMagic
    case badVersion(Int)
    case badPageSize(Int)
    case badChecksum
    case truncatedPage(Int)
    case malformed(String)
    case tooManyPages

    public var description: String {
        switch self {
        case .tooSmall: return "файл BoltDB слишком мал"
        case .badMagic: return "BoltDB: неверная сигнатура"
        case .badVersion(let v): return "BoltDB: неподдерживаемая версия \(v)"
        case .badPageSize(let size): return "BoltDB: неверный размер страницы \(size)"
        case .badChecksum: return "BoltDB: контрольная сумма meta-страницы не сходится"
        case .truncatedPage(let id): return "BoltDB: страница \(id) за пределами файла"
        case .malformed(let reason): return "BoltDB: \(reason)"
        case .tooManyPages: return "BoltDB: слишком много страниц"
        }
    }
}

/// Bucket bbolt: значения-байты, вложенные bucket'ы и счётчик sequence.
public final class BoltBucket {
    public var values: [Data: Data] = [:]
    public var buckets: [Data: BoltBucket] = [:]
    public var sequence: UInt64 = 0

    public init() {}

    public func bucket(_ key: String) -> BoltBucket? {
        buckets[Data(key.utf8)]
    }

    public func value(_ key: String) -> Data? {
        values[Data(key.utf8)]
    }

    public func setValue(_ key: String, _ value: Data) {
        values[Data(key.utf8)] = value
    }

    public func setValue(_ key: String, _ value: String) {
        values[Data(key.utf8)] = Data(value.utf8)
    }

    public func removeValue(_ key: String) {
        values.removeValue(forKey: Data(key.utf8))
    }

    @discardableResult
    public func ensureBucket(_ key: String) -> BoltBucket {
        let data = Data(key.utf8)
        if let existing = buckets[data] { return existing }
        let created = BoltBucket()
        buckets[data] = created
        return created
    }

    public func ensureBucket(_ key: Data) -> BoltBucket {
        if let existing = buckets[key] { return existing }
        let created = BoltBucket()
        buckets[key] = created
        return created
    }

    public func removeBucket(_ key: String) {
        buckets.removeValue(forKey: Data(key.utf8))
    }
}

/// Разобранный и готовый к пересборке файл BoltDB.
public struct BoltDB {
    public let pageSize: Int
    public let txid: UInt64
    public let root: BoltBucket

    public static let magic: UInt32 = 0xED0CDAED
    public static let version: UInt32 = 2
    public static let pageHeaderSize = 16
    public static let branchPageFlag: UInt16 = 0x01
    public static let leafPageFlag: UInt16 = 0x02
    public static let metaPageFlag: UInt16 = 0x04
    public static let freelistPageFlag: UInt16 = 0x10
    public static let bucketLeafFlag: UInt32 = 0x01
    public static let metaSize = 64

    public init(pageSize: Int = 4096, txid: UInt64 = 1, root: BoltBucket = BoltBucket()) {
        self.pageSize = pageSize
        self.txid = txid
        self.root = root
    }

    // MARK: - Чтение

    public init(data: Data) throws {
        guard data.count >= 4096 * 2 else { throw BoltDBError.tooSmall }
        func metaAt(_ offset: Int, pageID: UInt64) throws -> (meta: Meta, valid: Bool) {
            guard offset + BoltDB.metaSize <= data.count else { throw BoltDBError.tooSmall }
            let pageFlags = data.u16le(offset + 8)
            let magic = data.u32le(offset + 16)
            let version = data.u32le(offset + 20)
            let pageSize = Int(data.u32le(offset + 24))
            let stored = data.u64le(offset + 16 + 56)
            let body = data.subdata(in: (offset + 16)..<(offset + 16 + 56))
            let sum = BoltDB.fnv1a64(body)
            var meta = Meta()
            meta.root = data.u64le(offset + 32)
            meta.rootSequence = data.u64le(offset + 40)
            meta.freelist = data.u64le(offset + 48)
            meta.pgid = data.u64le(offset + 56)
            meta.txid = data.u64le(offset + 64)
            meta.pageSize = pageSize
            let valid = magic == BoltDB.magic
                && version == BoltDB.version
                && pageSize >= 1024
                && (pageSize & (pageSize - 1)) == 0
                && (pageFlags & BoltDB.metaPageFlag) != 0
                && stored == sum
            _ = pageID
            return (meta, valid)
        }

        // Размер страницы читаем из meta0 (смещение 24 внутри страницы 0),
        // затем проверяем обе meta-страницы и берём валидную с большим txid.
        let candidateSize = Int(data.u32le(24))
        guard candidateSize >= 1024, candidateSize <= 65536, (candidateSize & (candidateSize - 1)) == 0 else {
            throw BoltDBError.badPageSize(candidateSize)
        }
        guard data.count >= candidateSize * 2 else { throw BoltDBError.tooSmall }
        let meta0 = try metaAt(0, pageID: 0)
        let meta1 = try metaAt(candidateSize, pageID: 1)
        let chosen: Meta
        if meta0.valid && (!meta1.valid || meta0.meta.txid >= meta1.meta.txid) {
            chosen = meta0.meta
        } else if meta1.valid {
            chosen = meta1.meta
        } else {
            // Проверяем сигнатуру, чтобы отличить «не тот формат» от порчи.
            if data.u32le(16) != BoltDB.magic && data.u32le(candidateSize + 16) != BoltDB.magic {
                throw BoltDBError.badMagic
            }
            if data.u32le(20) != BoltDB.version && data.u32le(candidateSize + 20) != BoltDB.version {
                throw BoltDBError.badVersion(Int(data.u32le(20)))
            }
            throw BoltDBError.badChecksum
        }
        guard chosen.pageSize >= 1024, (chosen.pageSize & (chosen.pageSize - 1)) == 0 else {
            throw BoltDBError.badPageSize(chosen.pageSize)
        }
        self.pageSize = chosen.pageSize
        self.txid = chosen.txid
        let bucket = BoltBucket()
        bucket.sequence = chosen.rootSequence
        let reader = PageReader(data: data, pageSize: chosen.pageSize, totalPages: chosen.pgid == 0 ? UInt64(data.count / chosen.pageSize) : min(chosen.pgid, UInt64(data.count / chosen.pageSize)))
        try reader.readLeafOrBranch(pageID: chosen.root, into: bucket, depth: 0)
        self.root = bucket
    }

    private struct Meta {
        var root: UInt64 = 0
        var rootSequence: UInt64 = 0
        var freelist: UInt64 = 0
        var pgid: UInt64 = 0
        var txid: UInt64 = 0
        var pageSize: Int = 4096
    }

    private final class PageReader {
        let data: Data
        let pageSize: Int
        let totalPages: UInt64
        var visiting = Set<UInt64>()

        init(data: Data, pageSize: Int, totalPages: UInt64) {
            self.data = data
            self.pageSize = pageSize
            self.totalPages = totalPages
        }

        func pageBounds(_ pageID: UInt64) throws -> (start: Int, flags: UInt16, count: Int, overflow: Int) {
            guard pageID < totalPages else { throw BoltDBError.truncatedPage(Int(pageID)) }
            let start = Int(pageID) * pageSize
            guard start + 16 <= data.count else { throw BoltDBError.truncatedPage(Int(pageID)) }
            let flags = data.u16le(start + 8)
            let count = Int(data.u16le(start + 10))
            let overflow = Int(data.u32le(start + 12))
            guard overflow < 1_000_000 else { throw BoltDBError.tooManyPages }
            let end = start + (overflow + 1) * pageSize
            guard end <= data.count else { throw BoltDBError.truncatedPage(Int(pageID)) }
            return (start, flags, count, overflow)
        }

        func readLeafOrBranch(pageID: UInt64, into bucket: BoltBucket, depth: Int) throws {
            guard depth < 64 else { throw BoltDBError.malformed("дерево страниц слишком глубокое") }
            guard !visiting.contains(pageID) else { throw BoltDBError.malformed("цикл страниц") }
            visiting.insert(pageID)
            defer { visiting.remove(pageID) }
            let page = try pageBounds(pageID)
            if (page.flags & BoltDB.branchPageFlag) != 0 {
                for index in 0..<page.count {
                    let element = page.start + 16 + index * 16
                    guard element + 16 <= data.count else { throw BoltDBError.malformed("branch-элемент за пределами файла") }
                    let child = data.u64le(element + 8)
                    try readLeafOrBranch(pageID: child, into: bucket, depth: depth + 1)
                }
                return
            }
            guard (page.flags & BoltDB.leafPageFlag) != 0 else {
                throw BoltDBError.malformed("страница \(pageID) не leaf и не branch (flags=\(page.flags))")
            }
            try readLeaf(pageStart: page.start, count: page.count, into: bucket, depth: depth)
        }

        func readLeaf(pageStart: Int, count: Int, into bucket: BoltBucket, depth: Int) throws {
            for index in 0..<count {
                let element = pageStart + 16 + index * 16
                guard element + 16 <= data.count else { throw BoltDBError.malformed("leaf-элемент за пределами файла") }
                let flags = data.u32le(element)
                let pos = Int(data.u32le(element + 4))
                let ksize = Int(data.u32le(element + 8))
                let vsize = Int(data.u32le(element + 12))
                let keyStart = element + pos
                guard pos >= 0, ksize >= 0, vsize >= 0,
                      keyStart >= 0, keyStart + ksize + vsize <= data.count else {
                    throw BoltDBError.malformed("ключ/значение leaf за пределами файла")
                }
                let key = data.subdata(in: keyStart..<(keyStart + ksize))
                let value = data.subdata(in: (keyStart + ksize)..<(keyStart + ksize + vsize))
                if (flags & BoltDB.bucketLeafFlag) != 0 {
                    try parseBucketHeader(value, into: key, parent: bucket, depth: depth)
                } else {
                    bucket.values[key] = value
                }
            }
        }

        func parseBucketHeader(_ value: Data, into key: Data, parent: BoltBucket, depth: Int) throws {
            guard value.count >= 16 else { throw BoltDBError.malformed("заголовок bucket короче 16 байт") }
            let rootPage = value.u64le(0)
            let sequence = value.u64le(8)
            let child = BoltBucket()
            child.sequence = sequence
            if rootPage == 0 {
                // Inline-bucket: после заголовка лежит сразу leaf-страница.
                guard value.count >= 16 + 16 else { throw BoltDBError.malformed("inline-bucket без страницы") }
                let inline = value.subdata(in: 16..<value.count)
                let inlineReader = InlineReader(data: inline)
                try inlineReader.readLeaf(into: child)
            } else {
                try readLeafOrBranch(pageID: rootPage, into: child, depth: depth + 1)
            }
            parent.buckets[key] = child
        }
    }

    private struct InlineReader {
        let data: Data

        func readLeaf(into bucket: BoltBucket) throws {
            guard data.count >= 16 else { throw BoltDBError.malformed("inline leaf короче 16 байт") }
            let count = Int(data.u16le(10))
            for index in 0..<count {
                let element = 16 + index * 16
                guard element + 16 <= data.count else { throw BoltDBError.malformed("inline leaf-элемент за пределами") }
                let flags = data.u32le(element)
                let pos = Int(data.u32le(element + 4))
                let ksize = Int(data.u32le(element + 8))
                let vsize = Int(data.u32le(element + 12))
                let keyStart = element + pos
                guard keyStart >= 0, keyStart + ksize + vsize <= data.count else {
                    throw BoltDBError.malformed("inline ключ/значение за пределами")
                }
                let key = data.subdata(in: keyStart..<(keyStart + ksize))
                let value = data.subdata(in: (keyStart + ksize)..<(keyStart + ksize + vsize))
                if (flags & BoltDB.bucketLeafFlag) != 0 {
                    guard value.count >= 16 else { throw BoltDBError.malformed("вложенный inline-bucket повреждён") }
                    let child = BoltBucket()
                    child.sequence = value.u64le(8)
                    let rootPage = value.u64le(0)
                    if rootPage == 0 {
                        let nested = value.subdata(in: 16..<value.count)
                        try InlineReader(data: nested).readLeaf(into: child)
                    } else {
                        // Вложенный inline-bucket с внешней страницей в границах
                        // inline-значения невозможен; это повреждение.
                        throw BoltDBError.malformed("inline-bucket ссылается на внешнюю страницу")
                    }
                    bucket.buckets[key] = child
                } else {
                    bucket.values[key] = value
                }
            }
        }
    }

    // MARK: - Запись

    public func serialized() throws -> Data {
        guard pageSize >= 1024, (pageSize & (pageSize - 1)) == 0 else {
            throw BoltDBError.badPageSize(pageSize)
        }
        let writer = PageWriter(pageSize: pageSize)
        // Страница 2 — пустой freelist; файл пересобирается целиком, поэтому
        // свободных страниц нет.
        writer.writeFreelist(pageID: 2)
        let rootPage = try writer.encodeBucket(root)
        let nextPage = writer.nextPage
        let newTxid = max(txid &+ 1, 1)
        var file = Data(count: Int(nextPage) * pageSize)
        for (id, bytes) in writer.pages {
            let start = Int(id) * pageSize
            file.replaceSubrange(start..<(start + bytes.count), with: bytes)
        }
        try BoltDB.writeMeta(
            into: &file,
            pageID: 0,
            pageSize: pageSize,
            rootPage: rootPage,
            rootSequence: root.sequence,
            freelist: 2,
            nextPage: nextPage,
            txid: newTxid
        )
        try BoltDB.writeMeta(
            into: &file,
            pageID: 1,
            pageSize: pageSize,
            rootPage: rootPage,
            rootSequence: root.sequence,
            freelist: 2,
            nextPage: nextPage,
            txid: newTxid
        )
        return file
    }

    /// Записать файл BoltDB атомарно (tmp + rename).
    public func write(to url: URL) throws {
        let data = try serialized()
        let temp = url.appendingPathExtension("stead-bolt-tmp")
        try data.write(to: temp, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: url)
        }
    }

    private final class PageWriter {
        let pageSize: Int
        var nextPage: UInt64 = 3
        var pages: [UInt64: Data] = [:]

        init(pageSize: Int) {
            self.pageSize = pageSize
        }

        func allocate(pages count: Int) -> UInt64 {
            let id = nextPage
            nextPage += UInt64(max(1, count))
            return id
        }

        func writeFreelist(pageID: UInt64) {
            var bytes = Data(count: pageSize)
            bytes.writeU32le(0, UInt32(pageID))
            bytes.writeU16le(8, BoltDB.freelistPageFlag)
            bytes.writeU16le(10, 0)
            bytes.writeU32le(12, 0)
            pages[pageID] = bytes
        }

        private struct Entry {
            let key: Data
            let value: Data
            let isBucket: Bool
        }

        func encodeBucket(_ bucket: BoltBucket) throws -> UInt64 {
            var entries: [Entry] = []
            entries.reserveCapacity(bucket.values.count + bucket.buckets.count)
            for (key, value) in bucket.values {
                entries.append(Entry(key: key, value: value, isBucket: false))
            }
            for (key, child) in bucket.buckets {
                let childPage = try encodeBucket(child)
                var header = Data(count: 16)
                header.writeU64le(0, childPage)
                header.writeU64le(8, child.sequence)
                entries.append(Entry(key: key, value: header, isBucket: true))
            }
            entries.sort { lhs, rhs in lhs.key.lexicographicallyPrecedes(rhs.key) }
            return try encodeEntries(entries)
        }

        /// Упаковать отсортированные элементы в leaf-страницы и, если их
        /// больше одной, построить над ними branch-уровни.
        private func encodeEntries(_ entries: [Entry]) throws -> UInt64 {
            if entries.isEmpty {
                return try makeLeaf([])
            }
            var leaves: [(firstKey: Data, pageID: UInt64)] = []
            var current: [Entry] = []
            var currentSize = 16
            for entry in entries {
                let entrySize = 16 + entry.key.count + entry.value.count
                if !current.isEmpty && currentSize + entrySize > pageSize {
                    let pageID = try makeLeaf(current)
                    leaves.append((current[0].key, pageID))
                    current = []
                    currentSize = 16
                }
                current.append(entry)
                currentSize += entrySize
            }
            if !current.isEmpty {
                let pageID = try makeLeaf(current)
                leaves.append((current[0].key, pageID))
            }
            if leaves.count == 1 {
                return leaves[0].pageID
            }
            var level = leaves
            while level.count > 1 {
                var branches: [(firstKey: Data, pageID: UInt64)] = []
                var group: [Data: UInt64] = [:]
                var keys: [Data] = []
                var size = 16
                func flush() throws {
                    guard !keys.isEmpty else { return }
                    let pageID = try makeBranch(keys: keys, childPages: group)
                    branches.append((keys[0], pageID))
                    group = [:]
                    keys = []
                    size = 16
                }
                for item in level {
                    let entrySize = 16 + item.firstKey.count
                    if !keys.isEmpty && size + entrySize > pageSize {
                        try flush()
                    }
                    keys.append(item.firstKey)
                    group[item.firstKey] = item.pageID
                    size += entrySize
                }
                try flush()
                level = branches
            }
            return level[0].pageID
        }

        private func makeLeaf(_ entries: [Entry]) throws -> UInt64 {
            var payload = Data()
            let elementsSize = 16 + entries.count * 16
            var dataOffset = elementsSize - 16 // pos считается от начала элемента
            var elementArea = Data(count: entries.count * 16)
            var valueArea = Data()
            for (index, entry) in entries.enumerated() {
                let elementIndex = index * 16
                let keyOffsetFromElement = UInt32(dataOffset - index * 16)
                elementArea.writeU32le(elementIndex, entry.isBucket ? BoltDB.bucketLeafFlag : 0)
                elementArea.writeU32le(elementIndex + 4, keyOffsetFromElement)
                elementArea.writeU32le(elementIndex + 8, UInt32(entry.key.count))
                elementArea.writeU32le(elementIndex + 12, UInt32(entry.value.count))
                valueArea.append(entry.key)
                valueArea.append(entry.value)
                dataOffset += entry.key.count + entry.value.count
            }
            payload.append(elementArea)
            payload.append(valueArea)
            let total = 16 + payload.count
            let pagesNeeded = max(1, (total + pageSize - 1) / pageSize)
            let pageID = allocate(pages: pagesNeeded)
            var page = Data(count: pagesNeeded * pageSize)
            page.writeU64le(0, pageID)
            page.writeU16le(8, BoltDB.leafPageFlag)
            page.writeU16le(10, UInt16(entries.count))
            page.writeU32le(12, UInt32(pagesNeeded - 1))
            page.replaceSubrange(16..<(16 + payload.count), with: payload)
            pages[pageID] = page
            return pageID
        }

        private func makeBranch(keys: [Data], childPages: [Data: UInt64]) throws -> UInt64 {
            var payload = Data()
            let elementsSize = 16 + keys.count * 16
            var dataOffset = elementsSize - 16
            var elementArea = Data(count: keys.count * 16)
            var valueArea = Data()
            for (index, key) in keys.enumerated() {
                let elementIndex = index * 16
                guard let child = childPages[key] else {
                    throw BoltDBError.malformed("нет дочерней страницы для branch-ключа")
                }
                elementArea.writeU32le(elementIndex, UInt32(dataOffset - index * 16))
                elementArea.writeU32le(elementIndex + 4, UInt32(key.count))
                elementArea.writeU64le(elementIndex + 8, child)
                valueArea.append(key)
                dataOffset += key.count
            }
            payload.append(elementArea)
            payload.append(valueArea)
            let total = 16 + payload.count
            let pagesNeeded = max(1, (total + pageSize - 1) / pageSize)
            let pageID = allocate(pages: pagesNeeded)
            var page = Data(count: pagesNeeded * pageSize)
            page.writeU64le(0, pageID)
            page.writeU16le(8, BoltDB.branchPageFlag)
            page.writeU16le(10, UInt16(keys.count))
            page.writeU32le(12, UInt32(pagesNeeded - 1))
            page.replaceSubrange(16..<(16 + payload.count), with: payload)
            pages[pageID] = page
            return pageID
        }
    }

    private static func writeMeta(
        into file: inout Data,
        pageID: UInt64,
        pageSize: Int,
        rootPage: UInt64,
        rootSequence: UInt64,
        freelist: UInt64,
        nextPage: UInt64,
        txid: UInt64
    ) throws {
        guard file.count >= (Int(pageID) + 1) * pageSize else { throw BoltDBError.tooSmall }
        let pageStart = Int(pageID) * pageSize
        var page = Data(count: pageSize)
        page.writeU64le(0, pageID)
        page.writeU16le(8, BoltDB.metaPageFlag)
        page.writeU16le(10, 0)
        page.writeU32le(12, 0)
        let metaOffset = 16
        page.writeU32le(metaOffset + 0, magic)
        page.writeU32le(metaOffset + 4, version)
        page.writeU32le(metaOffset + 8, UInt32(pageSize))
        page.writeU32le(metaOffset + 12, 0)
        page.writeU64le(metaOffset + 16, rootPage)
        page.writeU64le(metaOffset + 24, rootSequence)
        page.writeU64le(metaOffset + 32, freelist)
        page.writeU64le(metaOffset + 40, nextPage)
        page.writeU64le(metaOffset + 48, txid)
        let body = page.subdata(in: (metaOffset + 0)..<(metaOffset + 56))
        let checksum = fnv1a64(body)
        page.writeU64le(metaOffset + 56, checksum)
        file.replaceSubrange(pageStart..<(pageStart + pageSize), with: page)
    }

    public static func fnv1a64(_ data: Data) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return hash
    }

    // MARK: - Кодирование чисел containerd (Go binary.PutVarint / PutUvarint)

    public static func varint(_ value: Int64) -> Data {
        var ux = UInt64(bitPattern: value) << 1
        if value < 0 { ux = ~ux }
        return uvarint(ux)
    }

    public static func uvarint(_ value: UInt64) -> Data {
        var result = Data()
        var v = value
        while v >= 0x80 {
            result.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        result.append(UInt8(v))
        return result
    }

    public static func decodeVarint(_ data: Data) -> Int64 {
        let ux = decodeUvarint(data)
        var value = Int64(bitPattern: ux >> 1)
        if ux & 1 != 0 { value = ~value }
        return value
    }

    public static func decodeUvarint(_ data: Data) -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        for byte in data {
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { break }
            shift += 7
        }
        return result
    }
}

// MARK: - Little-endian чтение/запись

extension Data {
    func u16le(_ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else { return 0 }
        let base = startIndex + offset
        return UInt16(self[base]) | (UInt16(self[base + 1]) << 8)
    }

    func u32le(_ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        let base = startIndex + offset
        return UInt32(self[base])
            | (UInt32(self[base + 1]) << 8)
            | (UInt32(self[base + 2]) << 16)
            | (UInt32(self[base + 3]) << 24)
    }

    func u64le(_ offset: Int) -> UInt64 {
        guard offset >= 0, offset + 8 <= count else { return 0 }
        let base = startIndex + offset
        var value: UInt64 = 0
        for index in 0..<8 {
            value |= UInt64(self[base + index]) << UInt64(index * 8)
        }
        return value
    }

    mutating func writeU16le(_ offset: Int, _ value: UInt16) {
        guard offset >= 0, offset + 2 <= count else { return }
        let base = startIndex + offset
        self[base] = UInt8(value & 0xFF)
        self[base + 1] = UInt8((value >> 8) & 0xFF)
    }

    mutating func writeU32le(_ offset: Int, _ value: UInt32) {
        guard offset >= 0, offset + 4 <= count else { return }
        let base = startIndex + offset
        for index in 0..<4 {
            self[base + index] = UInt8((value >> UInt32(index * 8)) & 0xFF)
        }
    }

    mutating func writeU64le(_ offset: Int, _ value: UInt64) {
        guard offset >= 0, offset + 8 <= count else { return }
        let base = startIndex + offset
        for index in 0..<8 {
            self[base + index] = UInt8((value >> UInt64(index * 8)) & 0xFF)
        }
    }
}
