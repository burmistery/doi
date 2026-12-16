import Foundation
import OCIKit

public enum ContainerdSyncError: Error, Equatable, CustomStringConvertible {
    case unreadableMetadata(String)
    case corruptMetadata(String)
    case layerDiffIDMismatch(layer: String, expected: String, actual: String)
    case blobDigestMismatch(blob: String, expected: String, actual: String)
    case blobSizeMismatch(blob: String, expected: Int64, actual: Int64)
    case missingLayer(String)
    case unsupportedLayer(String)
    case guestRunning

    public var description: String {
        switch self {
        case .unreadableMetadata(let reason): return "метаданные containerd не читаются: \(reason)"
        case .corruptMetadata(let reason): return "метаданные containerd повреждены: \(reason)"
        case .layerDiffIDMismatch(let layer, let expected, let actual):
            return "слой \(layer): diff_id не сошёлся (ожидали \(expected), получили \(actual))"
        case .blobDigestMismatch(let blob, let expected, let actual):
            return "блоб \(blob): sha256 не сошёлся (ожидали \(expected), получили \(actual))"
        case .blobSizeMismatch(let blob, let expected, let actual):
            return "блоб \(blob): размер \(actual) вместо \(expected)"
        case .missingLayer(let path): return "в раскладе нет слоя: \(path)"
        case .unsupportedLayer(let reason): return "слой не поддерживается: \(reason)"
        case .guestRunning: return "ВМ запущена — править images.img на iPhone нельзя"
        }
    }
}

/// Кодирование времени в формате Go `time.Time.MarshalBinary` (версия 1),
/// которым containerd пишет `createdat`/`updatedat`.
public enum GoTime {
    public static func encode(_ date: Date) -> Data {
        var result = Data(count: 15)
        result[0] = 1
        let unix = Int64(date.timeIntervalSince1970.rounded(.down))
        let seconds = UInt64(bitPattern: unix + 62_135_596_800)
        let nanos = UInt32(max(0, min(999_999_999, Int((date.timeIntervalSince1970 - Double(unix)) * 1_000_000_000))))
        for index in 0..<8 {
            result[1 + index] = UInt8((seconds >> UInt64((7 - index) * 8)) & 0xFF)
        }
        for index in 0..<4 {
            result[9 + index] = UInt8((nanos >> UInt32((3 - index) * 8)) & 0xFF)
        }
        // Смещение зоны — UTC (0 минут).
        result[13] = 0
        result[14] = 0
        return result
    }

    public static func decode(_ data: Data) -> Date? {
        guard data.count == 15, data[data.startIndex] == 1 else { return nil }
        let base = data.startIndex
        var seconds: UInt64 = 0
        for index in 0..<8 {
            seconds = (seconds << 8) | UInt64(data[base + 1 + index])
        }
        var nanos: UInt32 = 0
        for index in 0..<4 {
            nanos = (nanos << 8) | UInt32(data[base + 9 + index])
        }
        let unix = Int64(bitPattern: seconds) - 62_135_596_800
        return Date(timeIntervalSince1970: Double(unix) + Double(nanos) / 1_000_000_000)
    }
}

/// Пути внутри `images.img` (корень `images.img` = `/var/lib/containerd`).
public enum ContainerdLayout {
    public static let contentRoot = "/io.containerd.content.v1.content"
    public static let blobsDirectory = contentRoot + "/blobs/sha256"
    public static let ingestDirectory = contentRoot + "/ingest"
    public static let metadataRoot = "/io.containerd.metadata.v1.bolt"
    public static let metadataDB = metadataRoot + "/meta.db"
    public static let snapshotterRoot = "/io.containerd.snapshotter.v1.overlayfs"
    public static let snapshotterDB = snapshotterRoot + "/metadata.db"
    public static let snapshotterSnapshots = snapshotterRoot + "/snapshots"
    public static let blobPathPrefix = contentRoot + "/blobs/sha256/"
    public static let snapshotterName = "overlayfs"
    public static let namespace = "moby"

    public static func blobPath(_ digest: String) -> String? {
        guard digest.hasPrefix("sha256:") else { return nil }
        let hex = String(digest.dropFirst("sha256:".count))
        guard hex.count == 64, hex.allSatisfy({ "0123456789abcdefABCDEF".contains($0) }) else { return nil }
        return blobPathPrefix + hex.lowercased()
    }
}

/// Читаемая и изменяемая обёртка над `meta.db` containerd (BoltDB).
public final class ContainerdMetaDB {
    public let boltDB: BoltDB
    public let root: BoltBucket
    public let version: BoltBucket
    public let namespace: BoltBucket
    public let content: BoltBucket
    public let blobs: BoltBucket
    public let images: BoltBucket
    public let snapshots: BoltBucket
    public let containers: BoltBucket
    public let leases: BoltBucket
    public var mutated = false

