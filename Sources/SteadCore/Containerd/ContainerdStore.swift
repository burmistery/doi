import Foundation
import Ext4Kit
import OCIKit
import DockerStoreKit

public struct ContainerdSyncReport: Equatable, Sendable {
    public var images = 0
    public var addedImages: [String] = []
    public var removedImages: [String] = []
    public var addedLayers = 0
    public var removedContent: [String] = []
    public var removedSnapshots: [String] = []
    public var changed = false
}

/// Синхронизация OCI-хранилища iPhone с корнем containerd на `images.img`
/// целиком силами iPhone (lwext4), пока ВМ выключена: content store,
/// метаданные образов и снапшоты слоёв в обеих BoltDB containerd, распаковка
/// слоёв напрямую в `fs` снапшотов и сборка мусора после удаления образов.
public enum ContainerdStore {
    public static func sync(
        imagesDisk: URL,
        layout: ImageLayout,
        log: @Sendable (String) -> Void = { _ in }
    ) throws -> ContainerdSyncReport {
        var report = ContainerdSyncReport()
        let volume = try Ext4Volume(path: imagesDisk.path)
        defer { try? volume.unmount() }

        // Старый формат подготовки образов (расклад /steady-oci, карта
        // снапшотов, маркеры гостя) не поддерживается: удаляем его целиком,
        // а образы заново раскладываем из OCI-хранилища iPhone.
        let legacyPaths = [
            "/steady-oci",
            "/stead-snapshots.map",
            "/stead-test-image.ready",
            "/stead-image-ready",
        ]
        let hasLegacy = legacyPaths.contains { volume.exists($0) }
        if hasLegacy {
            log("старый формат диска образов найден — удаляю его и раскладываю образы заново из хранилища iPhone")
            removeRecursive(volume: volume, path: ContainerdLayout.contentRoot)
            removeRecursive(volume: volume, path: ContainerdLayout.metadataRoot)
            removeRecursive(volume: volume, path: ContainerdLayout.snapshotterRoot)
            for path in legacyPaths {
                removeRecursive(volume: volume, path: path)
            }
        }
        try ensureLayout(on: volume)
        let now = Date()

        let metaData: Data?
        if volume.exists(ContainerdLayout.metadataDB) {
            metaData = try volume.readFile(ContainerdLayout.metadataDB)
        } else {
            metaData = nil
        }
        let meta = try ContainerdMetaDB(data: metaData)
        let snapshotterData: Data?
        if volume.exists(ContainerdLayout.snapshotterDB) {
            snapshotterData = try volume.readFile(ContainerdLayout.snapshotterDB)
        } else {
            snapshotterData = nil
        }
        let snapshotter = try ContainerdSnapshotterDB(data: snapshotterData)
        let initiallyMutated = meta.mutated || snapshotter.mutated

        let descriptors = try layout.images()
        var localKeys: Set<String> = []
        var processed: [(descriptor: OCIDescriptor, canonical: String, manifest: OCIArchive.Manifest)] = []

        for descriptor in descriptors {
            guard let rawReference = descriptor.reference, !rawReference.isEmpty else {
                log("расклад OCI: пропускаю дескриптор без org.opencontainers.image.ref.name")
                continue
            }
            let canonical = ImageName.key(rawReference)
            localKeys.insert(canonical)
            if descriptor.mediaType.contains("index") {
                throw ContainerdSyncError.unsupportedLayer("индекс \(rawReference): нужен одно-платформенный манифест")
            }
            let manifest = try OCIArchive.loadManifest(layout: layout, reference: rawReference)
            processed.append((descriptor, canonical, manifest))
        }

        for item in processed {
            let canonical = item.canonical
            let manifest = item.manifest
            let descriptor = item.descriptor
            let manifestSize = layout.blobSize(manifest.manifestDigest) ?? 0
            if manifestSize == 0 {
                throw ContainerdSyncError.missingLayer("манифест \(canonical): блоб \(manifest.manifestDigest) пуст или отсутствует")
            }
            if descriptor.size != 0, descriptor.size != manifestSize {
                throw ContainerdSyncError.blobSizeMismatch(
                    blob: manifest.manifestDigest,
                    expected: descriptor.size,
                    actual: manifestSize
                )
            }
            report.images += 1

            let alreadyImage = meta.imageTargetDigest(canonical) == manifest.manifestDigest
            if alreadyImage {
                log("образ \(ImageName.display(of: canonical)): уже в containerd")
            } else {
                log("образ \(ImageName.display(of: canonical)): раскладываю на диск iPhone")
            }

            let configSize = layout.blobSize(manifest.configDigest) ?? 0
            guard configSize > 0 else {
                throw ContainerdSyncError.missingLayer("конфиг \(manifest.configDigest) образа \(canonical) отсутствует")
            }

            // 1. Блобы: манифест, конфиг и слои — по одной копии в content store,
            // каждая копия сверяется по sha256 и размеру.
            try copyBlob(
                volume: volume,
                layout: layout,
                digest: manifest.manifestDigest,
                expectedSize: manifestSize,
                meta: meta
            )
            try copyBlob(
                volume: volume,
                layout: layout,
                digest: manifest.configDigest,
                expectedSize: configSize,
                meta: meta
            )
            for layer in manifest.layers {
                try copyBlob(
                    volume: volume,
                    layout: layout,
                    digest: layer.digest,
                    expectedSize: Int64(layer.size),
                    meta: meta
                )
            }

            var manifestLabels: [String: String] = [
                "containerd.io/gc.ref.content.config": manifest.configDigest
            ]
            for (index, layer) in manifest.layers.enumerated() {
                manifestLabels["containerd.io/gc.ref.content.l.\(index)"] = layer.digest
            }
            _ = meta.ensureContent(
                digest: manifest.manifestDigest,
                size: manifestSize,
                labels: manifestLabels,
                now: now
            )

            // 2. Снапшоты слоёв: цепочка chainID, распаковка каждого слоя в
            // собственный fs (overlayfs lowerdir), без копирования родителей.
            let chainIDs = manifest.chainIDs
            var parentChainID: String? = nil
            if !manifest.layers.isEmpty {
                log("образ \(ImageName.display(of: canonical)): слоёв \(manifest.layers.count), проверяю снапшоты")
            }
            for (index, layer) in manifest.layers.enumerated() {
                guard let chainID = chainIDs.indices.contains(index) ? chainIDs[index] : nil else {
                    throw ContainerdSyncError.corruptMetadata("не удалось вычислить chainID слоя \(index)")
                }
                let ready = try snapshotReady(
                    volume: volume,
                    chainID: chainID,
                    meta: meta,
                    snapshotter: snapshotter
                )
                if !ready {
                    let backendKey = try createLayerSnapshot(
                        volume: volume,
                        chainID: chainID,
                        parentChainID: parentChainID,
                        layer: layer,
                        meta: meta,
                        snapshotter: snapshotter,
                        now: now,
                        log: log,
                        imageDisplay: ImageName.display(of: canonical),
                        layerIndex: index,
                        layerCount: manifest.layers.count
                    )
                    _ = backendKey
                    report.addedLayers += 1
                } else {
                    if let backendKey = meta.metaSnapshotBackend(chainID) {
                        _ = meta.ensureMetaSnapshot(
                            chainID: chainID,
                            backendKey: backendKey,
                            parentChainID: parentChainID,
                            now: now
                        )
                    }
                }
                _ = meta.ensureContent(
                    digest: layer.digest,
                    size: Int64(layer.size),
                    labels: ["containerd.io/uncompressed": layer.diffID],
                    now: now
                )
                parentChainID = chainID
            }

            // 3. Метка конфига: containerd считает образ распакованным, если
            // снапшот с последним chainID существует и защищён gc.ref.snapshot.
            if let topChainID = chainIDs.last {
                _ = meta.ensureContent(
                    digest: manifest.configDigest,
                    size: configSize,
                    labels: ["containerd.io/gc.ref.snapshot.\(ContainerdLayout.snapshotterName)": topChainID],
                    now: now
                )
            }

            // 4. Запись образа в meta.db (namespace moby).
            if meta.ensureImage(
                canonical: canonical,
                annotationReference: canonical,
                targetDigest: manifest.manifestDigest,
                targetMediaType: descriptor.mediaType,
                targetSize: manifestSize,
                now: now
            ) {
                report.addedImages.append(canonical)
            }
        }

        // 5. Удалить образы, которых больше нет в хранилище iPhone, и собрать
        // недостижимые блобы/снапшоты, сохранив контейнеры и их снапшоты.
        let staleImages = meta.imageKeys().subtracting(localKeys).sorted()
        for canonical in staleImages {
            meta.removeImage(canonical)
            report.removedImages.append(canonical)
            log("образ \(ImageName.display(of: canonical)): удалён из containerd (нет в хранилище iPhone)")
        }

        let backendBeforeSweep: [String: String] = Dictionary(
            uniqueKeysWithValues: meta.metaSnapshotKeys().compactMap { chain in
                guard let backend = meta.metaSnapshotBackend(chain) else { return nil }
                return (chain, backend)
            }
        )
        let mark = meta.markReachable()
        let swept = meta.sweep(keeping: mark)
        report.removedContent = swept.removedContent
        report.removedSnapshots = swept.removedSnapshots
        for digest in swept.removedContent {
            if let path = ContainerdLayout.blobPath(digest), volume.exists(path) {
                try? volume.removeFile(path)
            }
        }
        let backendAfterSweep = Set(meta.metaSnapshotKeys().compactMap { meta.metaSnapshotBackend($0) })
        var snapshotIDs = snapshotter.snapshotIDs()
        for chainID in swept.removedSnapshots {
            guard let backendKey = backendBeforeSweep[chainID] else { continue }
            let id = snapshotIDs[backendKey]
            snapshotter.removeSnapshot(backendKey)
            snapshotIDs.removeValue(forKey: backendKey)
            if let id {
                removeSnapshotDirectory(volume: volume, id: id)
            }
        }
        // Осиротевшие бэкенды снаппшоттера (например, после аварии во время
        // распаковки): в meta.db на них никто не ссылается.
        for (backendKey, id) in snapshotIDs where !backendAfterSweep.contains(backendKey) {
            if backendKey.hasPrefix("moby/") {
                snapshotter.removeSnapshot(backendKey)
                removeSnapshotDirectory(volume: volume, id: id)
            }
        }
        // Каталоги снапшотов без записи в metadata.db (авария во время
        // распаковки) — убираем, чтобы не копить мусор на images.img.
        let knownIDs = Set(snapshotIDs.values)
        if let entries = try? volume.listDirectory(ContainerdLayout.snapshotterSnapshots) {
            for entry in entries {
                guard entry.isDirectory, let id = UInt64(entry.name), !knownIDs.contains(id) else { continue }
                removeSnapshotDirectory(volume: volume, id: id)
            }
        }

        // 6. Записать изменённые БД. Если ничего не изменилось, файлы не
        // трогаем — повторный запуск не перезаписывает диск.
        if meta.mutated || initiallyMutated || !volume.exists(ContainerdLayout.metadataDB) {
            let bytes = try meta.serialized()
            try volume.writeFile(ContainerdLayout.metadataDB, data: bytes)
            report.changed = true
        }
        if snapshotter.mutated || initiallyMutated || !volume.exists(ContainerdLayout.snapshotterDB) {
            let bytes = try snapshotter.serialized()
            try volume.writeFile(ContainerdLayout.snapshotterDB, data: bytes)
            report.changed = true
        }
        if !report.addedImages.isEmpty || !report.removedImages.isEmpty || report.addedLayers > 0 {
            report.changed = true
        }
        log("containerd на iPhone: образов \(processed.count), новых слоёв \(report.addedLayers), удалено образов \(report.removedImages.count), удалено блобов \(swept.removedContent.count), удалено снапшотов \(swept.removedSnapshots.count)")
        return report
    }

