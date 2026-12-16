import Foundation

/// Образ из файла-архива: либо обычный OCI-расклад (`oci-layout`, `index.json`,
/// `blobs/sha256/*`), либо стандартный docker-архив (`docker save`: `manifest.json`,
/// `<config>.json`, слои `layer.tar` / сжатые блобы). Оба формата приводятся к
/// одному виду: канонический OCI-расклад для containerd и данные слоёв для
/// нативной распаковки iPhone-кодом.
public struct OCIArchive {
    public struct Layer: Sendable {
        public let digest: String
        public let diffID: String
        public let data: Data
    }

    public enum Error: Swift.Error, Equatable, CustomStringConvertible {
        case badArchive(String)
        case blur(String)
        case badDigest(String)
        case digestMismatch(String, expected: String, actual: String)

        public var description: String {
            switch self {
            case .badArchive(let reason): return "OCI-архив: \(reason)"
            case .blur(let reason): return "OCI-образ: \(reason)"
            case .badDigest(let digest): return "OCI-архив: негодный digest \(digest)"
            case .digestMismatch(let label, let expected, let actual):
                return "OCI-архив: \(label) не сходится sha256 (ожидалось \(expected), получилось \(actual))"
            }
        }
    }

    public let reference: String
    public let configDigest: String
    public let manifestDigest: String
    public let layers: [Layer]
    /// Файлы расклада: относительный путь → содержимое.
    public let files: [String: Data]

    public static func load(url: URL) throws -> OCIArchive {
        let archiveData: Data
        do {
            archiveData = try Data(contentsOf: url)
        } catch {
            throw Error.badArchive("не читается \(url.path): \(error.localizedDescription)")
        }
        let bytes = [UInt8](archiveData)
        let entries: [TarEntry]
        do {
            entries = try TarParser.parse(bytes)
        } catch {
            throw Error.badArchive("не разобран tar: \(error)")
        }
        let tree = ArchiveTree(entries: entries, bytes: bytes)
        if tree.hasFile("index.json") {
            return try loadOCI(tree)
        }
        if tree.hasFile("manifest.json") {
            return try loadDocker(tree)
        }
        throw Error.badArchive("нет ни index.json (OCI), ни manifest.json (docker save)")
    }

    /// Слой из OCI-хранилища, который потоковая установка берёт с диска по
    /// кускам и не читает в память целиком.
    public struct LayerBlob: Sendable, Equatable {
        public let digest: String
        public let diffID: String
        public let url: URL
        public let size: Int
        /// Сжатый слой (gzip/zstd): его diff_id = sha256 распакованного, а не
        /// содержимого блоба, поэтому сверяется при распаковке.
        public let compressed: Bool

        public init(digest: String, diffID: String, url: URL, size: Int, compressed: Bool) {
            self.digest = digest
            self.diffID = diffID
            self.url = url
            self.size = size
            self.compressed = compressed
        }
    }

    /// Манифест образа без данных слоёв: по нему потоковая установка
    /// проверяет блобы и diff_id, а содержимое слоёв читает с диска.
    public struct Manifest: Sendable, Equatable {
        public let reference: String
        public let configDigest: String
        public let manifestDigest: String
        public let layers: [LayerBlob]

        public var chainIDs: [String] { OCIArchive.chainIDs(diffIDs: layers.map(\.diffID)) }
    }

