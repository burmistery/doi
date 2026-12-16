import Foundation

/// Нативная установка тестового OCI-образа в отдельный ext4-диск iPhone.
///
/// Последовательность в приложении:
/// 1. `ensureLayout` кладёт OCI-расклад в `/steady-oci` на `images.img` (lwext4).
/// 2. Гость монтирует `images.img` в `/var/lib/containerd`, регистрирует образ
///    в containerd без распаковки (`ctr images import --no-unpack`) и создаёт
///    пустые цепочки снапшотов с ключом chainID, записывая карту
///    `/stead-snapshots.map`.
/// 3. `apply` (ВМ на паузе, dockerd/containerd остановлены, диск размонтирован
///    в госте) читает карту и пишет распакованные слои прямо в `fs` снапшотов.
/// 4. После `thaw` containerd видит готовые снапшоты и не распаковывает слои,
///    Docker сразу видит образ.
public enum TestImageInstaller {
    public static let layoutPath = "/steady-oci"
    public static let mapPath = "/stead-snapshots.map"
    public static let readyPath = "/stead-test-image.ready"
    /// Отпечаток архива, из которого разложен `/steady-oci`: по нему видно,
    /// что на диске лежит расклад от этого же файла, а не от прошлого образа.
    public static let sourcePath = layoutPath + "/.stead-source"
    /// Каталог маркеров готовности по образу: для каждого образа свой файл,
    /// чтобы установка нового образа не сбрасывала готовность остальных.
    public static let markerDirectory = "/stead-image-ready"
    public static let nativeSourcePrefix = "layout-v2"

    public enum Error: Swift.Error, Equatable, CustomStringConvertible {
        case mapMissing
        case noSnapshotForImage(String)
        case badFsPath(String)
        case layerMissing(String, Int)
        case layerMapMismatch(String, expected: Int, actual: Int)
        case diffIDMismatch(String, Int, expected: String, actual: String)
        case chainIDMismatch(String, Int, expected: String, actual: String)

        public var description: String {
            switch self {
            case .mapMissing: return "карта снапшотов \(mapPath) не найдена"
            case .noSnapshotForImage(let ref): return "для образа \(ref) нет снапшотов в карте"
            case .badFsPath(let path): return "негодный fs_path в карте: \(path)"
            case .layerMissing(let ref, let index): return "в OCI-архиве нет слоя \(index) для \(ref)"
            case .layerMapMismatch(let ref, let expected, let actual):
                return "в карте для \(ref) слоёв \(actual), в образе \(expected)"
            case .diffIDMismatch(let ref, let index, let expected, let actual):
                return "слой \(index) \(ref): diff_id в карте \(actual) не совпадает с \(expected)"
            case .chainIDMismatch(let ref, let index, let expected, let actual):
                return "слой \(index) \(ref): chain_id в карте \(actual) не совпадает с вычисленным \(expected)"
            }
        }
    }

    /// Отпечаток файла-архива (sha256 содержимого + размер). Считается потоково,
    /// без загрузки образа в память: по нему отличаем новый архив от прежнего.
    public static func archiveFingerprint(_ archive: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        var hasher = SHA256.Hasher()
        var total = 0
        while true {
            let chunk = try handle.read(upToCount: 256 * 1024) ?? Data()
            if chunk.isEmpty { break }
            total += chunk.count
            hasher.update(chunk)
        }
        return "\(hasher.finalizeHex()) \(total)"
    }