    private static func ensureLayout(on volume: Ext4Volume) throws {
        for path in [
            ContainerdLayout.blobPathPrefix,
            ContainerdLayout.ingestDirectory,
            ContainerdLayout.metadataRoot,
            ContainerdLayout.snapshotterRoot,
            ContainerdLayout.snapshotterSnapshots,
        ] {
            try volume.ensureDirectory(path)
        }
    }

    private static func copyBlob(
        volume: Ext4Volume,
        layout: ImageLayout,
        digest: String,
        expectedSize: Int64,
        meta: ContainerdMetaDB
    ) throws {
        guard let destination = ContainerdLayout.blobPath(digest) else {
            throw ContainerdSyncError.corruptMetadata("непонятный digest блоба: \(digest)")
        }
        let source: URL
        do {
            source = try layout.blobURL(for: digest)
        } catch {
            throw ContainerdSyncError.missingLayer("\(digest): нет файла в раскладе")
        }
        let metadataSize = meta.contentSize(digest)
        if metadataSize == expectedSize, volume.exists(destination) {
            return
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: source.path)
        let sourceSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        guard sourceSize == expectedSize else {
            throw ContainerdSyncError.blobSizeMismatch(blob: digest, expected: expectedSize, actual: sourceSize)
        }
        if volume.exists(destination) {
            try? volume.removeFile(destination)
        }
        let written = try volume.writeFile(destination, streamFrom: source)
        let expectedHex = String(digest.dropFirst("sha256:".count)).lowercased()
        guard written.bytes == Int(expectedSize), written.sha256 == expectedHex else {
            try? volume.removeFile(destination)
            throw ContainerdSyncError.blobDigestMismatch(
                blob: digest,
                expected: expectedHex,
                actual: "\(written.sha256) (\(written.bytes) байт)"
            )
        }
    }