    /// sha256 файла, посчитанный потоком (без загрузки в память).
    static func fileDigest(_ url: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw Error.badArchive("не читается файл \(url.lastPathComponent)")
        }
        defer { try? handle.close() }
        var hasher = SHA256.Hasher()
        while true {
            let chunk = (try? handle.read(upToCount: 256 * 1024)) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(chunk)
        }
        return hasher.finalizeHex()
    }

    /// Загрузить один образ напрямую из OCI-хранилища приложения, без
    /// промежуточного tar-архива. Все блобы проверяются по sha256, а diff_id
    /// слоёв — по распакованному содержимому: подмену байта в хранилище
    /// установщик обязан заметить до записи в снапшоты.
    public static func load(layout: ImageLayout, reference: String) throws -> OCIArchive {
        let header = try layoutHeader(layout: layout, reference: reference)
        var layers: [Layer] = []
        var files: [String: Data] = [
            "oci-layout": Data("{\"imageLayoutVersion\":\"1.0.0\"}\n".utf8),
            "index.json": header.indexData,
            "blobs/sha256/\(try hex(of: header.manifestDigest))": header.manifestData,
            "blobs/sha256/\(try hex(of: header.configDigest))": header.configData
        ]
        for (index, digest) in header.layerDigests.enumerated() {
            let url: URL
            do {
                url = try layout.blobURL(for: digest)
            } catch {
                throw Error.badDigest(digest)
            }
            guard let data = try? Data(contentsOf: url) else {
                throw Error.badArchive("нет блоба слоя \(index): \(digest)")
            }
            try verify(data, against: digest, label: "блоб слоя \(index)")
            let unpacked: [UInt8]
            do {
                unpacked = try LayerApplier.decompress([UInt8](data), compression: .auto)
            } catch {
                throw Error.badArchive("слой \(index) не распаковывается: \(error)")
            }
            try verify(unpacked, against: header.diffIDs[index], label: "diff_id слоя \(index)")
            layers.append(Layer(digest: digest, diffID: header.diffIDs[index], data: data))
            files["blobs/sha256/\(try hex(of: digest))"] = data
        }
        return OCIArchive(
            reference: header.referenceName,
            configDigest: header.configDigest,
            manifestDigest: header.manifestDigest,
            layers: layers,
            files: files
        )
    }

    /// Прочитать манифест образа, не загружая слои в память: каждый блоб
    /// сверяется с digest потоковым sha256, а у несжатого tar diff_id обязан
    /// совпадать с digest (иначе конфиг и манифест противоречат друг другу).
    /// diff_id сжатых слоёв проверяет потоковая распаковка при установке.
    public static func loadManifest(layout: ImageLayout, reference: String) throws -> Manifest {
        let header = try layoutHeader(layout: layout, reference: reference)
        var layers: [LayerBlob] = []
        for (index, digest) in header.layerDigests.enumerated() {
            let url: URL
            do {
                url = try layout.blobURL(for: digest)
            } catch {
                throw Error.badDigest(digest)
            }
            guard let size = layout.blobSize(digest),
                  FileManager.default.fileExists(atPath: url.path) else {
                throw Error.badArchive("нет блоба слоя \(index): \(digest)")
            }
            let expected = try hex(of: digest)
            let actual = try fileDigest(url)
            guard actual == expected else {
                throw Error.digestMismatch("блоб слоя \(index)", expected: expected, actual: actual)
            }
            let prefix = (try? LayerFileStream.prefix(of: url)) ?? []
            let isGzip = prefix.count >= 2 && prefix[0] == 0x1F && prefix[1] == 0x8B
            let isZstd = prefix.count >= 4
                && prefix[0] == 0x28 && prefix[1] == 0xB5 && prefix[2] == 0x2F && prefix[3] == 0xFD
            if !isGzip && !isZstd, header.diffIDs[index] != digest {
                throw Error.digestMismatch(
                    "diff_id слоя \(index)",
                    expected: expected,
                    actual: try hex(of: header.diffIDs[index])
                )
            }
            layers.append(LayerBlob(
                digest: digest,
                diffID: header.diffIDs[index],
                url: url,
                size: Int(size),
                compressed: isGzip || isZstd
            ))
        }
        return Manifest(
            reference: header.referenceName,
            configDigest: header.configDigest,
            manifestDigest: header.manifestDigest,
            layers: layers
        )
    }

    private struct LayoutHeader {
        let indexData: Data
        let referenceName: String
        let manifestDigest: String
        let configDigest: String
        let manifestData: Data
        let configData: Data
        let layerDigests: [String]
        let diffIDs: [String]
    }

    private static func layoutHeader(layout: ImageLayout, reference: String) throws -> LayoutHeader {
        let indexData: Data
        do {
            indexData = try Data(contentsOf: layout.indexURL)
        } catch {
            throw Error.badArchive("не читается index.json: \(error.localizedDescription)")
        }
        guard let index = try? JSONSerialization.jsonObject(with: indexData) as? [String: Any],
              let manifests = index["manifests"] as? [[String: Any]] else {
            throw Error.badArchive("index.json не JSON-объект с manifests")
        }
        guard let descriptor = manifests.first(where: { entry in
            guard let annotations = entry["annotations"] as? [String: Any],
                  let name = annotations["org.opencontainers.image.ref.name"] as? String else {
                return false
            }
            return ImageName.same(name, reference)
        }) else {
            throw Error.badArchive("в index.json нет образа \(reference)")
        }
        guard let manifestDigest = descriptor["digest"] as? String,
              let referenceName = (descriptor["annotations"] as? [String: Any])?["org.opencontainers.image.ref.name"] as? String else {
            throw Error.badArchive("у дескриптора образа нет digest или имени")
        }
        func blob(_ digest: String, label: String) throws -> Data {
            let url: URL
            do {
                url = try layout.blobURL(for: digest)
            } catch {
                throw Error.badDigest(digest)
            }
            guard let data = try? Data(contentsOf: url) else {
                throw Error.badArchive("нет блоба \(label): \(digest)")
            }
            try verify(data, against: digest, label: label)
            return data
        }

        let manifestData = try blob(manifestDigest, label: "манифест")
        guard let manifest = try? JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
              let configDescriptor = manifest["config"] as? [String: Any],
              let configDigest = configDescriptor["digest"] as? String,
              let layerDescriptors = manifest["layers"] as? [[String: Any]] else {
            throw Error.badArchive("манифест без config/layers")
        }
        let configData = try blob(configDigest, label: "конфиг")
        guard let config = try? JSONSerialization.jsonObject(with: configData) as? [String: Any],
              let rootfs = config["rootfs"] as? [String: Any],
              let diffIDs = rootfs["diff_ids"] as? [String] else {
            throw Error.badArchive("в конфиге нет rootfs.diff_ids")
        }
        guard diffIDs.count == layerDescriptors.count else {
            throw Error.badArchive("число слоёв (\(layerDescriptors.count)) не равно diff_ids (\(diffIDs.count))")
        }
        var layerDigests: [String] = []
        for (index, layerDescriptor) in layerDescriptors.enumerated() {
            guard let digest = layerDescriptor["digest"] as? String else {
                throw Error.badArchive("у слоя \(index) нет digest")
            }
            layerDigests.append(digest)
        }
        return LayoutHeader(
            indexData: indexData,
            referenceName: referenceName,
            manifestDigest: manifestDigest,
            configDigest: configDigest,
            manifestData: manifestData,
            configData: configData,
            layerDigests: layerDigests,
            diffIDs: diffIDs
        )
    }

    // MARK: - OCI layout

    private static func loadOCI(_ tree: ArchiveTree) throws -> OCIArchive {
        let files = tree.allFiles()
        func json(_ path: String) throws -> [String: Any] {
            guard let data = files[path] else { throw Error.badArchive("нет \(path)") }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Error.badArchive("\(path) не JSON-объект")
            }
            return object
        }

        let index = try json("index.json")
        guard let manifests = index["manifests"] as? [[String: Any]],
              let manifestDescriptor = manifests.first,
              let manifestDigest = manifestDescriptor["digest"] as? String else {
            throw Error.badArchive("в index.json нет манифеста")
        }
        let annotations = manifestDescriptor["annotations"] as? [String: Any]
        guard let reference = annotations?["org.opencontainers.image.ref.name"] as? String,
              !reference.isEmpty else {
            throw Error.badArchive("у манифеста нет имени образа")
        }
        let manifestPath = "blobs/sha256/\(try hex(of: manifestDigest))"
        let manifest = try json(manifestPath)
        try verify(files[manifestPath] ?? Data(), against: manifestDigest, label: "манифест")
        guard let configDescriptor = manifest["config"] as? [String: Any],
              let configDigest = configDescriptor["digest"] as? String,
              let layerDescriptors = manifest["layers"] as? [[String: Any]] else {
            throw Error.badArchive("манифест без config/layers")
        }
        let configPath = "blobs/sha256/\(try hex(of: configDigest))"
        let config = try json(configPath)
        try verify(files[configPath] ?? Data(), against: configDigest, label: "конфиг")
        guard let rootfs = config["rootfs"] as? [String: Any],
              let diffIDs = rootfs["diff_ids"] as? [String] else {
            throw Error.badArchive("в конфиге нет rootfs.diff_ids")
        }
        guard diffIDs.count == layerDescriptors.count else {
            throw Error.badArchive("число слоёв (\(layerDescriptors.count)) не равно diff_ids (\(diffIDs.count))")
        }

        var layers: [Layer] = []
        for (index, descriptor) in layerDescriptors.enumerated() {
            guard let digest = descriptor["digest"] as? String else {
                throw Error.badArchive("у слоя \(index) нет digest")
            }
            let blobPath = "blobs/sha256/\(try hex(of: digest))"
            guard let data = files[blobPath] else {
                throw Error.badArchive("нет блоба слоя \(index): \(blobPath)")
            }
            try verify(data, against: digest, label: "блоб слоя \(index)")
            let unpacked: [UInt8]
            do {
                unpacked = try LayerApplier.decompress([UInt8](data), compression: .auto)
            } catch {
                throw Error.badArchive("слой \(index) не распаковывается: \(error)")
            }
            try verify(unpacked, against: diffIDs[index], label: "diff_id слоя \(index)")
            layers.append(Layer(digest: digest, diffID: diffIDs[index], data: data))
        }

        return OCIArchive(
            reference: reference,
            configDigest: configDigest,
            manifestDigest: manifestDigest,
            layers: layers,
            files: files
        )
    }

    // MARK: - Docker save archive

    /// Разбор обычного `docker save` / `skopeo copy ... docker-archive:`:
    /// `manifest.json` с RepoTags/Config/Layers, конфиг с `rootfs.diff_ids`,
    /// слои — обычные tar или gzip-блобы. На выходе тот же канонический
    /// OCI-расклад, который понимает `ctr images import --no-unpack` в госте.
    private static func loadDocker(_ tree: ArchiveTree) throws -> OCIArchive {
        guard let manifestJSONData = tree.fileData("manifest.json"),
              let rawManifests = try? JSONSerialization.jsonObject(with: manifestJSONData) as? [[String: Any]],
              !rawManifests.isEmpty else {
            throw Error.badArchive("manifest.json не JSON-массив образов")
        }
        guard let entry = rawManifests.first(where: { ($0["RepoTags"] as? [String])?.isEmpty == false })
                ?? rawManifests.first else {
            throw Error.badArchive("в manifest.json нет записей")
        }
        let repoTags = entry["RepoTags"] as? [String] ?? []
        guard let rawReference = repoTags.first(where: { !$0.isEmpty }) else {
            throw Error.badArchive("в manifest.json нет RepoTags")
        }
        let reference = canonicalReference(rawReference)
        guard let configPath = entry["Config"] as? String, !configPath.isEmpty else {
            throw Error.badArchive("в manifest.json нет Config")
        }
        guard let configData = tree.fileData(configPath) else {
            throw Error.badArchive("нет конфига образа: \(configPath)")
        }
        guard let config = try? JSONSerialization.jsonObject(with: configData) as? [String: Any],
              let rootfs = config["rootfs"] as? [String: Any],
              let diffIDs = rootfs["diff_ids"] as? [String] else {
            throw Error.badArchive("в конфиге нет rootfs.diff_ids")
        }
        guard let layerPaths = entry["Layers"] as? [String] else {
            throw Error.badArchive("в manifest.json нет Layers")
        }
        guard layerPaths.count == diffIDs.count else {
            throw Error.badArchive("число слоёв (\(layerPaths.count)) не равно diff_ids (\(diffIDs.count))")
        }

        var layers: [Layer] = []
        var descriptors: [[String: Any]] = []
        for (index, layerPath) in layerPaths.enumerated() {
            guard let data = tree.fileData(layerPath) else {
                throw Error.badArchive("нет файла слоя \(index): \(layerPath)")
            }
            let unpacked: [UInt8]
            let mediaType: String
            let actualDiffID: String
            let blobDigest: String
            if GzipDecoder.looksLikeGzip([UInt8](data.prefix(2))) {
                mediaType = "application/vnd.oci.image.layer.v1.tar+gzip"
                blobDigest = "sha256:\(SHA256.hex(data))"
                do {
                    unpacked = try GzipDecoder.decompress([UInt8](data))
                } catch {
                    throw Error.badArchive("слой \(index) не распаковывается: \(error)")
                }
                actualDiffID = "sha256:\(SHA256.hex(unpacked))"
            } else if GzipDecoder.looksLikeZstd([UInt8](data.prefix(4))) {
                throw Error.badArchive("слой \(index) сжат zstd — это сжатие пока не поддерживается")
            } else {
                // Несжатый docker-слой: digest блоба и diff_id — один и тот же
                // sha256, второй раз 9+ МиБ не хешируем.
                mediaType = "application/vnd.oci.image.layer.v1.tar"
                blobDigest = "sha256:\(SHA256.hex(data))"
                actualDiffID = blobDigest
            }
            guard actualDiffID == diffIDs[index] else {
                throw Error.digestMismatch(
                    "diff_id слоя \(index)",
                    expected: diffIDs[index],
                    actual: actualDiffID
                )
            }
            layers.append(Layer(digest: blobDigest, diffID: actualDiffID, data: data))
            descriptors.append([
                "mediaType": mediaType,
                "digest": blobDigest,
                "size": data.count
            ])
        }

        let configDigest = "sha256:\(SHA256.hex(configData))"
        let manifestObject: [String: Any] = [
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "config": [
                "mediaType": "application/vnd.oci.image.config.v1+json",
                "digest": configDigest,
                "size": configData.count
            ],
            "layers": descriptors
        ]
        let manifestData = try JSONSerialization.data(
            withJSONObject: manifestObject,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        let manifestDigest = "sha256:\(SHA256.hex(manifestData))"
        let indexObject: [String: Any] = [
            "schemaVersion": 2,
            "manifests": [[
                "mediaType": "application/vnd.oci.image.manifest.v1+json",
                "digest": manifestDigest,
                "size": manifestData.count,
                "annotations": ["org.opencontainers.image.ref.name": reference]
            ]]
        ]
        let indexData = try JSONSerialization.data(
            withJSONObject: indexObject,
            options: [.sortedKeys, .withoutEscapingSlashes]
        ) + Data("\n".utf8)

        var files: [String: Data] = [:]
        files["oci-layout"] = Data("{\"imageLayoutVersion\":\"1.0.0\"}\n".utf8)
        files["index.json"] = indexData
        for (path, data) in [
            ("blobs/sha256/\(try hex(of: manifestDigest))", manifestData),
            ("blobs/sha256/\(try hex(of: configDigest))", configData)
        ] {
            files[path] = data
        }
        for layer in layers {
            files["blobs/sha256/\(try hex(of: layer.digest))"] = layer.data
        }

        return OCIArchive(
            reference: reference,
            configDigest: configDigest,
            manifestDigest: manifestDigest,
            layers: layers,
            files: files
        )
    }

    public static func canonicalReference(_ raw: String) -> String {
        let ref = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if ref.contains("@") { return ref }
        if !ref.contains("/") { return "docker.io/library/\(ref)" }
        let first = ref.split(separator: "/", maxSplits: 1)[0].lowercased()
        if first == "localhost" || first.contains(".") || first.contains(":") {
            return ref
        }
        return "docker.io/\(ref)"
    }

    /// Записать расклад в каталог ext4-образа (например `/steady-oci`).
    public func write(to volume: Ext4Volume, root: String = TestImageInstaller.layoutPath) throws {
        try volume.ensureDirectory(root)
        for path in files.keys.sorted() {
            let components = path.split(separator: "/").map(String.init)
            if components.count > 1 {
                let dir = root + "/" + components.dropLast().joined(separator: "/")
                try volume.ensureDirectory(dir)
            }
            try volume.writeFile(root + "/" + path, data: files[path] ?? Data())
        }
    }

    /// chainID слоёв по правилу opencontainers/image-spec: первый слой —
    /// его diffID, дальше sha256(предыдущий chainID + " " + diffID).
    public var chainIDs: [String] {
        Self.chainIDs(diffIDs: layers.map(\.diffID))
    }

    public static func chainIDs(diffIDs: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(diffIDs.count)
        for diffID in diffIDs {
            if let parent = result.last {
                let hash = SHA256.hex(Data("\(parent) \(diffID)".utf8))
                result.append("sha256:\(hash)")
            } else {
                result.append(diffID)
            }
        }
        return result
    }

    private static func verify(_ data: Data, against digest: String, label: String) throws {
        let expected = try hex(of: digest)
        let actual = SHA256.hex(data)
        guard actual == expected else {
            throw Error.digestMismatch(label, expected: expected, actual: actual)
        }
    }

    private static func verify(_ bytes: [UInt8], against digest: String, label: String) throws {
        let expected = try hex(of: digest)
        let actual = SHA256.hex(bytes)
        guard actual == expected else {
            throw Error.digestMismatch(label, expected: expected, actual: actual)
        }
    }

    private static func hex(of digest: String) throws -> String {
        guard digest.hasPrefix("sha256:") else { throw Error.badDigest(digest) }
        let value = String(digest.dropFirst("sha256:".count))
        guard value.count == 64, value.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            throw Error.badDigest(digest)
        }
        return value
    }
}

