// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Пределы хранения журналов движка.
///
/// Числа выбраны по цене ошибки, а не «на глаз»: один запуск среды даёт
/// 200–400 строк (шаги запуска, хвост `qemu.log`, последние строки консоли
/// гостя) — это десятки килобайт. Десяти запусков хватает, чтобы сравнить
/// «прошлый раз поднималось, сейчас нет» и увидеть, после какого обновления
/// всё поехало; двадцать мегабайт — предел, который телефон не замечает, но
/// который останавливает бесконечный рост, если в журнал польётся консоль
/// гостя (она пишет `dockerd`, а тот болтлив).
///
/// Обрезки «в середине» нет: файл запуска не подрезается, пока он
/// открыт (владелец: «полный лог запуска»), а предел `maxBytes` вытесняет
/// только закрытые запуски, от старых к новым.
public struct RunLogLimits: Sendable, Equatable {
    /// Сколько запусков хранить. 20 — чтобы сравнить «прошлый раз поднималось,
    /// сейчас нет» через несколько обновлений, и список на экране остаётся
    /// читаемым.
    public var maxRuns: Int
    /// Суммарный объём журналов всех запусков в байтах.
    public var maxBytes: Int

    public init(maxRuns: Int = 20, maxBytes: Int = 20_000_000) {
        self.maxRuns = max(1, maxRuns)
        self.maxBytes = max(1024, maxBytes)
    }

    public static let `default` = RunLogLimits()
}

/// Почему запуск движка закончился: по этой строке человек решает, читать
/// журнал или нет.
public enum RunEndReason: String, Sendable, Codable, Equatable, CaseIterable {
    /// Остановлен вручную — «Остановить среду», «Перезапустить движок».
    case manual
    /// Процесс движка действительно завершился: `exit()` внутри QEMU, падение,
    /// сигнал. Только этот случай — «Docker упал».
    case crashed
    /// Запуск закончился, но движок не упал: сторож сдался, гость не смонтировал
    /// образ, `dockerd` не ответил. Раньше это писалось как «Docker упал», и
    /// человек искал причину падения там, где загрузка просто не доехала
    /// (загрузка #118, 14.12: «Docker упал» через 4 минуты после `containerd [ok]`,
    /// при живом движке). Слова — «Docker не поднялся».
    case notReady
    /// Заменён новым запуском: предыдущий ещё жил, когда начали новый.
    case replaced
    /// Приложение закрыли, не остановив среду. Журнал оборван, не закрыт.
    case abandoned
    /// Подъём прерван системой (jetsam): процесс убит без ошибки, журнал
    /// остался открытым, а маркер подъёма — на диске.
    case aborted
    /// Логи стёрты кнопкой «Очистить все логи».
    case cleared
    /// Docker выключен сам: работающих контейнеров не осталось
    /// (`EngineDemand/idleStopDelay`).
    case idle

    /// Строка для списка запусков: ключ и аргументы, слова — на экране
    /// (``LocalizedMessage``), потому что язык знает приложение, а не ядро.
    public var label: LocalizedMessage {
        switch self {
        case .manual: return .text("journal.end.manual")
        case .crashed: return .text("journal.end.crashed")
        case .notReady: return .text("journal.end.notready")
        case .replaced: return .text("journal.end.replaced")
        case .abandoned: return .text("journal.end.abandoned")
        case .aborted: return .text("journal.end.aborted")
        case .cleared: return .text("journal.end.cleared")
        case .idle: return .text("journal.end.idle")
        }
    }
}

/// Один запуск движка: номер, границы, причина конца и объём.
public struct RunLogEntry: Codable, Sendable, Equatable, Identifiable {
    /// Номер запуска. Растёт монотонно и переживает перезапуск приложения.
    public var id: Int
    public var startedAt: Date
    public var endedAt: Date?
    public var end: RunEndReason?
    public var lines: Int
    public var bytes: Int
    public var file: String

    public init(
        id: Int,
        startedAt: Date,
        endedAt: Date? = nil,
        end: RunEndReason? = nil,
        lines: Int = 0,
        bytes: Int = 0,
        file: String
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.end = end
        self.lines = lines
        self.bytes = bytes
        self.file = file
    }