    private static func snapshotDirectory(id: UInt64) -> String {
        ContainerdLayout.snapshotterSnapshots + "/\(id)"
    }

    private static func snapshotFilesystem(id: UInt64) -> String {
        snapshotDirectory(id: id) + "/fs"
    }

    private static func snapshotReady(
        volume: Ext4Volume,
        chainID: String,
        meta: ContainerdMetaDB,
        snapshotter: ContainerdSnapshotterDB
    ) throws -> Bool {
        guard let backendKey = meta.metaSnapshotBackend(chainID),
              snapshotter.snapshotExists(backendKey),
              let id = snapshotter.snapshotIDs()[backendKey] else { return false }
        let fs = snapshotFilesystem(id: id)
        guard volume.exists(fs), volume.isDirectory(fs) else { return false }
        guard volume.exists(snapshotDirectory(id: id) + "/work") else {
            try volume.mkdir(snapshotDirectory(id: id) + "/work")
            try volume.setMode(snapshotDirectory(id: id) + "/work", mode: 0o711)
            return true
        }
        return true
    }

    private static func createLayerSnapshot(
        volume: Ext4Volume,
        chainID: String,
        parentChainID: String?,
        layer: OCIArchive.LayerBlob,
        meta: ContainerdMetaDB,
        snapshotter: ContainerdSnapshotterDB,
        now: Date,
        log: @Sendable (String) -> Void,
        imageDisplay: String,
        layerIndex: Int,
        layerCount: Int
    ) throws -> String {
        let sequence = meta.nextSnapshotSequence()
        let backendKey = "moby/\(sequence)/\(chainID)"
        let id = snapshotter.maxSnapshotID() + 1
        let parentBackend = parentChainID.flatMap { meta.metaSnapshotBackend($0) }
        if parentChainID != nil && parentBackend == nil {
            throw ContainerdSyncError.corruptMetadata("нет родительского снапшота \(parentChainID ?? "") для слоя \(chainID)")
        }
        let dir = snapshotDirectory(id: id)
        let fs = snapshotFilesystem(id: id)
        let work = dir + "/work"
        try volume.ensureDirectory(dir)
        try volume.ensureDirectory(fs)
        try volume.ensureDirectory(work)
        try volume.setMode(dir, mode: 0o700)
        try volume.setMode(fs, mode: 0o755)
        try volume.setMode(work, mode: 0o711)

        let started = Date()
        log("образ \(imageDisplay): слой \(layerIndex + 1)/\(layerCount) — распаковываю файлы слоя overlayfs в \(chainID.prefix(19))…")
        let result: LayerApplyReport
        do {
            result = try StreamingLayerExtractor.apply(
                volume: volume,
                root: fs,
                layerURL: layer.url,
                expectedDiffID: layer.diffID,
                whiteoutMode: .native
            )
        } catch {
            removeSnapshotDirectory(volume: volume, id: id)
            throw error
        }
        let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
        if result.warnings.isEmpty {
            log("образ \(imageDisplay): слой \(layerIndex + 1)/\(layerCount) распакован за \(seconds) с (записей \(result.appliedEntries))")
        } else {
            log("образ \(imageDisplay): слой \(layerIndex + 1)/\(layerCount) распакован за \(seconds) с, предупреждений \(result.warnings.count)")
        }
        _ = snapshotter.ensureSnapshot(
            backendKey: backendKey,
            id: id,
            parentBackendKey: parentBackend,
            inodes: Int64(max(1, result.appliedEntries)),
            size: Int64(layer.size),
            now: now
        )
        _ = meta.ensureMetaSnapshot(
            chainID: chainID,
            backendKey: backendKey,
            parentChainID: parentChainID,
            now: now
        )
        return backendKey
    }

    private static func removeSnapshotDirectory(volume: Ext4Volume, id: UInt64) {
        let path = snapshotDirectory(id: id)
        removeRecursive(volume: volume, path: path)
    }

    private static func removeRecursive(volume: Ext4Volume, path: String) {
        guard volume.exists(path) else { return }
        if volume.isDirectory(path) {
            if let children = try? volume.listDirectory(path) {
                for child in children {
                    removeRecursive(volume: volume, path: path + "/" + child.name)
                }
            }
            try? volume.removeDirectory(path)
        } else {
            try? volume.remove(path)
        }
    }
}
