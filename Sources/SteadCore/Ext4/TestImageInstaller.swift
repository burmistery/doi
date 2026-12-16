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
        guard rows.count == oci.layers.count,
              Set(rows.map(\.layerIndex)) == Set(0..<oci.layers.count) else {
            throw Error.layerMapMismatch(targetRef, expected: oci.layers.count, actual: rows.count)
        }
        let expectedChains = oci.chainIDs

        var applied = 0
        for row in rows {
            guard row.layerIndex < oci.layers.count else {
                throw Error.layerMissing(targetRef, row.layerIndex)
            }
            guard row.fsPath != "-", !row.fsPath.isEmpty else {
                throw Error.badFsPath(row.fsPath)
            }
            let fsRoot = "/" + row.fsPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard fsRoot != "/" else { throw Error.badFsPath(row.fsPath) }
            let layer = oci.layers[row.layerIndex]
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
            let report = try writer.apply(
                data: layer.data,
                compression: .auto,
                whiteoutMode: .native
            )
            log("слой \(row.layerIndex) (\(layer.diffID.prefix(19))…): записей \(report.appliedEntries), предупреждений \(report.warnings.count), слой \(fsRoot)")
            applied += 1
        }

        let markerData = marker(reference: targetRef, layers: applied, source: fingerprint)
        try volume.writeFile(readyPath, data: markerData)
        log("образ установлен: \(targetRef), слоёв \(applied)")
        return applied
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