    /// Сколько длился запуск: у идущего — до `now`.
    public func duration(now: Date = Date()) -> TimeInterval {
        max(0, (endedAt ?? now).timeIntervalSince(startedAt))
    }
}

/// Строка журнала: номер запуска и время в начале, текст дальше.
///
/// Номер в самой строке, а не только в заголовке секции: журнал копируют из
/// приложения в чат и в отчёт, и без номера по вставленному куску невозможно
/// понять, к какому запуску он относится.
public enum RunLogLine {
    /// Метка строки: `#12 11:20:03`.
    public static func stamp(id: Int, at date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        let hours = String(format: "%02d", parts.hour ?? 0)
        let minutes = String(format: "%02d", parts.minute ?? 0)
        let seconds = String(format: "%02d", parts.second ?? 0)
        return "#\(id) \(hours):\(minutes):\(seconds)"
    }

    /// Полная строка журнала.
    public static func format(
        id: Int,
        at date: Date,
        text: String,
        calendar: Calendar = .current
    ) -> String {
        stamp(id: id, at: date, calendar: calendar) + " " + text
    }

    /// Обратный разбор: номер запуска и текст без метки. `nil` — строка не
    /// наша (файл остался от прежней версии приложения).
    public static func parse(_ line: String) -> (run: Int, text: String)? {
        guard line.hasPrefix("#") else { return nil }
        let parts = line.dropFirst().split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let run = Int(parts[0]) else { return nil }
        return (run, String(parts[2]))
    }

    /// Текст строки без метки: для фильтра, чтобы номер запуска не совпадал
    /// с поиском «12» у каждой строки.
    public static func text(of line: String) -> String {
        parse(line)?.text ?? line
    }
}

/// Фильтр журнала: «только ошибки» и поиск по подстроке.
public struct LogFilter: Sendable, Equatable {
    public var query: String
    public var onlyErrors: Bool

    public init(query: String = "", onlyErrors: Bool = false) {
        self.query = query
        self.onlyErrors = onlyErrors
    }