    /// Существующая БД или (nil) свежая: `v1/version = 4` и пустые bucket'ы
    /// namespace `moby`, как их создаёт containerd 2.4 при первом запуске.
    public init(data: Data?) throws {
        if let data, !data.isEmpty {
            do {
                boltDB = try BoltDB(data: data)
            } catch {
                throw ContainerdSyncError.unreadableMetadata(String(describing: error))
            }
            root = boltDB.root
            version = root.ensureBucket("v1")
            if version.value("version") == nil {
                version.setValue("version", BoltDB.varint(4))
                mutated = true
            }
        } else {
            root = BoltBucket()
            version = root.ensureBucket("v1")
            version.setValue("version", BoltDB.varint(4))
            boltDB = BoltDB(pageSize: 4096, txid: 1, root: root)
            mutated = true
        }
        namespace = version.ensureBucket(ContainerdLayout.namespace)
        content = namespace.ensureBucket("content")
        blobs = content.ensureBucket("blob")
        _ = content.ensureBucket("ingests")
        images = namespace.ensureBucket("images")
        snapshots = namespace.ensureBucket("snapshots").ensureBucket(ContainerdLayout.snapshotterName)
        containers = namespace.ensureBucket("containers")
        leases = namespace.ensureBucket("leases")
    }

    public func serialized() throws -> Data {
        try BoltDB(pageSize: boltDB.pageSize, txid: boltDB.txid, root: root).serialized()
    }

    @discardableResult
    private func set(_ bucket: BoltBucket, _ key: String, _ value: Data) -> Bool {
        if bucket.values[Data(key.utf8)] == value { return false }
        bucket.setValue(key, value)
        return true
    }

    // MARK: - Content store

    public func contentSize(_ digest: String) -> Int64? {
        guard let bucket = blobs.bucket(digest), let data = bucket.value("size") else { return nil }
        return BoltDB.decodeVarint(data)
    }

    public func contentLabels(_ digest: String) -> [String: String] {
        guard let bucket = blobs.bucket(digest)?.bucket("labels") else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in bucket.values {
            result[String(decoding: key, as: UTF8.self)] = String(decoding: value, as: UTF8.self)
        }
        return result
    }

    @discardableResult
    public func ensureContent(digest: String, size: Int64, labels: [String: String], now: Date) -> Bool {
        var changed = false
        let isNew = blobs.bucket(digest) == nil
        let bucket = blobs.ensureBucket(digest)
        if isNew {
            changed = true
            bucket.setValue("createdat", GoTime.encode(now))
        }
        var touched = false
        let sizeData = BoltDB.varint(size)
        if bucket.value("size") != sizeData {
            bucket.setValue("size", sizeData)
            touched = true
        }
        if !labels.isEmpty {
            let existing = bucket.bucket("labels")
            let labelBucket = existing ?? bucket.ensureBucket("labels")
            for (key, value) in labels {
                if labelBucket.values[Data(key.utf8)] != Data(value.utf8) {
                    labelBucket.setValue(key, value)
                    touched = true
                }
            }
        }
        if isNew || touched {
            bucket.setValue("updatedat", GoTime.encode(now))
            changed = true
        }
        if changed { mutated = true }
        return changed
    }

    public func removeContent(_ digest: String) {
        guard blobs.buckets[Data(digest.utf8)] != nil else { return }
        blobs.removeBucket(digest)
        mutated = true
    }

    // MARK: - Images

    public func imageKeys() -> Set<String> {
        Set(images.buckets.keys.map { String(decoding: $0, as: UTF8.self) })
    }