/// Файлы внешнего tar-архива с разрешением symlink/hardlink-записей
/// (например, в docker-архиве `layer.tar` бывает ссылкой на блоб).
private struct ArchiveTree {
    private var files: [String: Data] = [:]
    private var links: [String: (target: String, hard: Bool)] = [:]

    init(entries: [TarEntry], bytes: [UInt8]) {
        for entry in entries {
            let path = Self.normalize(entry.path, base: [])
            guard !path.isEmpty else { continue }
            let key = path.joined(separator: "/")
            switch entry.kind {
            case .file:
                files[key] = Data(bytes[entry.payload])
            case .symlink:
                links[key] = (entry.linkname, false)
            case .hardlink:
                links[key] = (entry.linkname, true)
            default:
                break
            }
        }
    }

    func hasFile(_ path: String) -> Bool {
        fileData(path) != nil
    }

    func allFiles() -> [String: Data] {
        files
    }

    func fileData(_ path: String) -> Data? {
        let components = Self.normalize(path, base: [])
        guard !components.isEmpty else { return nil }
        return resolve(components: components, depth: 0)
    }

    private func resolve(components: [String], depth: Int) -> Data? {
        guard depth < 40 else { return nil }
        let key = components.joined(separator: "/")
        if let data = files[key] { return data }
        guard let link = links[key] else { return nil }
        let target: [String]
        if link.hard {
            target = Self.normalize(link.target, base: [])
        } else if link.target.hasPrefix("/") {
            target = Self.normalize(link.target, base: [])
        } else {
            target = Self.normalize(link.target, base: Array(components.dropLast()))
        }
        guard !target.isEmpty else { return nil }
        return resolve(components: target, depth: depth + 1)
    }

    /// Нормализует путь архива и раскрывает `.` / `..`; выход выше корня
    /// архива даёт пустой путь.
    private static func normalize(_ raw: String, base: [String]) -> [String] {
        var stack = base
        for part in raw.split(separator: "/", omittingEmptySubsequences: true) {
            let piece = String(part)
            if piece == "." { continue }
            if piece == ".." {
                if stack.isEmpty { return [] }
                stack.removeLast()
                continue
            }
            stack.append(piece)
        }
        return stack
    }
}
