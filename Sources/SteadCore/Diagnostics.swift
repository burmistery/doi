// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Сведения об устройстве для диагностики (без идентификаторов пользователя).
public enum DiagnosticsInfo {
    public static func deviceModel() -> String {
        var systemInfo = utsname()
        guard uname(&systemInfo) == 0 else { return "unknown" }
        let mirror = Mirror(reflecting: systemInfo.machine)
        var model = ""
        for child in mirror.children {
            guard let value = child.value as? Int8, value != 0 else { break }
            model.append(Character(UnicodeScalar(UInt8(bitPattern: value))))
        }
        return model.isEmpty ? "unknown" : model
    }

    public static func osVersion() -> String {
        #if canImport(Darwin)
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        #else
        return ProcessInfo.processInfo.operatingSystemVersionString
        #endif
    }
}

public enum DiagnosticsError: Error, Equatable, CustomStringConvertible, Sendable {
    case tooLarge(String)
    case write(String)

    public var description: String {
        switch self {
        case .tooLarge(let name): return "файл диагностики \(name) слишком большой"
        case .write(let message): return "не удалось сохранить диагностику: \(message)"
        }
    }
}

public struct DiagnosticsFile: Equatable, Sendable {
    public var path: String
    public var data: Data
    public var modifiedAt: Date

    public init(path: String, data: Data, modifiedAt: Date = Date()) {
        self.path = path
        self.data = data
        self.modifiedAt = modifiedAt
    }
}

/// Набор файлов диагностики и ZIP-писатель без внешних зависимостей
/// (метод Store, CRC32, центральный каталог — читается `unzip`/Finder).
public struct DiagnosticsBundle: Equatable, Sendable {
    public private(set) var files: [DiagnosticsFile] = []

    public init() {}

    public var totalBytes: Int { files.reduce(0) { $0 + $1.data.count } }

    public static func sanitizePath(_ raw: String) -> String? {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.hasPrefix("/") { path.removeFirst() }
        while path.hasPrefix("./") { path.removeFirst(2) }
        guard !path.isEmpty else { return nil }
        let components = path.split(separator: "/")
        guard !components.contains(".."), !components.isEmpty else { return nil }
        return components.joined(separator: "/")
    }

    public mutating func add(path: String, data: Data, modifiedAt: Date = Date()) {
        guard let clean = Self.sanitizePath(path) else { return }
        if let index = files.firstIndex(where: { $0.path == clean }) {
            files[index] = DiagnosticsFile(path: clean, data: data, modifiedAt: modifiedAt)
        } else {
            files.append(DiagnosticsFile(path: clean, data: data, modifiedAt: modifiedAt))
        }
    }

    public mutating func add(text: String, path: String, modifiedAt: Date = Date()) {
        add(path: path, data: Data(text.utf8), modifiedAt: modifiedAt)
    }

