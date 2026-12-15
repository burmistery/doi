import Foundation
import SteadCore

/// Строка карты снапшотов v1 (`/var/lib/docker/stead-snapshots.map`).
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
    case unreadable(String)
    case unsupportedVersion(String)
    case badRow(line: Int, reason: String)
    case duplicateLayer(imageRef: String, layerIndex: Int)

    public var description: String {
        switch self {
        case .unreadable(let detail):
            return "не удалось прочитать карту: \(detail)"
        case .unsupportedVersion(let detail):
            return "карта не формата v1: \(detail)"
        case .badRow(let line, let reason):
            return "строка \(line) карты некорректна: \(reason)"
        case .duplicateLayer(let imageRef, let layerIndex):
            return "в карте дважды указан слой \(layerIndex) образа \(imageRef)"
        }
    }
}

/// Разобранная карта снапшотов v1. Формат — TSV, строки-заголовки начинаются с `#`.
public struct SnapshotMap: Equatable, Sendable {
    public static let formatVersion = "stead-snapshots map v1"

    public let rows: [SnapshotMapRow]

    public init(rows: [SnapshotMapRow]) {
        self.rows = rows
    }

    public static func load(path: String) throws -> SnapshotMap {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw SnapshotMapError.unreadable("\(path): \(error.localizedDescription)")
        }
        let text = String(decoding: data, as: UTF8.self)
        return try parse(text)
    }

    public static func parse(_ text: String) throws -> SnapshotMap {
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }

        var sawVersion = false
        var rows: [SnapshotMapRow] = []
        var seenLayers: [String: Set<Int>] = [:]

        for (offset, rawLine) in lines.enumerated() {
            let lineNumber = offset + 1
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            if line.isEmpty { continue }

            if line.hasPrefix("#") {
                let header = line.trimmingCharacters(in: .whitespaces)
                if header == "# " + formatVersion {
                    sawVersion = true
                } else if header.hasPrefix("# stead-snapshots map") && !sawVersion {
                    throw SnapshotMapError.unsupportedVersion("ожидалась строка «# \(formatVersion)», встретилась «\(header)»")
                }
                continue
            }

            guard sawVersion else {
                throw SnapshotMapError.unsupportedVersion("нет заголовка «# \(formatVersion)»")
            }

            let columns = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard columns.count == 7 else {
                throw SnapshotMapError.badRow(
                    line: lineNumber,
                    reason: "ожидалось 7 колонок через табуляцию, найдено \(columns.count)"
                )
            }

            let chainID = columns[0]
            let snapshotID = columns[1]
            let fsPath = columns[2]
            let diffID = columns[3]
            let layerIndexText = columns[4]
            let parentChainID = columns[5] == "-" ? nil : columns[5]
            let imageRef = columns[6]

            guard !chainID.isEmpty, !snapshotID.isEmpty, !fsPath.isEmpty,
                  !diffID.isEmpty, !imageRef.isEmpty else {
                throw SnapshotMapError.badRow(line: lineNumber, reason: "пустое обязательное поле")
            }
            guard let layerIndex = Int(layerIndexText), layerIndex >= 0 else {
                throw SnapshotMapError.badRow(
                    line: lineNumber,
                    reason: "layer_index «\(layerIndexText)» не неотрицательное число"
                )
            }

            let canonicalRef = ImageName.parse(imageRef)?.canonical ?? imageRef
            if seenLayers[canonicalRef, default: []].contains(layerIndex) {
                throw SnapshotMapError.duplicateLayer(imageRef: canonicalRef, layerIndex: layerIndex)
            }
            seenLayers[canonicalRef, default: []].insert(layerIndex)

            rows.append(SnapshotMapRow(
                chainID: chainID,
                snapshotID: snapshotID,
                fsPath: fsPath,
                diffID: diffID,
                layerIndex: layerIndex,
                parentChainID: parentChainID,
                imageRef: imageRef
            ))
        }

        return SnapshotMap(rows: rows)
    }

    /// Строки образа по ссылке; порядок — по `layer_index`, ссылка сравнивается
    /// в канонической форме (`it-tools:latest` == `docker.io/library/it-tools:latest`).
    public func rows(forReference raw: String) -> [SnapshotMapRow] {
        let target = ImageName.parse(raw)?.canonical
            ?? raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows
            .filter { row in
                let rowRef = ImageName.parse(row.imageRef)?.canonical ?? row.imageRef
                return rowRef == target
            }
            .sorted { $0.layerIndex < $1.layerIndex }
    }
}
