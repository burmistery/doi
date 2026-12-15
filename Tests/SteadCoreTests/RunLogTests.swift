// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Журналы по номеру запуска: группировка, пределы, очистка.
final class RunLogTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("runlog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func store(_ limits: RunLogLimits = .default) -> RunLogStore {
        RunLogStore(directory: root.appendingPathComponent("logs", isDirectory: true), limits: limits)
    }

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Группировка

    func testEachStartGetsNextNumber() {
        let log = store()
        XCTAssertEqual(log.begin(at: t0).id, 1)
        log.append("Docker: запуск…", at: t0)
        log.end(.manual, at: t0.addingTimeInterval(60))

        XCTAssertEqual(log.begin(at: t0.addingTimeInterval(120)).id, 2)
        log.end(.crashed, at: t0.addingTimeInterval(180))

        XCTAssertEqual(log.runs.map(\.id), [2, 1], "новый запуск выше старого")
        XCTAssertEqual(log.run(id: 1)?.end, .manual)
        XCTAssertEqual(log.run(id: 2)?.end, .crashed)
    }

    func testNumbersSurviveReopeningTheStore() {
        let directory = root.appendingPathComponent("logs", isDirectory: true)
        let first = RunLogStore(directory: directory)
        first.begin(at: t0)
        first.append("шаг", at: t0)
        first.end(.manual, at: t0.addingTimeInterval(10))

        // Новый процесс: приложение перезапустили.
        let second = RunLogStore(directory: directory)
        XCTAssertEqual(second.runs.map(\.id), [1], "старый запуск не потерян")
        XCTAssertEqual(second.begin(at: t0.addingTimeInterval(100)).id, 2,
                       "номер продолжается, а не начинается с единицы")
    }

    func testLinesCarryRunNumber() {
        let log = store()
        log.begin(at: t0)
        log.append("гость: загрузка", at: t0)
        log.append("docker: 1.57", at: t0.addingTimeInterval(5))

        let lines = log.lines(of: 1)
        // Начало запуска — заголовок и «Подробности» (две строки), затем две
        // записи: код начала не в заголовке, но и не потерян.
        XCTAssertEqual(lines.count, 4, "две строки начала запуска плюс две записи")
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("#1 ") })
        XCTAssertEqual(RunLogLine.parse(lines[2])?.text, "гость: загрузка")
        XCTAssertEqual(RunLogLine.parse(lines[2])?.run, 1)
    }

    func testStartOfNewRunClosesPreviousAsReplaced() {
        let log = store()
        log.begin(at: t0)
        log.append("висит", at: t0)
        _ = log.begin(at: t0.addingTimeInterval(30))

        XCTAssertEqual(log.run(id: 1)?.end, .replaced)
        XCTAssertNil(log.run(id: 2)?.end)
        XCTAssertEqual(log.currentRunID, 2)
    }

    func testDurationIsMeasuredForFinishedAndRunningRuns() {
        let log = store()
        log.begin(at: t0)
        log.end(.manual, at: t0.addingTimeInterval(754))

        let finished = log.run(id: 1)?.duration() ?? -1
        XCTAssertEqual(finished, 754, accuracy: 0.0001)
        log.begin(at: t0.addingTimeInterval(1000))
        let open = try? XCTUnwrap(log.run(id: 2))
        XCTAssertEqual(open?.duration(now: t0.addingTimeInterval(1126)) ?? -1, 126, accuracy: 0.0001)
    }

    func testAppKilledLeavesRunWithoutEndMarker() throws {
        let directory = root.appendingPathComponent("logs", isDirectory: true)
        let first = RunLogStore(directory: directory)
        first.begin(at: t0)
        first.append("шаг", at: t0)

        let second = RunLogStore(directory: directory)
        second.closeAbandoned(at: t0.addingTimeInterval(300))
        XCTAssertEqual(second.run(id: 1)?.end, .abandoned)
        XCTAssertEqual(second.run(id: 1)?.endedAt, t0.addingTimeInterval(300))
        XCTAssertEqual(second.currentRunID, nil)
    }

    // MARK: - Пределы

    func testKeepsOnlyLastRunsAndSaysWhichItDropped() {
        let log = store(RunLogLimits(maxRuns: 3, maxBytes: 20_000_000))
        for index in 0..<5 {
            log.begin(at: t0.addingTimeInterval(Double(index) * 100))
            log.append("шаг \(index)", at: t0)
            log.end(.manual, at: t0.addingTimeInterval(Double(index) * 100 + 5))
        }

        XCTAssertEqual(log.runs.map(\.id), [5, 4, 3], "остались последние три запуска")
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.fileURL("run-1.log").path))

        // Пояснение — в журнале того запуска, при котором сработал предел,
        // а не молча.
        log.begin(at: t0.addingTimeInterval(900))
        let text = (log.runs.flatMap { log.lines(of: $0.id) }).joined(separator: "\n")
        XCTAssertTrue(text.contains("journal.prune.note"), "вытеснение объяснено: \(text)")
        // Каждый проход лимита пишет свою строку: номера 1 и 2 удалялись
        // разными запусками, и оба случая названы.
        XCTAssertTrue(text.contains("journal.prune.note(1,"), "номер 1 назван: \(text)")
        XCTAssertTrue(text.contains("journal.prune.note(2,"), "номер 2 назван: \(text)")
    }

    func testTotalSizeLimitEvictsOldestFirst() {
        // Предел меньше одного запуска: держим только самый свежий журнал.
        let log = store(RunLogLimits(maxRuns: 10, maxBytes: 4_000))
        for index in 0..<4 {
            log.begin(at: t0.addingTimeInterval(Double(index) * 100))
            for line in 0..<20 {
                log.append(String(repeating: "x", count: 40) + " \(line)", at: t0)
            }
            log.end(.manual, at: t0.addingTimeInterval(Double(index) * 100 + 5))
        }
        let total = log.runs.reduce(0) { $0 + $1.bytes }
        XCTAssertLessThanOrEqual(total, 4_000, "суммарный объём уложен в предел")
        XCTAssertEqual(log.runs.first?.id, 4, "самый свежий запуск на месте")
    }

    func testOversizedCurrentRunIsKeptWholeNotDeleted() {
        let log = store(RunLogLimits(maxRuns: 10, maxBytes: 8_000))
        log.begin(at: t0)
        // 120 строк по ~110 байт — вчетверо больше предела. Открытый запуск
        // не подрезаем и не удаляем: владелец видит его полный лог.
        for line in 0..<120 {
            log.append(String(repeating: "y", count: 100) + " \(line)", at: t0)
        }
        let entry = try? XCTUnwrap(log.run(id: 1))
        XCTAssertEqual(entry?.endedAt, nil, "текущий запуск не закрываем")
        XCTAssertGreaterThan(entry?.bytes ?? 0, 8_000, "файл не подрезан под предел")
        let lines = log.lines(of: 1)
        XCTAssertEqual(lines.count, 122, "две строки начала плюс все 120 записей")
        XCTAssertTrue(lines.contains { $0.contains(" 0") }, "начало журнала на месте")
        XCTAssertTrue(lines.last?.contains(" 119") ?? false, "хвост журнала на месте")
        XCTAssertEqual(entry?.lines, lines.count, "счётчик строк совпадает с файлом")
    }

    // MARK: - Полнота и сохранность

    func testRunLinesAreReadWholeBeyondTailWindow() {
        let log = store()
        log.begin(at: t0)
        // 700 строк и длинные строки: больше старого среза 500 и больше окна
        // tail(of:), но lines(of:) отдаёт всё.
        for line in 0..<700 {
            log.append("шаг " + String(repeating: "a", count: 150) + " \(line)", at: t0)
        }
        let lines = log.lines(of: 1)
        XCTAssertEqual(lines.count, 702, "видны все строки запуска, а не 500")
        XCTAssertTrue(lines.contains { $0.contains(" 0") }, "самое начало на месте")
        XCTAssertTrue(lines.last?.contains(" 699") ?? false, "самый конец на месте")
    }

    func testLinesWrittenBeforeStartGoToDiskAndSurviveRestart() throws {
        let directory = root.appendingPathComponent("logs", isDirectory: true)
        let first = RunLogStore(directory: directory)
        for index in 0..<250 {
            first.appendPending("до старта \(index)", at: t0)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.fileURL("pending.log").path),
                      "строки до запуска уже на диске")

        // Процесс упал до begin; новый процесс начинает запуск.
        let second = RunLogStore(directory: directory)
        second.begin(at: t0.addingTimeInterval(5))
        let lines = second.lines(of: 1)
        let texts = lines.compactMap { RunLogLine.parse($0)?.text }
        XCTAssertEqual(texts.filter { $0.hasPrefix("до старта ") }.count, 250,
                       "ни одна строка до запуска не потеряна (раньше держали 200)")
        XCTAssertTrue(texts.contains("до старта 0"))
        XCTAssertTrue(texts.contains("до старта 249"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.fileURL("pending.log").path),
                       "pending.log забран в журнал запуска")
    }

    func testLostIndexIsRebuiltFromRunFiles() throws {
        let directory = root.appendingPathComponent("logs", isDirectory: true)
        let first = RunLogStore(directory: directory)
        first.begin(at: t0)
        first.append("важный шаг", at: t0)
        first.end(.manual, at: t0.addingTimeInterval(10))
        try FileManager.default.removeItem(at: first.fileURL("index.json"))

        let second = RunLogStore(directory: directory)
        XCTAssertEqual(second.runs.map(\.id), [1], "запуск восстановлен по файлу")
        XCTAssertTrue(second.lines(of: 1).contains { $0.contains("важный шаг") })
        XCTAssertEqual(second.begin(at: t0.addingTimeInterval(100)).id, 2,
                       "номер продолжается после восстановления")
    }

    func testDefaultLimitsKeepAtLeastTwentyRuns() {
        XCTAssertGreaterThanOrEqual(RunLogLimits.default.maxRuns, 20)
    }

    // MARK: - Очистка

    func testClearAllRemovesEveryRun() {
        let log = store()
        log.begin(at: t0)
        log.append("шаг", at: t0)
        log.end(.manual, at: t0.addingTimeInterval(5))
        log.begin(at: t0.addingTimeInterval(50))
        log.append("ещё шаг", at: t0)

        log.clearAll()

        XCTAssertTrue(log.isEmpty)
        XCTAssertTrue(log.runs.isEmpty)
        XCTAssertTrue(log.lines(of: 1).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.fileURL("run-1.log").path))
        XCTAssertEqual(log.currentRunID, nil)
    }

    func testAfterClearTheCurrentRunStaysSilentUntilNextStart() {
        let log = store()
        log.begin(at: t0)
        log.append("шаг", at: t0)
        log.clearAll()

        log.append("это не должно появиться", at: t0.addingTimeInterval(1))
        XCTAssertTrue(log.isEmpty, "после очистки экран пуст, а не наполняется тем же запуском")

        log.begin(at: t0.addingTimeInterval(60))
        log.append("новый запуск", at: t0.addingTimeInterval(61))
        XCTAssertEqual(log.runs.count, 1)
        XCTAssertEqual(log.runs.first?.id, 2, "номер продолжается с того, где остановились")
    }

    /// Очистка журналов не трогает среду: образы, настройки и прочие файлы
    /// лежат рядом и обязаны остаться нетронутыми.
    func testClearingLogsDoesNotTouchEnvironment() throws {
        // Раскладка как на телефоне: Guest/ содержит образы, журналы — в Guest/logs.
        let guest = root.appendingPathComponent("Guest", isDirectory: true)
        let logs = guest.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let systemImage = try write(guest.appendingPathComponent("guest.img"), bytes: 512 * 1024)
        let dataImage = try write(guest.appendingPathComponent("docker-data.img"), bytes: 256 * 1024)
        let settings = try write(guest.appendingPathComponent("settings.json"), bytes: 200)

        let log = RunLogStore(directory: logs)
        log.begin(at: t0)
        log.append("шаг", at: t0)
        log.end(.crashed, at: t0.addingTimeInterval(30))

        log.clearAll()

        XCTAssertEqual(try Data(contentsOf: systemImage), Data(repeating: 0xAB, count: 512 * 1024),
                       "guest.img не тронут")
        XCTAssertEqual(try Data(contentsOf: dataImage), Data(repeating: 0xAB, count: 256 * 1024),
                       "docker-data.img не тронут")
        XCTAssertEqual(try Data(contentsOf: settings), Data(repeating: 0xAB, count: 200),
                       "настройки не тронуты")
        XCTAssertTrue(log.isEmpty)
        let left = try FileManager.default.contentsOfDirectory(atPath: logs.path)
        XCTAssertEqual(left.sorted(), ["index.json"], "в каталоге журналов остался только пустой индекс")
    }

    private func write(_ url: URL, bytes: Int) throws -> URL {
        try Data(repeating: 0xAB, count: bytes).write(to: url)
        return url
    }

    // MARK: - Метка строки

    func testStampIsStableAndParseable() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 3 * 3600)!
        let date = Date(timeIntervalSince1970: 1_800_000_000) // 11:00:00 +03:00
        let line = RunLogLine.format(id: 7, at: date, text: "докер: 1.57", calendar: calendar)
        XCTAssertEqual(line, "#7 11:00:00 докер: 1.57")
        XCTAssertEqual(RunLogLine.parse(line)?.run, 7)
        XCTAssertEqual(RunLogLine.parse(line)?.text, "докер: 1.57")
        XCTAssertNil(RunLogLine.parse("строка без метки: #12"))
    }
}