    /// Добавить файл с диска; отсутствующий или слишком большой файл
    /// пропускается (диагностика должна собираться даже при обрезанном логе).
    public mutating func addFile(_ url: URL, as path: String, maxBytes: Int = 16 << 20) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber,
              size.intValue <= maxBytes else { return }
        guard let data = try? Data(contentsOf: url) else { return }
        let modified = (attributes[.modificationDate] as? Date) ?? Date()
        add(path: path, data: data, modifiedAt: modified)
    }

    /// Собрать стандартный набор диагностики приложения.
    public static func collect(
        engineLog: String,
        qemuLog: URL?,
        consoleLog: URL?,
        sessionsDirectory: URL?,
        statusText: String,
        info: [String: String],
        registryAccounts: [RegistryAccount] = [],
        sessionLimit: Int = 8
    ) -> DiagnosticsBundle {
        var bundle = DiagnosticsBundle()
        bundle.add(text: engineLog, path: "engine.log")
        bundle.add(text: statusText, path: "status.txt")
        let infoData = (try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        bundle.add(path: "info.json", data: infoData)
        if let qemuLog {
            bundle.addFile(qemuLog, as: "qemu.log")
        }
        if let consoleLog {
            bundle.addFile(consoleLog, as: "console.log")
        }
        if let sessionsDirectory,
           let entries = try? FileManager.default.contentsOfDirectory(
               at: sessionsDirectory,
               includingPropertiesForKeys: [.contentModificationDateKey],
               options: [.skipsHiddenFiles]
           ) {
            let sorted = entries
                .filter { $0.lastPathComponent.hasPrefix(SessionLog.filePrefix) }
                .sorted { left, right in
                    let leftDate = (try? left.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let rightDate = (try? right.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return leftDate > rightDate
                }
                .prefix(max(0, sessionLimit))
            for url in sorted {
                bundle.addFile(url, as: "sessions/\(url.lastPathComponent)", maxBytes: 8 << 20)
            }
        }
        // Только безопасные поля входов: логин, хост и маска; токенов здесь нет.
        let accounts: [[String: Any]] = registryAccounts.map { account in
            [
                "host": account.host,
                "login": account.login,
                "maskedToken": account.maskedToken,
                "isDockerHub": account.isDockerHub,
                "allowInsecure": account.allowInsecure,
            ]
        }
        if let data = try? JSONSerialization.data(withJSONObject: accounts, options: [.prettyPrinted, .sortedKeys]) {
            bundle.add(path: "registries.json", data: data)
        }
        return bundle
    }

    // MARK: ZIP (Store, CRC32)

    public func zipData() throws -> Data {
        var output = Data()
        var central = Data()
        let flags: UInt16 = 0x0800 // UTF-8 имена
        for file in files {
            guard file.data.count <= Int(UInt32.max) else {
                throw DiagnosticsError.tooLarge(file.path)
            }
            let nameData = Data(file.path.utf8)
            guard nameData.count <= Int(UInt16.max) else {
                throw DiagnosticsError.tooLarge(file.path)
            }
            let crc = ZIPTools.crc32(file.data)
            let size = UInt32(file.data.count)
            let (dosTime, dosDate) = ZIPTools.dosDateTime(file.modifiedAt)
            let localOffset = UInt32(output.count)
            // Local file header (30 байт + имя + данные).
            output.append(ZIPTools.le32(0x04034b50))
            output.append(ZIPTools.le16(20)) // version needed
            output.append(ZIPTools.le16(flags))
            output.append(ZIPTools.le16(0)) // method: store
            output.append(ZIPTools.le16(dosTime))
            output.append(ZIPTools.le16(dosDate))
            output.append(ZIPTools.le32(crc))
            output.append(ZIPTools.le32(size)) // compressed
            output.append(ZIPTools.le32(size)) // uncompressed
            output.append(ZIPTools.le16(UInt16(nameData.count)))
            output.append(ZIPTools.le16(0)) // extra length
            output.append(nameData)
            output.append(file.data)
            // Central directory entry (46 байт + имя).
            central.append(ZIPTools.le32(0x02014b50))
            central.append(ZIPTools.le16(0x031e)) // made by: Unix, version 3.0
            central.append(ZIPTools.le16(20))
            central.append(ZIPTools.le16(flags))
            central.append(ZIPTools.le16(0))
            central.append(ZIPTools.le16(dosTime))
            central.append(ZIPTools.le16(dosDate))
            central.append(ZIPTools.le32(crc))
            central.append(ZIPTools.le32(size))
            central.append(ZIPTools.le32(size))
            central.append(ZIPTools.le16(UInt16(nameData.count)))
            central.append(ZIPTools.le16(0)) // extra
            central.append(ZIPTools.le16(0)) // comment
            central.append(ZIPTools.le16(0)) // disk start
            central.append(ZIPTools.le16(0)) // internal attrs
            central.append(ZIPTools.le32(0o100644 << 16)) // external attrs
            central.append(ZIPTools.le32(localOffset))
            central.append(nameData)
        }
        let centralOffset = UInt32(output.count)
        output.append(central)
        guard output.count <= Int(UInt32.max), files.count <= Int(UInt16.max) else {
            throw DiagnosticsError.tooLarge("archive")
        }
        // End of central directory.
        output.append(ZIPTools.le32(0x06054b50))
        output.append(ZIPTools.le16(0))
        output.append(ZIPTools.le16(0))
        output.append(ZIPTools.le16(UInt16(files.count)))
        output.append(ZIPTools.le16(UInt16(files.count)))
        output.append(ZIPTools.le32(UInt32(central.count)))
        output.append(ZIPTools.le32(centralOffset))
        output.append(ZIPTools.le16(0))
        return output
    }

    public func writeZip(to url: URL) throws {
        let data = try zipData()
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            throw DiagnosticsError.write(error.localizedDescription)
        }
    }
}

enum ZIPTools {
    private static let table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            table[i] = c
        }
        return table
    }()

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            let index = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = table[index] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    static func le16(_ value: UInt16) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)])
    }

    static func le32(_ value: UInt32) -> Data {
        Data([
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF),
        ])
    }

    static func dosDateTime(_ date: Date) -> (time: UInt16, date: UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        var year = max(1980, min(2107, components.year ?? 1980))
        let month = max(1, min(12, components.month ?? 1))
        let day = max(1, min(31, components.day ?? 1))
        let hour = max(0, min(23, components.hour ?? 0))
        let minute = max(0, min(59, components.minute ?? 0))
        let second = max(0, min(59, components.second ?? 0))
        year -= 1980
        let dosTime = UInt16((hour << 11) | (minute << 5) | (second / 2))
        let dosDate = UInt16((year << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }
}