    public func imageTargetDigest(_ canonical: String) -> String? {
        guard let data = images.bucket(canonical)?.bucket("target")?.value("digest") else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    @discardableResult
    public func ensureImage(
        canonical: String,
        annotationReference: String,
        targetDigest: String,
        targetMediaType: String,
        targetSize: Int64,
        now: Date
    ) -> Bool {
        var changed = false
        let isNew = images.buckets[Data(canonical.utf8)] == nil
        let bucket = images.ensureBucket(canonical)
        if isNew {
            bucket.setValue("createdat", GoTime.encode(now))
            changed = true
        }
        var touched = false
        let target = bucket.ensureBucket("target")
        if set(target, "digest", Data(targetDigest.utf8)) { touched = true }
        if set(target, "mediatype", Data(targetMediaType.utf8)) { touched = true }
        if set(target, "size", BoltDB.varint(targetSize)) { touched = true }
        let annotations = bucket.ensureBucket("annotations")
        if set(annotations, "org.opencontainers.image.ref.name", Data(annotationReference.utf8)) { touched = true }
        if isNew || touched {
            bucket.setValue("updatedat", GoTime.encode(now))
            changed = true
        }
        if changed { mutated = true }
        return changed
    }

    public func removeImage(_ canonical: String) {
        guard images.buckets[Data(canonical.utf8)] != nil else { return }
        images.removeBucket(canonical)
        mutated = true
    }

    // MARK: - Metadata snapshots (v1/moby/snapshots/overlayfs)

    public func metaSnapshotBackend(_ chainID: String) -> String? {
        guard let data = snapshots.bucket(chainID)?.value("name") else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public func metaSnapshotParent(_ chainID: String) -> String? {
        guard let data = snapshots.bucket(chainID)?.value("parent") else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public func metaSnapshotKeys() -> Set<String> {
        Set(snapshots.buckets.keys.map { String(decoding: $0, as: UTF8.self) })
    }

    /// Следующий номер backend-ключа. containerd хранит его в sequence
    /// bucket'а `snapshots/overlayfs`; свои ключи нумеруем так же, чтобы
    /// последующие снапшоты из гостя не столкнулись.
    public func nextSnapshotSequence() -> UInt64 {
        var maxUsed = snapshots.sequence
        for (_, bucket) in snapshots.buckets {
            guard let data = bucket.value("name"), let text = String(data: data, encoding: .utf8) else { continue }
            let parts = text.split(separator: "/")
            if parts.count >= 2, let value = UInt64(parts[1]) {
                maxUsed = max(maxUsed, value)
            }
        }
        let next = maxUsed + 1
        snapshots.sequence = next
        mutated = true
        return next
    }

    @discardableResult
    public func ensureMetaSnapshot(chainID: String, backendKey: String, parentChainID: String?, now: Date) -> Bool {
        var changed = false
        let isNew = snapshots.buckets[Data(chainID.utf8)] == nil
        let bucket = snapshots.ensureBucket(chainID)
        if isNew {
            bucket.setValue("createdat", GoTime.encode(now))
            changed = true
        }
        var touched = false
        if set(bucket, "name", Data(backendKey.utf8)) { touched = true }
        if let parentChainID {
            if set(bucket, "parent", Data(parentChainID.utf8)) { touched = true }
        }
        if isNew || touched {
            bucket.setValue("updatedat", GoTime.encode(now))
            changed = true
        }
        if let parentChainID {
            let parent = snapshots.ensureBucket(parentChainID)
            let children = parent.ensureBucket("children")
            if children.values[Data(chainID.utf8)] == nil {
                children.values[Data(chainID.utf8)] = Data()
                changed = true
            }
        }
        if changed { mutated = true }
        return changed
    }

    public func removeMetaSnapshot(_ chainID: String) {
        guard let bucket = snapshots.bucket(chainID) else { return }
        if let parentData = bucket.value("parent"),
           let parent = String(data: parentData, encoding: .utf8),
           let parentBucket = snapshots.bucket(parent)?.bucket("children") {
            parentBucket.removeValue(chainID)
        }
        snapshots.removeBucket(chainID)
        mutated = true
    }

    // MARK: - Mark/sweep

    public struct GCResult: Equatable {
        public var removedContent: [String] = []
        public var removedSnapshots: [String] = []
    }

    /// Граф достижимости: от образов, контейнеров, lease'ов и меток
    /// `gc.root` по меткам `gc.ref.content*` и `gc.ref.snapshot.*`.
    public struct MarkSet {
        public var content: Set<String> = []
        public var snapshots: Set<String> = []
    }

    public func markReachable() -> MarkSet {
        var mark = MarkSet()
        var queue: [String] = []

        func markContent(_ digest: String) {
            if mark.content.insert(digest).inserted { queue.append(digest) }
        }

        func markSnapshot(_ chainID: String) {
            guard !chainID.isEmpty, !mark.snapshots.contains(chainID) else { return }
            mark.snapshots.insert(chainID)
            if let parent = metaSnapshotParent(chainID) {
                markSnapshot(parent)
            }
        }

        func visitContent(_ digest: String) {
            guard let bucket = blobs.bucket(digest) else { return }
            guard let labels = bucket.bucket("labels") else { return }
            for (keyData, valueData) in labels.values {
                let key = String(decoding: keyData, as: UTF8.self)
                let value = String(decoding: valueData, as: UTF8.self)
                if key.hasPrefix("containerd.io/gc.ref.content") {
                    if value.hasPrefix("sha256:") { markContent(value) }
                } else if key.hasPrefix("containerd.io/gc.ref.snapshot.") {
                    markSnapshot(value)
                }
            }
        }

        // Образы.
        for (keyData, imageBucket) in images.buckets {
            _ = keyData
            if let target = imageBucket.bucket("target")?.value("digest") {
                markContent(String(decoding: target, as: UTF8.self))
            }
            // Метки образа тоже могут ссылаться на контент/снапшоты.
            if let labels = imageBucket.bucket("labels") {
                for (keyData, valueData) in labels.values {
                    let key = String(decoding: keyData, as: UTF8.self)
                    let value = String(decoding: valueData, as: UTF8.self)
                    if key.hasPrefix("containerd.io/gc.ref.content"), value.hasPrefix("sha256:") {
                        markContent(value)
                    } else if key.hasPrefix("containerd.io/gc.ref.snapshot.") {
                        markSnapshot(value)
                    }
                }
            }
        }

        // Контейнеры: их snapshotKey (именно с большой K — так ключ пишет
        // containerd в meta.db) защищает снапшот и всю цепочку родителей.
        for (_, container) in containers.buckets {
            if let keyData = container.value("snapshotKey"),
               let snapshotterData = container.value("snapshotter"),
               String(decoding: snapshotterData, as: UTF8.self) == ContainerdLayout.snapshotterName {
                let key = String(decoding: keyData, as: UTF8.self)
                if !key.isEmpty { markSnapshot(key) }
            }
        }

        // Lease'ы: content/images/snapshots ресурсы.
        for (_, lease) in leases.buckets {
            if let contentBucket = lease.bucket("content") {
                for key in contentBucket.values.keys {
                    markContent(String(decoding: key, as: UTF8.self))
                }
            }
            if let imageBucket = lease.bucket("images") {
                for keyData in imageBucket.values.keys {
                    let key = String(decoding: keyData, as: UTF8.self)
                    if let target = images.bucket(key)?.bucket("target")?.value("digest") {
                        markContent(String(decoding: target, as: UTF8.self))
                    }
                }
            }
            if let snapshotsRoot = lease.bucket("snapshots")?.bucket(ContainerdLayout.snapshotterName) {
                for key in snapshotsRoot.values.keys {
                    markSnapshot(String(decoding: key, as: UTF8.self))
                }
            }
        }

        // Снапшоты с gc.root (lease'ы containerd) — корни.
        for (keyData, bucket) in snapshots.buckets {
            if let labels = bucket.bucket("labels"),
               labels.values[Data("containerd.io/gc.root".utf8)] != nil {
                markSnapshot(String(decoding: keyData, as: UTF8.self))
            }
        }

        while let digest = queue.popLast() {
            visitContent(digest)
        }
        return mark
    }

    /// Удалить из meta.db всё недостижимое. Возвращает удалённые digest'ы и
    /// chainID'ы, чтобы вызывающий убрал бэкенд-снапшоты и файлы блобов.
    public func sweep(keeping mark: MarkSet) -> GCResult {
        var result = GCResult()
        for digest in contentKeys() where !mark.content.contains(digest) {
            removeContent(digest)
            result.removedContent.append(digest)
        }
        for chainID in metaSnapshotKeys() where !mark.snapshots.contains(chainID) {
            removeMetaSnapshot(chainID)
            result.removedSnapshots.append(chainID)
        }
        return result
    }

    public func contentKeys() -> [String] {
        blobs.buckets.keys.map { String(decoding: $0, as: UTF8.self) }
    }
}

/// Обёртка над `metadata.db` overlayfs-снаппшоттера containerd.
public final class ContainerdSnapshotterDB {
    public let boltDB: BoltDB
    public let root: BoltBucket
    public let v1: BoltBucket
    public let snapshots: BoltBucket
    public let parents: BoltBucket
    public var mutated = false

    public init(data: Data?) throws {
        if let data, !data.isEmpty {
            do {
                boltDB = try BoltDB(data: data)
            } catch {
                throw ContainerdSyncError.unreadableMetadata("overlayfs metadata.db: \(error)")
            }
            root = boltDB.root
            v1 = root.ensureBucket("v1")
        } else {
            root = BoltBucket()
            v1 = root.ensureBucket("v1")
            boltDB = BoltDB(pageSize: 4096, txid: 1, root: root)
            mutated = true
        }
        snapshots = v1.ensureBucket("snapshots")
        parents = v1.ensureBucket("parents")
        // containerd выдаёт новый id через bbolt NextSequence() на bucket'е
        // `v1/snapshots`. При пересборке metadata.db из iPhone sequence
        // терялся (становился 0), и первый же контейнер в госте получал id=1,
        // уже занятый снапшотом слоя: rename new-… → snapshots/1 падал с
        // «file exists». Поднимаем sequence до максимального существующего id.
        let maxID = snapshots.buckets.values.compactMap { bucket -> UInt64? in
            guard let data = bucket.value("id") else { return nil }
            return BoltDB.decodeUvarint(data)
        }.max() ?? 0
        if snapshots.sequence < maxID {
            snapshots.sequence = maxID
            mutated = true
        }
    }

    public func serialized() throws -> Data {
        try BoltDB(pageSize: boltDB.pageSize, txid: boltDB.txid, root: root).serialized()
    }

    public func snapshotIDs() -> [String: UInt64] {
        var result: [String: UInt64] = [:]
        for (keyData, bucket) in snapshots.buckets {
            if let idData = bucket.value("id") {
                result[String(decoding: keyData, as: UTF8.self)] = BoltDB.decodeUvarint(idData)
            }
        }
        return result
    }

    public func maxSnapshotID() -> UInt64 {
        snapshotIDs().values.max() ?? 0
    }

    public func snapshotExists(_ backendKey: String) -> Bool {
        snapshots.buckets[Data(backendKey.utf8)] != nil
    }

    @discardableResult
    public func ensureSnapshot(
        backendKey: String,
        id: UInt64,
        parentBackendKey: String?,
        inodes: Int64,
        size: Int64,
        now: Date
    ) -> Bool {
        var changed = false
        let isNew = snapshots.buckets[Data(backendKey.utf8)] == nil
        let bucket = snapshots.ensureBucket(backendKey)
        let stamp = GoTime.encode(now)
        if isNew {
            bucket.setValue("createdat", stamp)
            changed = true
        }
        var touched = false
        let idData = BoltDB.uvarint(id)
        if bucket.value("id") != idData { bucket.setValue("id", idData); touched = true }
        if snapshots.sequence < id {
            snapshots.sequence = id
            changed = true
        }
        let kind = Data([0x03])
        if bucket.value("kind") != kind { bucket.setValue("kind", kind); touched = true }
        let inodeData = BoltDB.varint(inodes)
        if bucket.value("inodes") != inodeData { bucket.setValue("inodes", inodeData); touched = true }
        let sizeData = BoltDB.varint(size)
        if bucket.value("size") != sizeData { bucket.setValue("size", sizeData); touched = true }
        if let parentBackendKey {
            if bucket.value("parent") != Data(parentBackendKey.utf8) {
                bucket.setValue("parent", parentBackendKey)
                touched = true
            }
            if let parentID = snapshotIDs()[parentBackendKey] {
                let key = parentKey(parentID, id)
                if parents.values[key] != Data(backendKey.utf8) {
                    parents.values[key] = Data(backendKey.utf8)
                    changed = true
                }
            }
        }
        if isNew || touched {
            bucket.setValue("updatedat", stamp)
            changed = true
        }
        if changed { mutated = true }
        return changed
    }

    public func setCreatedTimes(backendKey: String, now: Date) {
        guard let bucket = snapshots.bucket(backendKey) else { return }
        let stamp = GoTime.encode(now)
        if bucket.value("createdat") == nil { bucket.setValue("createdat", stamp); mutated = true }
        if bucket.value("updatedat") == nil { bucket.setValue("updatedat", stamp); mutated = true }
    }

    public func removeSnapshot(_ backendKey: String) {
        guard let bucket = snapshots.bucket(backendKey) else { return }
        let id = bucket.value("id").map { BoltDB.decodeUvarint($0) } ?? 0
        let parentName = bucket.value("parent").map { String(decoding: $0, as: UTF8.self) }
        snapshots.removeBucket(backendKey)
        // Убрать связи parents: с входящим id, где ребёнок = id, и исходящим
        // из этого id (ключ начинается с uvarint(id)).
        var keysToRemove: [Data] = []
        for (keyData, valueData) in parents.values {
            if String(decoding: valueData, as: UTF8.self) == backendKey {
                keysToRemove.append(keyData)
                continue
            }
            if let parentID = parentName.flatMap({ snapshotIDs()[$0] }),
               keyData == parentKey(parentID, id) {
                keysToRemove.append(keyData)
            }
        }
        for key in keysToRemove { parents.values.removeValue(forKey: key) }
        mutated = true
    }

    public func parentKey(_ parentID: UInt64, _ childID: UInt64) -> Data {
        var data = BoltDB.uvarint(parentID)
        data.append(0)
        data.append(BoltDB.uvarint(childID))
        return data
    }
}
