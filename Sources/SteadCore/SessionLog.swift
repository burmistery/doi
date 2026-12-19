import Foundation

/// Последние строки текстового файла — для показа хвоста `qemu.log` от
/// прошлого запуска после аварийного завершения приложения.
public enum LogTail {
    public static func lastLines(
        at url: URL,
        maxLines: Int = 10,
        maxBytes: Int = 8192
    ) -> [String] {
        guard maxLines > 0, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard size > 0 else { return [] }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.readToEnd(), !data.isEmpty else { return [] }
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return Array(lines.suffix(maxLines))
    }
}

public enum LogLevel: String, Sendable {
    case debug = "D"
    case info = "I"
    case warn = "W"
    case error = "E"
}

/// Одна сессия логов — один запуск приложения.
///
/// Формат строки: `16:31:02.123 +012.345 I engine  текст`, где `+…` — время с
/// начала запуска приложения (по нему видно, на каком этапе ушло время).
/// Файл пишется сразу, без буфера: если приложение упадёт, строки останутся.
public final class SessionLog: @unchecked Sendable {
    public static let filePrefix = "session-"
    public static let fileExtension = "log"
    public static let keepSessions = 12

    public let directory: URL
    public let fileURL: URL
    public let startedAt: Date

    private let lock = NSLock()
    private let handle: FileHandle
    private let timeFormatter: DateFormatter

    public init(directory: URL, startedAt: Date = Date()) throws {
        self.directory = directory
        self.startedAt = startedAt
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)

        let nameFormatter = DateFormatter()
        nameFormatter.locale = Locale(identifier: "en_US_POSIX")
        nameFormatter.dateFormat = "yyyyMMdd-HHmmss"

        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = "HH:mm:ss.SSS"
        self.timeFormatter = timeFormatter

        let baseName = SessionLog.filePrefix + nameFormatter.string(from: startedAt)
        var url = directory.appendingPathComponent(baseName + "." + SessionLog.fileExtension)
        var attempt = 2
        while manager.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(baseName)-\(attempt).\(SessionLog.fileExtension)")
            attempt += 1
        }
        self.fileURL = url
        _ = manager.createFile(atPath: url.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: url) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        self.handle = handle
        SessionLog.prune(in: directory)
    }

    deinit {
        try? handle.close()
    }

    public func log(_ level: LogLevel, _ category: String, _ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let date = Date()
        let stamp = timeFormatter.string(from: date)
        let elapsed = String(format: "%06.3f", max(0, date.timeIntervalSince(startedAt)))
        let parts = message.split(separator: "\n", omittingEmptySubsequences: false)
        var text = ""
        for (index, part) in parts.enumerated() {
            if index == 0 {
                text += "\(stamp) +\(elapsed) \(level.rawValue) \(category)  \(part)\n"
            } else {
                text += "\(stamp) +\(elapsed) \(level.rawValue) \(category)    \(part)\n"
            }
        }
        guard let data = text.data(using: .utf8) else { return }
        try? handle.write(contentsOf: data)
    }

    public func debug(_ category: String, _ message: String) { log(.debug, category, message) }
    public func info(_ category: String, _ message: String) { log(.info, category, message) }
    public func warn(_ category: String, _ message: String) { log(.warn, category, message) }
    public func error(_ category: String, _ message: String) { log(.error, category, message) }

    public func flush() {
        lock.lock()
        defer { lock.unlock() }
        try? handle.synchronize()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        try? handle.synchronize()
        try? handle.close()
    }

    /// Текст текущей сессии (то, что копирует кнопка «Скопировать логи»).
    /// Чтение под тем же замком, что и запись: иначе копирование во время
    /// записи длинной строки может застать файл недописанным по середине.
    public func text() -> String {
        lock.lock()
        defer { lock.unlock() }
        return SessionLog.readText(at: fileURL)
    }

    public static func readText(at url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Сессии в каталоге, новые первыми.
    public static func sessions(in directory: URL) -> [SessionSummary] {
        let manager = FileManager.default
        let items = (try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        var result: [SessionSummary] = []
        for url in items {
            let name = url.lastPathComponent
            guard name.hasPrefix(filePrefix), name.hasSuffix("." + fileExtension) else { continue }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? Date.distantPast
            result.append(SessionSummary(url: url, startedAt: modified))
        }
        return result.sorted { $0.url.lastPathComponent > $1.url.lastPathComponent }
    }

    /// Оставляет последние `keepSessions` сессий.
    public static func prune(in directory: URL) {
        let all = sessions(in: directory)
        guard all.count > keepSessions else { return }
        for summary in all.dropFirst(keepSessions) {
            try? FileManager.default.removeItem(at: summary.url)
        }
    }
}

public struct SessionSummary: Equatable, Sendable, Identifiable {
    public let url: URL
    public let startedAt: Date

    public init(url: URL, startedAt: Date) {
        self.url = url
        self.startedAt = startedAt
    }

    public var id: String { url.lastPathComponent }
    public var fileName: String { url.lastPathComponent }
}