    private static func markerFields(_ data: Data) -> [String: String] {
        guard let text = String(data: data, encoding: .utf8) else { return [:] }
        var fields: [String: String] = [:]
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            fields[key] = value
        }
        return fields
    }

    private static func marker(reference: String, layers: Int, source: String) -> Data {
        Data("image=\(reference)\nlayers=\(layers)\nsource=\(source)\n".utf8)
    }

    /// Положить OCI-расклад в `/steady-oci` на диске образов. Если там расклад
    /// от другого архива (другой образ или другое содержимое) — перезаписывает
    /// его и снимает старый маркер готовности.
    /// Возвращает true, если расклад был записан.
    @discardableResult
    public static func ensureLayout(
        imagesDisk: URL,
        archive: URL,
        log: @Sendable (String) -> Void = { _ in }
    ) throws -> Bool {
        let fingerprint = try archiveFingerprint(archive)
        let volume = try Ext4Volume(path: imagesDisk.path)
        if volume.exists(layoutPath + "/index.json"),
           let saved = try? volume.readFile(sourcePath),
           String(data: saved, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == fingerprint {
            try volume.unmount()
            return false
        }
        if volume.exists(layoutPath + "/index.json") {
            log("на диске расклад от другого архива — перезаписываю")
            try clearDirectory(volume, path: layoutPath)
            if volume.exists(readyPath) {
                try? volume.removeFile(readyPath)
            }
        }
        log("раскладываю OCI-образ в \(layoutPath) на ext4")
        let oci = try OCIArchive.load(url: archive)
        try oci.write(to: volume, root: layoutPath)
        try volume.writeFile(sourcePath, data: Data((fingerprint + "\n").utf8))
        try volume.unmount()
        log("OCI-образ записан: слоёв \(oci.layers.count), файлов \(oci.files.count)")
        return true
    }

    /// Нужна ли ещё нативная распаковка слоёв в этот диск.
    public static func needsInstall(imagesDisk: URL, archive: URL?) -> Bool {
        guard let archive, FileManager.default.fileExists(atPath: archive.path) else { return false }
        guard FileManager.default.fileExists(atPath: imagesDisk.path) else { return false }
        guard let fingerprint = try? archiveFingerprint(archive) else { return true }
        guard let volume = try? Ext4Volume(path: imagesDisk.path, readOnly: true) else { return true }
        defer { try? volume.unmount() }
        guard let marker = try? volume.readFile(readyPath) else { return true }
        return markerFields(marker)["source"] != fingerprint
    }

    /// Есть ли на диске незавершённая установка: OCI-расклад записан, а
    /// маркера готовности нет. Такой диск нельзя оставлять: гость
    /// зарегистрирует образ в containerd, но слои в снапшотах будут пустыми.
    public static func hasIncompleteInstall(imagesDisk: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: imagesDisk.path) else { return false }
        guard let volume = try? Ext4Volume(path: imagesDisk.path, readOnly: true) else { return false }
        defer { try? volume.unmount() }
        return volume.exists(layoutPath + "/index.json") && !volume.exists(readyPath)
    }

    /// Распаковать слои OCI-образа в снапшоты containerd на `images.img`.
    ///
    /// Диск должен быть не смонтирован в госте (ВМ на паузе, dockerd и
    /// containerd остановлены): lwext4 открывает файл образа монопольно.
    @discardableResult
    public static func apply(
        imagesDisk: URL,
        archive: URL,
        reference: String? = nil,
        log: @Sendable (String) -> Void = { _ in }
    ) throws -> Int {
        let oci = try OCIArchive.load(url: archive)
        let targetRef = reference ?? oci.reference
        let fingerprint = try archiveFingerprint(archive)
        let volume = try Ext4Volume(path: imagesDisk.path)
        defer { try? volume.unmount() }

        if let marker = try? volume.readFile(readyPath) {
            let fields = markerFields(marker)
            if fields["image"] == targetRef, fields["source"] == fingerprint {
                log("образ \(targetRef) уже установлен из этого архива — пропускаю")
                return 0
            }
            log("маркер готовности от другого образа — распаковываю заново")
            try? volume.removeFile(readyPath)
        }
        guard volume.exists(mapPath) else { throw Error.mapMissing }
        let mapData = try volume.readFile(mapPath)
        let allRows = try SnapshotMap.parse(mapData)
        let rows = SnapshotMap.rows(forImage: targetRef, in: allRows)
        guard !rows.isEmpty else { throw Error.noSnapshotForImage(targetRef) }
        let prepared = oci.layers.map {
            PreparedLayer(digest: $0.digest, diffID: $0.diffID, content: .data($0.data))
        }
        let applied = try applyPrepared(layers: prepared, targetRef: targetRef, rows: rows, volume: volume, log: log)

        let markerData = marker(reference: targetRef, layers: applied, source: fingerprint)
        try volume.writeFile(readyPath, data: markerData)
        log("образ установлен: \(targetRef), слоёв \(applied)")
        return applied
    }

    // MARK: - Многообразовый расклад из OCI-хранилища приложения

    /// Файл маркера готовности образа: имя от канонической ссылки, чтобы
    /// `codercom/code-server:latest` и `docker.io/codercom/code-server:latest`
    /// считались одним образом.
    public static func markerPath(reference: String) -> String {
        let key = ImageName.key(reference)
        return markerDirectory + "/" + SHA256.hex(Data(key.utf8)) + ".ready"
    }

    /// Отпечаток всего OCI-хранилища: содержимое индекса и список достижимых
    /// блобов с размерами. Имена блобов — их sha256, поэтому достаточно
    /// размера и наличия файла, чтобы понять, что расклад тот же.
    public static func layoutFingerprint(_ layout: ImageLayout) throws -> String {
        let descriptors = try layout.images()
        let indexData = (try? Data(contentsOf: layout.indexURL)) ?? Data()
        var hasher = SHA256.Hasher()
        hasher.update(indexData)
        var reachable: Set<String> = []
        for descriptor in descriptors {
            reachable.formUnion(layout.reachableDigests(from: descriptor))
        }
        for digest in reachable.sorted() {
            guard let size = layout.blobSize(digest), layout.hasBlob(digest) else {
                throw OCIArchive.Error.badArchive("в хранилище нет блоба \(digest)")
            }
            hasher.update(Data("\(digest) \(size)\n".utf8))
        }
        return hasher.finalizeHex()
    }

    /// Положить в `/steady-oci` на диске образов расклад всех образов из
    /// OCI-хранилища приложения. Каждый блоб копируется потоково с проверкой
    /// sha256 по имени файла; маркер источника пишется последним. Если расклад
    /// уже от этого хранилища, ничего не переписывает.
    @discardableResult
    public static func ensureLayout(
        imagesDisk: URL,
        layout: ImageLayout,
        log: @Sendable (String) -> Void = { _ in }
    ) throws -> Bool {
        let descriptors = try layout.images()
        let fingerprint = try layoutFingerprint(layout)
        let stamp = "\(nativeSourcePrefix) \(fingerprint)"
        let volume = try Ext4Volume(path: imagesDisk.path)
        do {
            let saved = (try? volume.readFile(sourcePath))
                .flatMap { String(data: $0, encoding: .utf8) }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if volume.exists(layoutPath + "/index.json"), saved == stamp {
                try volume.unmount()
                return false
            }
            let trusted = saved?.hasPrefix(nativeSourcePrefix + " ") == true
                && volume.exists(layoutPath + "/index.json")
            if descriptors.isEmpty {
                if volume.exists(layoutPath) {
                    try clearDirectory(volume, path: layoutPath)
                }
                try volume.writeFile(sourcePath, data: Data((stamp + "\n").utf8))
                try volume.unmount()
                log("OCI-хранилище пустое — расклад на диске очищен")
                return true
            }
            if !trusted {
                if volume.exists(layoutPath) {
                    log("на диске неполный или старый расклад образов — перезаписываю")
                    try clearDirectory(volume, path: layoutPath)
                }
            } else {
                log("дополняю расклад на диске новыми блобами без перезаписи прежних")
            }
            // Снимаем маркер на время записи: если приложение убьют посреди
            // копирования, следующий запуск не поверит недописанным файлам.
            try? volume.removeFile(sourcePath)
            try volume.ensureDirectory(layoutPath + "/blobs/sha256")
            try volume.writeFile(layoutPath + "/oci-layout", data: try Data(contentsOf: layout.layoutURL))
            try volume.writeFile(layoutPath + "/index.json", data: try Data(contentsOf: layout.indexURL))
            var reachable: Set<String> = []
            for descriptor in descriptors {
                reachable.formUnion(layout.reachableDigests(from: descriptor))
            }
            var copiedBytes = 0
            var copiedCount = 0
            for digest in reachable.sorted() {
                guard let hex = ImageLayout.hex(from: digest) else {
                    throw OCIArchive.Error.badDigest(digest)
                }
                let destination = layoutPath + "/blobs/sha256/" + hex
                if trusted, volume.exists(destination) {
                    continue
                }
                let source = try layout.blobURL(for: digest)
                let (_, actual) = try volume.writeFile(destination, streamFrom: source)
                guard actual == hex else {
                    try? volume.removeFile(destination)
                    throw OCIArchive.Error.digestMismatch(
                        "блоб \(digest)", expected: hex, actual: actual
                    )
                }
                copiedCount += 1
                copiedBytes += layout.blobSize(digest).map { Int($0) } ?? 0
            }
            // Лишние блобы от удалённых или обновлённых образов убираем после
            // записи нового индекса: они больше никому не нужны.
            let keep = Set(reachable.compactMap { ImageLayout.hex(from: $0) })
            let directory = layoutPath + "/blobs/sha256"
            for entry in (try? volume.listDirectory(directory)) ?? [] where !entry.isDirectory {
                if !keep.contains(entry.name) {
                    try? volume.removeFile(directory + "/" + entry.name)
                }
            }
            try volume.writeFile(sourcePath, data: Data((stamp + "\n").utf8))
            try volume.unmount()
            log("OCI-расклад на диске образов: образов \(descriptors.count), блобов \(reachable.count), скопировано \(copiedCount) файлов (\(copiedBytes / (1 << 20)) МБ)")
            return true
        } catch {
            try? volume.unmount()
            throw error
        }
    }

    /// Распаковать слои всех образов из OCI-хранилища приложения, для которых
    /// на диске нет актуального маркера. Маркер привязан к манифесту и к
    /// идентификаторам снапшотов из карты: если гость пересоздал снапшоты с
    /// новыми каталогами, слой распакуется заново.
    @discardableResult
    public static func installPending(
        imagesDisk: URL,
        layout: ImageLayout,
        log: @Sendable (String) -> Void = { _ in }
    ) throws -> [String] {
        let descriptors = try layout.images()
        guard !descriptors.isEmpty else { return [] }
        let volume = try Ext4Volume(path: imagesDisk.path)
        defer { try? volume.unmount() }
        guard volume.exists(mapPath) else { throw Error.mapMissing }
        let allRows = try SnapshotMap.parse(volume.readFile(mapPath))
        try volume.ensureDirectory(markerDirectory)
        var installed: [String] = []
        for descriptor in descriptors {
            guard let reference = descriptor.reference else { continue }
            let key = ImageName.key(reference)
            let rows = SnapshotMap.rows(forImage: key, in: allRows)
            guard !rows.isEmpty else { throw Error.noSnapshotForImage(key) }
            let signature = rows.map { "\($0.chainID)#\($0.snapshotID)#\($0.fsPath)" }.joined(separator: ";")
            let source = "\(descriptor.digest) \(signature)"
            let markerFile = markerPath(reference: key)
            if let marker = try? volume.readFile(markerFile) {
                let fields = markerFields(marker)
                if fields["image"] == key, fields["source"] == source {
                    log("образ \(key) уже установлен — пропускаю")
                    continue
                }
            }
            // Потоковый путь: слои в память не грузятся, каждый блоб читается
            // с диска по кускам (на iPhone образ в 377 МБ иначе не помещался
            // в память и импорт тянулся минутами).
            let manifest = try OCIArchive.loadManifest(layout: layout, reference: reference)
            guard manifest.manifestDigest == descriptor.digest else {
                throw OCIArchive.Error.digestMismatch(
                    "манифест \(key)",
                    expected: descriptor.digest,
                    actual: manifest.manifestDigest
                )
            }
            let prepared = manifest.layers.map {
                PreparedLayer(digest: $0.digest, diffID: $0.diffID, content: .file($0.url))
            }
            let applied = try applyPrepared(layers: prepared, targetRef: key, rows: rows, volume: volume, log: log)
            try volume.writeFile(markerFile, data: marker(reference: key, layers: applied, source: source))
            log("образ установлен: \(key), слоёв \(applied)")
            installed.append(key)
        }
        return installed
    }

    private struct PreparedLayer {
        enum Content {
            case data(Data)
            case file(URL)
        }
        let digest: String
        let diffID: String
        let content: Content
    }

    private static func applyPrepared(
        layers: [PreparedLayer],
        targetRef: String,
        rows: [SnapshotMapRow],
        volume: Ext4Volume,
        log: @Sendable (String) -> Void
    ) throws -> Int {
        guard rows.count == layers.count,
              Set(rows.map(\.layerIndex)) == Set(0..<layers.count) else {
            throw Error.layerMapMismatch(targetRef, expected: layers.count, actual: rows.count)
        }
        let expectedChains = OCIArchive.chainIDs(diffIDs: layers.map(\.diffID))

        var applied = 0
        for row in rows {
            guard row.layerIndex < layers.count else {
                throw Error.layerMissing(targetRef, row.layerIndex)
            }
            guard row.fsPath != "-", !row.fsPath.isEmpty else {
                throw Error.badFsPath(row.fsPath)
            }
            let fsRoot = "/" + row.fsPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard fsRoot != "/" else { throw Error.badFsPath(row.fsPath) }
            let layer = layers[row.layerIndex]
            guard row.diffID == layer.diffID else {
                throw Error.diffIDMismatch(targetRef, row.layerIndex, expected: layer.diffID, actual: row.diffID)
            }
            guard row.chainID == expectedChains[row.layerIndex] else {
                throw Error.chainIDMismatch(
                    targetRef, row.layerIndex,
                    expected: expectedChains[row.layerIndex], actual: row.chainID
                )
            }
            let expectedParent = row.layerIndex == 0 ? nil : expectedChains[row.layerIndex - 1]
            guard row.parentChainID == expectedParent else {
                throw Error.chainIDMismatch(
                    targetRef, row.layerIndex,
                    expected: expectedParent ?? "-", actual: row.parentChainID ?? "-"
                )
            }
            try clearDirectory(volume, path: fsRoot)
            let writer = Ext4LayerWriter(volume: volume, root: fsRoot)
            let report: LayerApplyReport
            switch layer.content {
            case .data(let data):
                report = try writer.apply(
                    data: data,
                    compression: .auto,
                    whiteoutMode: .native
                )
            case .file(let url):
                report = try applyFileLayer(
                    url: url,
                    expectedDiffID: layer.diffID,
                    writer: writer,
                    targetRef: targetRef,
                    index: row.layerIndex
                )
            }
            log("слой \(row.layerIndex) (\(layer.diffID.prefix(19))…): записей \(report.appliedEntries), предупреждений \(report.warnings.count), слой \(fsRoot)")
            applied += 1
        }

        return applied
    }

    /// Применить слой, лежащий на диске: gzip распаковывается потоком во
    /// временный tar, sha256 распакованного сверяется с diff_id; несжатый tar
    /// пишется напрямую (его diff_id уже сверен с digest блоба в манифесте).
    private static func applyFileLayer(
        url: URL,
        expectedDiffID: String,
        writer: Ext4LayerWriter,
        targetRef: String,
        index: Int
    ) throws -> LayerApplyReport {
        let prefix = try LayerFileStream.prefix(of: url)
        let isGzip = prefix.count >= 2 && prefix[0] == 0x1F && prefix[1] == 0x8B
        let isZstd = prefix.count >= 4
            && prefix[0] == 0x28 && prefix[1] == 0xB5 && prefix[2] == 0x2F && prefix[3] == 0xFD
        if isZstd {
            throw OCIArchive.Error.badArchive(
                "слой \(index) (\(targetRef)) сжат zstd — потоковая установка его не читает"
            )
        }
        guard isGzip else {
            return try writer.apply(unpackedFileAt: url)
        }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-layer-\(UUID().uuidString).tar")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let actual = try LayerFileStream.gunzip(from: url, to: scratch)
        guard actual == expectedDiffID else {
            throw Error.diffIDMismatch(
                targetRef, index, expected: expectedDiffID, actual: actual
            )
        }
        return try writer.apply(unpackedFileAt: scratch)
    }

    private static func clearDirectory(_ volume: Ext4Volume, path: String) throws {
        let entries = (try? volume.listDirectory(path)) ?? []
        for entry in entries {
            let child = path + "/" + entry.name
            if entry.isDirectory {
                try clearDirectory(volume, path: child)
                try volume.removeDirectory(child)
            } else {
                try? volume.removeFile(child)
            }
        }
    }
}
