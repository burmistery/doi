import Foundation
import SteadCore

public struct ResolvedOCILayer: Equatable, Sendable {
    public let blobDigest: String
    public let diffID: String

    public init(blobDigest: String, diffID: String) {
        self.blobDigest = blobDigest
        self.diffID = diffID
    }
}

public enum OCILayerResolveError: Error, Equatable, CustomStringConvertible {
    case layoutUnreadable(String)
    case imageNotFound(reference: String)
    case blobMissing(String)
    case badManifest(String)
    case badConfig(String)
    case countMismatch(layers: Int, diffIDs: Int)

    public var description: String {
        switch self {
        case .layoutUnreadable(let detail):
            return "не удалось прочитать OCI-расклад: \(detail)"
        case .imageNotFound(let reference):
            return "образ \(reference) не найден в OCI-раскладе (index.json)"
        case .blobMissing(let digest):
            return "в OCI-раскладе нет блоба \(digest)"
        case .badManifest(let detail):
            return "манифест образа не разбирается: \(detail)"
        case .badConfig(let detail):
            return "конфиг образа не разбирается: \(detail)"
        case .countMismatch(let layers, let diffIDs):
            return "в манифесте \(layers) слоёв, а в rootfs.diff_ids \(diffIDs)"
        }
    }
}

/// Достаёт из OCI-расклада список слоёв образа: digest блоба (сжатый слой) и diff_id.
public enum OCILayerResolver {
    public static func resolve(layoutRoot: String, reference: String) throws -> [ResolvedOCILayer] {
        let layout = ImageLayout(root: URL(fileURLWithPath: layoutRoot))

        let descriptor: OCIDescriptor
        do {
            guard let found = try layout.image(reference: reference) else {
                throw OCILayerResolveError.imageNotFound(reference: reference)
            }
            descriptor = found
        } catch let error as OCILayerResolveError {
            throw error
        } catch {
            throw OCILayerResolveError.layoutUnreadable("\(error)")
        }

        var manifestDigest = descriptor.digest
        var manifestObject = try jsonObject(try blob(layout, manifestDigest), manifest: true)

        // Манифест-лист: выбираем linux/arm64 (иначе первый дочерний манифест).
        if let children = manifestObject["manifests"] as? [[String: Any]], !children.isEmpty {
            let chosen = children.first(where: { child in
                guard let platform = child["platform"] as? [String: Any] else { return false }
                return (platform["os"] as? String) == "linux"
                    && (platform["architecture"] as? String) == "arm64"
            }) ?? children[0]
            guard let digest = chosen["digest"] as? String, !digest.isEmpty else {
                throw OCILayerResolveError.badManifest("у дочернего манифеста нет digest")
            }
            manifestDigest = digest
            manifestObject = try jsonObject(try blob(layout, manifestDigest), manifest: true)
        }

        guard let config = manifestObject["config"] as? [String: Any],
              let configDigest = config["digest"] as? String,
              !configDigest.isEmpty else {
            throw OCILayerResolveError.badManifest("нет config.digest")
        }
        guard let layerObjects = manifestObject["layers"] as? [[String: Any]] else {
            throw OCILayerResolveError.badManifest("нет массива layers")
        }

        let configObject = try jsonObject(try blob(layout, configDigest), manifest: false)
        guard let rootfs = configObject["rootfs"] as? [String: Any],
              let diffIDs = rootfs["diff_ids"] as? [String] else {
            throw OCILayerResolveError.badConfig("нет rootfs.diff_ids")
        }
        guard diffIDs.count == layerObjects.count else {
            throw OCILayerResolveError.countMismatch(layers: layerObjects.count, diffIDs: diffIDs.count)
        }

        var result: [ResolvedOCILayer] = []
        result.reserveCapacity(layerObjects.count)
        for (index, layer) in layerObjects.enumerated() {
            guard let digest = layer["digest"] as? String, !digest.isEmpty else {
                throw OCILayerResolveError.badManifest("у слоя \(index) нет digest")
            }
            guard layout.hasBlob(digest) else {
                throw OCILayerResolveError.blobMissing(digest)
            }
            result.append(ResolvedOCILayer(blobDigest: digest, diffID: diffIDs[index]))
        }
        return result
    }

    public static func blobURL(layoutRoot: String, digest: String) throws -> URL {
        let layout = ImageLayout(root: URL(fileURLWithPath: layoutRoot))
        do {
            let url = try layout.blobURL(for: digest)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw OCILayerResolveError.blobMissing(digest)
            }
            return url
        } catch let error as OCILayerResolveError {
            throw error
        } catch {
            throw OCILayerResolveError.layoutUnreadable("\(error)")
        }
    }

    private static func blob(_ layout: ImageLayout, _ digest: String) throws -> Data {
        do {
            return try layout.blob(digest)
        } catch {
            throw OCILayerResolveError.blobMissing(digest)
        }
    }

    private static func jsonObject(_ data: Data, manifest: Bool) throws -> [String: Any] {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            if manifest {
                throw OCILayerResolveError.badManifest("не JSON: \(error.localizedDescription)")
            }
            throw OCILayerResolveError.badConfig("не JSON: \(error.localizedDescription)")
        }
        guard let dictionary = object as? [String: Any] else {
            if manifest {
                throw OCILayerResolveError.badManifest("ожидался JSON-объект")
            }
            throw OCILayerResolveError.badConfig("ожидался JSON-объект")
        }
        return dictionary
    }
}

/// Проверка ext4-образа до монтирования: lwext4 пишет только ext4 без metadata_csum.
public enum Ext4ImageCheckError: Error, Equatable, CustomStringConvertible {
    case unreadable(String)
    case notExt4(String)
    case metadataChecksum(String)

    public var description: String {
        switch self {
        case .unreadable(let detail):
            return "не удалось прочитать образ: \(detail)"
        case .notExt4(let detail):
            return "образ не является ext4: \(detail)"
        case .metadataChecksum(let path):
            return "образ \(path) создан с metadata_csum: lwext4 умеет писать только ext4 без него (mkfs.ext4 -O ^metadata_csum)"
        }
    }
}

public enum Ext4ImageCheck {
    static let ext4Magic: UInt16 = 0xEF53
    static let metadataChecksumFlag: UInt32 = 0x0400

    public static func validate(path: String) throws {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            throw Ext4ImageCheckError.unreadable(path)
        }
        defer { try? handle.close() }

        let header: Data
        do {
            header = try handle.read(upToCount: 2048) ?? Data()
        } catch {
            throw Ext4ImageCheckError.unreadable("\(path): \(error.localizedDescription)")
        }
        guard header.count >= 1082 else {
            throw Ext4ImageCheckError.notExt4("файл короче суперблока")
        }

        let bytes = [UInt8](header)
        let magic = UInt16(bytes[1080]) | (UInt16(bytes[1081]) << 8)
        guard magic == ext4Magic else {
            throw Ext4ImageCheckError.notExt4("сигнатура суперблока \(String(format: "0x%04X", magic)) != 0xEF53")
        }
        guard bytes.count >= 1128 else { return }
        let roCompat = UInt32(bytes[1124])
            | (UInt32(bytes[1125]) << 8)
            | (UInt32(bytes[1126]) << 16)
            | (UInt32(bytes[1127]) << 24)
        if roCompat & metadataChecksumFlag != 0 {
            throw Ext4ImageCheckError.metadataChecksum(path)
        }
    }
}
