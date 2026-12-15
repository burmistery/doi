import Foundation

/// Читает последовательную консоль Linux-гостя, которую QEMU пишет в файл,
/// и отдаёт приложению только новые готовые строки.
public final class ConsoleTailer: @unchecked Sendable {
    public typealias LineHandler = @Sendable (String) -> Void

    private let url: URL
    private let pollInterval: TimeInterval
    private let maxLineLength: Int
    private let onLine: LineHandler
    private let onError: LineHandler

    private let stateLock = NSLock()
    private let pollLock = NSLock()
    private var offset: UInt64 = 0
    private var pending = Data()
    private var errorReported = false

    private let timerLock = NSLock()
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "stead.console-tailer", qos: .utility)

    public init(
        url: URL,
        pollInterval: TimeInterval = 0.5,
        maxLineLength: Int = 1000,
        onLine: @escaping LineHandler,
        onError: @escaping LineHandler
    ) {
        self.url = url
        self.pollInterval = pollInterval
        self.maxLineLength = maxLineLength
        self.onLine = onLine
        self.onError = onError
    }

    deinit {
        stop()
    }

    public func start() {
        timerLock.lock()
        if timer != nil {
            timerLock.unlock()
            return
        }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
        source.setEventHandler { [weak self] in
            self?.poll()
        }
        timer = source
        timerLock.unlock()
        source.resume()
    }

    public func stop() {
        timerLock.lock()
        let source = timer
        timer = nil
        timerLock.unlock()
        source?.cancel()
    }

    /// Прочитать новые байты файла консоли и вернуть готовые строки в обработчик.
    public func poll() {
        pollLock.lock()
        defer { pollLock.unlock() }

        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        let exists = manager.fileExists(atPath: url.path, isDirectory: &isDirectory)
        guard exists, !isDirectory.boolValue else {
            // Пока файла консоли нет, ждём его появления без ошибок.
            stateLock.lock()
            offset = 0
            pending.removeAll(keepingCapacity: true)
            stateLock.unlock()
            if exists && isDirectory.boolValue {
                reportError("это каталог, а не файл")
            }
            return
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            reportError("\(error.localizedDescription)")
            return
        }
        defer { try? handle.close() }

        var lines: [String] = []
        stateLock.lock()
        do {
            let size = try handle.seekToEnd()
            if size < offset {
                // Файл переоткрыт с усечением — читаем заново с начала.
                offset = 0
                pending.removeAll(keepingCapacity: true)
            }
            if size > offset {
                try handle.seek(toOffset: offset)
                guard let data = try handle.readToEnd(), !data.isEmpty else {
                    stateLock.unlock()
                    return
                }
                offset += UInt64(data.count)
                append(data, lines: &lines)
            }
        } catch {
            stateLock.unlock()
            reportError("\(error.localizedDescription)")
            return
        }
        stateLock.unlock()

        for line in lines {
            onLine(line)
        }
    }

    private func append(_ data: Data, lines: inout [String]) {
        var line = pending
        for byte in data {
            if byte == 0x0A || byte == 0x0D {
                if !line.isEmpty, let text = clean(line) {
                    lines.append(text)
                }
                line.removeAll(keepingCapacity: true)
            } else {
                line.append(byte)
            }
        }
        // Неполная строка ждёт следующей порции; защищаем буфер от роста,
        // если строка не заканчивается слишком долго.
        if line.count > 65536 {
            line = line.suffix(65536)
        }
        pending = line
    }

    private func clean(_ data: Data) -> String? {
        var text = String(decoding: data, as: UTF8.self)
        text = ConsoleTailer.stripANSI(text)
        let scalars = text.unicodeScalars.filter { scalar in
            scalar == "\t" || (scalar.value >= 0x20 && scalar.value != 0x7F)
        }
        text = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.count > maxLineLength {
            text = String(text.prefix(maxLineLength))
        }
        return text
    }

    private func reportError(_ reason: String) {
        stateLock.lock()
        let first = !errorReported
        if first { errorReported = true }
        stateLock.unlock()
        guard first else { return }
        onError("ошибка чтения консоли: \(reason)")
    }

    private static func stripANSI(_ text: String) -> String {
        guard text.contains("\u{1B}") else { return text }
        guard let regex = ansiRegex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
    }

    private static let ansiRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "\\x1B(?:\\[[0-9;?]*[ -/]*[@-~]|\\][^\\x07]*(?:\\x07|\\x1B\\\\)|[@-Z\\\\-_])"
    )
}
