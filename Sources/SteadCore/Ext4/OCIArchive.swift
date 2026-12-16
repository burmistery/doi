import Foundation

/// OCI-расклад (`oci-layout`, `index.json`, `blobs/sha256/*`), упакованный
/// одним tar-архивом в бандл приложения. Временный тестовый образ.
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

        var files: [String: Data] = [:]
        for entry in entries {
            guard entry.kind == .file else { continue }
            var path = entry.path
            while path.hasPrefix("./") { path.removeFirst(2) }
            while path.hasPrefix("/") { path.removeFirst() }
            guard !path.isEmpty else { continue }
            files[path] = Data(bytes[entry.payload])
        }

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
