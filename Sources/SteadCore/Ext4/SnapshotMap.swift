import Foundation

/// Строка карты `stead-snapshots.map` (TSV, пишет гость, читает iPhone).
///
/// `fsPath` — путь от корня диска образов (`images.img`) до каталога `fs`
/// снапшота containerd.
public struct SnapshotMapRow: Equatable, Sendable {
    public let chainID: String
    public let snapshotID: String
    public let fsPath: String
    public let diffID: String
    public let layerIndex: Int
    public let parentChainID: String?
    public let imageRef: String

    public init(
        chainID: String,
        snapshotID: String,
        fsPath: String,
        diffID: String,
        layerIndex: Int,
        parentChainID: String?,
        imageRef: String
    ) {
        self.chainID = chainID
        self.snapshotID = snapshotID
        self.fsPath = fsPath
        self.diffID = diffID
        self.layerIndex = layerIndex
        self.parentChainID = parentChainID
        self.imageRef = imageRef
    }
}

public enum SnapshotMapError: Error, Equatable, CustomStringConvertible {
    case missing
    case badRow(line: Int, reason: String)

    public var description: String {
        switch self {
        case .missing: return "карта снапшотов не найдена"
        case .badRow(let line, let reason): return "карта снапшотов, строка \(line): \(reason)"
        }
    }
}

public enum SnapshotMap {
    public static let headerPrefix = "#"

    public static func parse(_ data: Data) throws -> [SnapshotMapRow] {
        guard let text = String(data: data, encoding: .utf8) else {
            throw SnapshotMapError.badRow(line: 0, reason: "не UTF-8")
        }
        var rows: [SnapshotMapRow] = []
        var lineNumber = 0
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            lineNumber += 1
            let line = String(raw)
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            if line.hasPrefix(headerPrefix) { continue }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 7 else {
                throw SnapshotMapError.badRow(line: lineNumber, reason: "ожидалось 7 полей, получено \(fields.count)")
            }
            guard let layerIndex = Int(fields[4]) else {
                throw SnapshotMapError.badRow(line: lineNumber, reason: "layer_index не число: \(fields[4])")
            }
            let parent = fields[5] == "-" ? nil : fields[5]
            rows.append(SnapshotMapRow(
                chainID: fields[0],
                snapshotID: fields[1],
                fsPath: fields[2],
                diffID: fields[3],
                layerIndex: layerIndex,
                parentChainID: parent,
                imageRef: fields[6]
            ))
        }
        return rows
    }

    public static func rows(forImage ref: String, in rows: [SnapshotMapRow]) -> [SnapshotMapRow] {
        rows.filter { ImageName.same($0.imageRef, ref) }
            .sorted { $0.layerIndex < $1.layerIndex }
    }
}