    public var isActive: Bool {
        onlyErrors || !query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    public func matches(_ line: String) -> Bool {
        let text = RunLogLine.text(of: line)
        if onlyErrors && !Self.isError(text) { return false }
        let needle = query.trimmingCharacters(in: .whitespaces)
        if needle.isEmpty { return true }
        return text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    public func apply(to lines: [String]) -> [String] {
        guard isActive else { return lines }
        return lines.filter(matches)
    }

    /// Слова, по которым строку считаем ошибкой. Список закрытый и проверяемый
    /// тестом: «только ошибки» не должно зависеть от догадок на глаз.
    ///
    /// Это подстроки распознавания чужого текста, а не надписи интерфейса: в
    /// журнал попадают строки движка и гостя (`qemu.log`, консоль), и фильтр
    /// ищет в них слова обоих языков. Переводить их нельзя — по ним же ищут
    /// глазами в скопированном журнале.
    static let errorWords = [
        "ошибк", "error", "failed", "failure", "fail:", "fatal", "panic",
        "отказ", "не удалось", "не смог", "не отвечает", "не поднялась",
        "не остановился", "сбой", "exception", "errno"
    ]

    public static func isError(_ line: String) -> Bool {
        let text = RunLogLine.text(of: line).lowercased()
        return errorWords.contains { text.contains($0) }
    }
}

/// Поведение прокрутки: экран открывается на последней строке и следит за
/// концом только пока человек не отлистал вверх.
///
/// Правило отдельно от SwiftUI: «дёргается / не дёргается» проверяется тестом,
/// а не на глаз на телефоне.
public enum LogTail {
    /// Насколько близко к концу считается «внизу». 40 пунктов — меньше строки
    /// текста: палец, отпущенный у конца, не должен выключать слежение.
    public static let followThreshold: Double = 40

    /// Следить ли за концом при приходе новых строк.
    ///
    /// - Parameter distanceFromBottom: сколько ещё осталось до конца списка,
    ///   в пунктах. `nil` — размеры ещё не посчитаны (первый кадр): тогда
    ///   считаем, что человек внизу, и открываем экран на последней строке.
    public static func shouldFollow(distanceFromBottom: Double?) -> Bool {
        guard let distance = distanceFromBottom else { return true }
        return distance <= followThreshold
    }
}

/// Журналы запусков на диске: один файл на запуск плюс `index.json`.
///
/// Файлы, а не память: приложение убивают (сторож iOS, свайп из переключателя),
/// и журнал в памяти исчез бы вместе с причиной, ради которой его читают.
/// Каталог задаёт вызывающий: в приложении это папка среды, в тестах — временная.
///
/// Текст строк — на языке записи: `render` превращает сообщение ядра в слова
/// (``LocalizedMessage/text(using:language:)``). Ядро языка не знает, поэтому
/// рендер даёт приложение (`coreText`); без него строка пишется ключом и
/// аргументами (`logText`) — это честный, разбираемый, но не предназначенный
/// человеку вид, и он же — то, что проверяет тест ядра.
public final class RunLogStore {
    public let directory: URL
    public let limits: RunLogLimits
    /// Как сообщение ядра превращается в текст в файле журнала.
    public let render: (LocalizedMessage) -> String

    private var entries: [RunLogEntry] = []
    /// Номер следующего запуска. Хранится в индексе, поэтому не сбрасывается
    /// ни перезапуском приложения, ни очисткой логов.
    private var nextID = 1
    /// Открытый запуск. `nil` — движок не поднимали в этом процессе.
    private var openRun: Int?
    /// Логи стёрли, пока запуск идёт: новые строки не пишем, иначе экран
    /// «чистить больше нечего» сразу заполнился бы тем же запуском.
    private var silenced = false
    /// Строки, которые вытеснены лимитом: их показываем один раз в журнале
    /// следующего запуска.
    private var pendingPruneNotes: [LocalizedMessage] = []
    /// Идёт проверка пределов: её собственная запись в журнал не должна
    /// запускать вторую проверку.
    private var limitPassRunning = false

    private static let indexName = "index.json"
    /// События до первого запуска: пишутся на диск сразу, а не копятся
    /// в памяти обрезанным хвостом. Файл переживает падение приложения и
    /// целиком переливается в первый же `begin`.
    private static let pendingName = "pending.log"

    public init(
        directory: URL,
        limits: RunLogLimits = .default,
        render: @escaping (LocalizedMessage) -> String = { $0.logText }
    ) {
        self.directory = directory
        self.limits = limits
        self.render = render
        load()
    }

    // MARK: - Что снаружи видят

    /// Номер текущего (открытого) запуска.
    public var currentRunID: Int? { silenced ? nil : openRun }

    /// Есть ли вообще что показывать.
    public var isEmpty: Bool { entries.isEmpty }

    /// Запуски от нового к старому — в этом порядке они идут в списке.
    public var runs: [RunLogEntry] { entries.sorted { $0.id > $1.id } }

    /// Запуск по номеру.
    public func run(id: Int) -> RunLogEntry? { entries.first { $0.id == id } }

    /// Строки запуска — весь файл, без среза.
    public func lines(of id: Int) -> [String] {
        guard let entry = run(id: id) else { return [] }
        guard let data = try? Data(contentsOf: fileURL(entry.file)),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text
            .replacingOccurrences(of: "\r", with: "")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
    }

    /// Последние `limit` строк запуска. Для служебных нужд (классификация
    /// отказа); экран и «Поделиться» читают ``lines(of:)`` целиком.
    public func tail(of id: Int, limit: Int = 400) -> [String] {
        let url = run(id: id).map { fileURL($0.file) }
        guard let url, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return [] }
        // Окно с запасом: одна строка журнала — до пары килобайт (хвост стека
        // QEMU), 128 КБ хватает на 400 строк в худшем случае.
        let window: UInt64 = 128 * 1024
        try? handle.seek(toOffset: size > window ? size - window : 0)
        guard let data = try? handle.readToEnd(),
              let text = String(data: data, encoding: .utf8) else { return [] }
        var lines = text
            .replacingOccurrences(of: "\r", with: "")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        if size > window && !lines.isEmpty {
            // Первая строка окна может быть обрезана на середине.
            lines.removeFirst()
        }
        return Array(lines.suffix(limit))
    }

    // MARK: - Жизненный цикл запуска

    /// Событие до открытого запуска: если запуск идёт — в него, иначе на диск
    /// в `pending.log`. Так строки не теряются ни по количеству (раньше в
    /// памяти держался только хвост из 200), ни при падении до `begin`.
    public func appendPending(_ text: String, at date: Date = Date()) {
        guard !silenced else { return }
        if openRun != nil {
            append(text, at: date)
            return
        }
        createDirectory()
        let url = fileURL(Self.pendingName)
        let clean = text.replacingOccurrences(of: "\r", with: "")
        guard let data = (clean + "\n").data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Забирает накопленные до запуска строки и удаляет файл ожидания.
    private func takePending() -> [String] {
        let url = fileURL(Self.pendingName)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [] }
        try? FileManager.default.removeItem(at: url)
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return text
            .replacingOccurrences(of: "\r", with: "")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
    }

    /// Начинает новый запуск. Открытый считался заменённым новым.
    ///
    /// - Parameter banner: первая строка журнала — версия приложения
    ///   (`Stead 0.5 (214) @ abc1234`). `nil` — строка не пишется.
    @discardableResult
    public func begin(at date: Date = Date(), note: LocalizedMessage? = nil, banner: String? = nil) -> RunLogEntry {
        if openRun != nil {
            end(.replaced, at: date)
        }
        silenced = false
        let id = nextID
        nextID += 1
        let file = "run-\(id).log"
        let entry = RunLogEntry(id: id, startedAt: date, file: file)
        entries.append(entry)
        openRun = id
        if let banner, !banner.isEmpty {
            append(banner, at: date)
        }
        let notes = pendingPruneNotes
        pendingPruneNotes = []
        for line in notes {
            append(line, at: date)
        }
        let start = RunRecord.start(note: note ?? .text("run.start.title"))
        append(start.line(render: render), at: date)
        append(start.detailsLine(render: render), at: date)
        // События, записанные до начала запуска, — первыми в его журнале.
        for line in takePending() {
            append(line, at: date)
        }
        save()
        enforceLimits(at: date)
        return run(id: id) ?? entry
    }

    /// Дописывает строку в текущий запуск. Без открытого запуска или после
    /// очистки строка отбрасывается: писать её некуда и незачем.
    ///
    /// Строка сразу уходит в файл на диске: падение приложения не теряет уже
    /// выданное. Файл открытого запуска не подрезается и не удаляется —
    /// владелец видит полный лог запуска (``enforceLimits``); предел `maxBytes`
    /// вытесняет только закрытые запуски, от старых к новым.
    public func append(_ text: String, at date: Date = Date()) {
        guard !silenced, let id = openRun, var entry = run(id: id) else { return }
        writeLine(text, to: &entry, at: date)
        replace(entry)
        // Растущий журнал проверяем по ходу: иначе «20 МБ» сработало бы только
        // при следующем запуске, а текущий успел бы раздуться.
        if entries.reduce(0, { $0 + $1.bytes }) > limits.maxBytes {
            enforceLimits(at: date)
        }
    }

    /// Пишет строку в файл конкретного запуска и обновляет его счётчики.
    private func writeLine(_ text: String, to entry: inout RunLogEntry, at date: Date) {
        let line = RunLogLine.format(id: entry.id, at: date, text: text)
        guard let data = (line + "\n").data(using: .utf8) else { return }
        let url = fileURL(entry.file)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
        entry.lines += 1
        entry.bytes += data.count
    }

    /// Дописывает строку, собранную ядром как сообщение: слова — на языке
    /// записи, а не ключом.
    public func append(_ message: LocalizedMessage, at date: Date = Date()) {
        append(render(message), at: date)
    }

    /// Закрывает текущий запуск с причиной.
    ///
    /// Перед закрытием в журнал пишется итог в две строки: заголовок словами
    /// («итог: Docker не запустился») и техническая строка «подробности» с
    /// машинным кодом и уликой (``RunRecord``). Код нужен, чтобы искать и
    /// сравнивать запуски, но человеку он мешает на первом плане — экран
    /// прячет вторую строку под раскрытие «Подробности».
    public func end(_ reason: RunEndReason, at date: Date = Date()) {
        guard let id = openRun else { return }
        let record: RunRecord
        if reason == .crashed {
            // Улика — в самом запуске: вердикт приложения или хвост лога.
            record = RunRecord.failure(in: tail(of: id, limit: 400))
                ?? RunRecord(code: .failureUnknown, message: reason.label)
        } else {
            record = RunRecord.stop(reason)
        }
        append(record.line(render: render), at: date)
        append(record.detailsLine(render: render), at: date)
        // Запись итога могла упереться в предел и вытеснить старые запуски:
        // закрываем тот, что ещё есть, а не воскрешаем удалённый.
        guard var entry = run(id: id) else { return }
        entry.endedAt = date
        entry.end = reason
        replace(entry)
        openRun = nil
        silenced = false
        save()
        enforceLimits(at: date)
    }

    /// Запуск, оставшийся открытым от прошлого процесса: приложение убили, не
    /// остановив среду. Такой журнал закрываем честной причиной, чтобы список
    /// не показывал вечный «текущий» запуск.
    public func closeAbandoned(at date: Date = Date()) {
        guard openRun == nil else { return }
        for entry in entries where entry.endedAt == nil {
            var closed = entry
            // Конец — не раньше начала: часы телефона могут уехать назад.
            closed.endedAt = max(date, entry.startedAt)
            closed.end = .abandoned
            replace(closed)
        }
        save()
    }

    /// Закрывает оборванный подъём как прерванный системой (jetsam).
    ///
    /// Отличие от ``closeAbandoned``: на диске остался маркер незавершённого
    /// подъёма, то есть процесс убит посреди загрузки. В файл запуска пишутся
    /// слова `boot: прервано системой (jetsam), пик памяти N МБ` и техническая
    /// строка с кодом `BOOT-ABORTED`, чтобы вылет был виден в журнале, а не
    /// выглядел как «ошибки нет».
    public func closeAborted(at date: Date = Date(), peakMemoryMB: Int? = nil) {
        guard openRun == nil else { return }
        var changed = false
        for index in entries.indices where entries[index].endedAt == nil {
            var entry = entries[index]
            entry.endedAt = max(date, entry.startedAt)
            if let peakMemoryMB {
                let peak = max(peakMemoryMB, 0)
                let message = LocalizedMessage("journal.boot.aborted", .number(peak))
                let record = RunRecord(
                    code: .bootAborted,
                    message: message,
                    causeKey: "journal.boot.aborted"
                )
                writeLine(render(message), to: &entry, at: date)
                writeLine(record.detailsLine(render: render), to: &entry, at: date)
                entry.end = .aborted
            } else {
                entry.end = .abandoned
            }
            entries[index] = entry
            changed = true
        }
        if changed { save() }
    }

    // MARK: - Очистка и пределы

    /// Удаляет журналы всех запусков.
    ///
    /// Трогает только каталог журналов: файлы среды (`guest.img`,
    /// `docker-data.img`), настройки и данные приложения лежат рядом и
    /// остаются нетронутыми — это проверяется тестом.
    public func clearAll() {
        for entry in entries {
            try? FileManager.default.removeItem(at: fileURL(entry.file))
        }
        entries = []
        pendingPruneNotes = []
        try? FileManager.default.removeItem(at: fileURL(Self.pendingName))
        // Счётчик номеров не сбрасываем: номер запуска — это история, а не
        // «сколько журналов сейчас лежит».
        if openRun != nil { silenced = true }
        save()
    }

    /// Вытесняет старые запуски, пока не уложимся в пределы.
    /// - Returns: номера удалённых запусков.
    @discardableResult
    public func enforceLimits(at date: Date = Date()) -> [Int] {
        // Запись «удалены логи запусков №…» сама проходит через append и может
        // снова позвать сюда: без флага это был бы цикл.
        guard !limitPassRunning else { return [] }
        limitPassRunning = true
        defer { limitPassRunning = false }
        var removed: [Int] = []

        // 1. Число запусков.
        while entries.count > limits.maxRuns {
            guard let oldest = entries.filter({ $0.id != openRun }).min(by: { $0.id < $1.id }) else { break }
            drop(oldest, into: &removed)
        }

        // 2. Суммарный объём. Сначала уходят закрытые запуски от старых к новым.
        var total = entries.reduce(0) { $0 + $1.bytes }
        while total > limits.maxBytes {
            guard let oldest = entries.filter({ $0.id != openRun }).min(by: { $0.id < $1.id }) else { break }
            total -= oldest.bytes
            drop(oldest, into: &removed)
        }

        // 3. Текущий запуск не подрезаем: владелец видит полный лог запуска,
        //    а не его хвост. Ограничение диска — вытеснение закрытых запусков
        //    выше; один толстый запуск остаётся целиком.
        _ = total

        if !removed.isEmpty {
            let list = removed.sorted().map(String.init).joined(separator: ", ")
            let note = LocalizedMessage(
                "journal.prune.note",
                .text(list),
                .number(limits.maxRuns),
                .number(limits.maxBytes / 1_000_000)
            )
            if openRun != nil {
                append(note, at: date)
            } else {
                // Журнала ещё нет: сообщение уйдёт первой строкой следующего
                // запуска, иначе лимит сработает молча.
                pendingPruneNotes.append(note)
            }
        }
        save()
        return removed
    }

    // MARK: - Файлы

    public func fileURL(_ name: String) -> URL {
        directory.appendingPathComponent(name)
    }

    private var indexURL: URL { fileURL(Self.indexName) }

    private struct Index: Codable {
        var nextID: Int
        var runs: [RunLogEntry]
    }

    private func load() {
        createDirectory()
        if let data = try? Data(contentsOf: indexURL),
           let index = try? JSONDecoder().decode(Index.self, from: data) {
            entries = index.runs
            nextID = max(index.nextID, (entries.map(\.id).max() ?? 0) + 1)
        } else {
            // Индекс потерян (падение между записью файла и индексом):
            // запуски восстанавливаем по самим файлам, а не оставляем пустоту.
            entries = []
            nextID = 1
        }
        var changed = false

        // Файлы на диске — источник правды: приложение могли убить между
        // записью строки и сохранением индекса. Пересчитываем размер и число
        // строк по файлу, а файлы без записи в индексе добавляем.
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        var seen = Set<Int>()
        for url in urls {
            let name = url.lastPathComponent
            guard name.hasPrefix("run-"), name.hasSuffix(".log") else { continue }
            let digits = name.dropFirst(4).dropLast(4)
            guard let id = Int(digits) else { continue }
            seen.insert(id)
            let stats = Self.fileStats(url)
            if let i = entries.firstIndex(where: { $0.id == id }) {
                if entries[i].bytes != stats.bytes || entries[i].lines != stats.lines {
                    entries[i].bytes = stats.bytes
                    entries[i].lines = stats.lines
                    changed = true
                }
            } else {
                let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
                let started = values?.creationDate ?? values?.contentModificationDate ?? Date()
                entries.append(RunLogEntry(
                    id: id,
                    startedAt: started,
                    lines: stats.lines,
                    bytes: stats.bytes,
                    file: name
                ))
                changed = true
            }
        }
        // Запись в индексе без файла: файл потерян или стёрт — убираем.
        let orphans = entries.filter { !seen.contains($0.id) && $0.id != openRun }
        if !orphans.isEmpty {
            // Если файлов ещё не было вовсе (новый каталог), индекс пуст —
            // сюда не попадаем. Несуществующие файлы чистим только когда
            // каталог вообще содержит запуски: иначе это гонка первого старта.
            if !seen.isEmpty {
                entries.removeAll { orphan in orphans.contains { $0.id == orphan.id } }
                changed = true
            }
        }
        nextID = max(nextID, (entries.map(\.id).max() ?? 0) + 1)
        if changed { save() }
    }

    private static func fileStats(_ url: URL) -> (bytes: Int, lines: Int) {
        guard let data = try? Data(contentsOf: url) else { return (0, 0) }
        let lines = data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        return (data.count, lines)
    }

    private func save() {
        createDirectory()
        let index = Index(nextID: max(nextID, (entries.map(\.id).max() ?? 0) + 1), runs: entries)
        guard let data = try? JSONEncoder().encode(index) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    private func createDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func replace(_ entry: RunLogEntry) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
        } else {
            entries.append(entry)
        }
    }

    private func drop(_ entry: RunLogEntry, into removed: inout [Int]) {
        try? FileManager.default.removeItem(at: fileURL(entry.file))
        entries.removeAll { $0.id == entry.id }
        removed.append(entry.id)
    }

}
