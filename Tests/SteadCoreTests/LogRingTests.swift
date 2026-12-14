// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Кольцевой журнал: файл на диске, хвост читается окном, старые строки
/// уходят первыми, а прерванный подъём закрывается кодом BOOT-ABORTED.
final class LogRingTests: XCTestCase {
    private var root: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("logring-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testFileTailReadsOnlyWindowAndKeepsWholeLastLines() throws {
        let url = root.appendingPathComponent("console.log")
        var text = ""
        for index in 0..<5000 {
            text += "line \(index) " + String(repeating: "x", count: 60) + "\n"
        }
        try text.write(to: url, atomically: true, encoding: .utf8)

        let lines = FileTail.lines(of: url, lines: 5, window: 1024)
        XCTAssertEqual(lines.count, 5)
        XCTAssertEqual(lines.last?.hasPrefix("line 4999 "), true, "последняя строка целая")
        XCTAssertTrue(lines.allSatisfy { $0.hasPrefix("line ") }, "обрезанной первой строки в выдаче нет")
    }

    func testFileTailTrimsLargeLogToTail() throws {
        let url = root.appendingPathComponent("qemu.log")
        var text = ""
        for index in 0..<3000 {
            text += "row \(index) " + String(repeating: "y", count: 80) + "\n"
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
        let original = try Data(contentsOf: url).count

        let trimmed = FileTail.trim(url, limitBytes: 32 * 1024, keepBytes: 8 * 1024)
        XCTAssertNotNil(trimmed)
        let after = try Data(contentsOf: url)
        XCTAssertLessThan(after.count, original)
        XCTAssertLessThanOrEqual(after.count, 8 * 1024)
        let content = String(decoding: after, as: UTF8.self)
        XCTAssertTrue(content.contains("row 2999 "), "свежий хвост сохранён")
        XCTAssertFalse(content.contains("row 0 "), "начало отрезано")
    }

    func testFileTailTrimDoesNothingBelowLimit() throws {
        let url = root.appendingPathComponent("small.log")
        try "one\ntwo\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertNil(FileTail.trim(url, limitBytes: 1024, keepBytes: 512))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "one\ntwo\n")
    }

    func testRingStaysBoundedAcrossManyAppendsAndKeepsNewest() {
        let log = RunLogStore(
            directory: root.appendingPathComponent("logs", isDirectory: true),
            limits: RunLogLimits(maxRuns: 10, maxBytes: 4_096)
        )
        log.begin(at: t0)
        for index in 0..<300 {
            log.append(String(repeating: "z", count: 80) + " line-\(index)", at: t0)
        }
        let entry = log.run(id: 1)
        XCTAssertNotNil(entry)
        XCTAssertLessThanOrEqual(entry?.bytes ?? .max, 4_096, "файл подрезан по пределу")
        let lines = log.lines(of: 1)
        XCTAssertLessThan(lines.count, 100, "в файле хвост, а не все 300 строк")
        XCTAssertTrue(lines.last?.contains("line-299") ?? false, "последняя строка на месте")
        XCTAssertEqual(entry?.lines, lines.count, "счётчик строк совпадает с файлом")
    }

    func testAbortedBootWritesJetSamLineAndCode() throws {
        let directory = root.appendingPathComponent("logs", isDirectory: true)
        let catalog = StringsCatalog.bundled()
        let render: (LocalizedMessage) -> String = {
            $0.text(using: catalog, language: StringsCatalog.sourceLanguage)
        }
        let first = RunLogStore(directory: directory, render: render)
        first.begin(at: t0)
        first.append("Docker: запуск…", at: t0)

        // Процесс убили посреди подъёма; новый процесс читает журнал.
        let second = RunLogStore(directory: directory, render: render)
        second.closeAborted(at: t0.addingTimeInterval(120), peakMemoryMB: 1536)

        XCTAssertEqual(second.run(id: 1)?.end, .aborted)
        XCTAssertNil(second.currentRunID)
        let text = second.lines(of: 1).joined(separator: "\n")
        XCTAssertTrue(
            text.contains("boot: прервано системой (jetsam), пик памяти 1536 МБ"),
            "строка jetsam с пиком памяти: \(text)"
        )
        XCTAssertTrue(text.contains("code=BOOT-ABORTED"), "код BOOT-ABORTED в «Подробностях»: \(text)")
    }

    func testAbortedBootWithoutPeakStaysPlainAbandoned() throws {
        let directory = root.appendingPathComponent("logs", isDirectory: true)
        let first = RunLogStore(directory: directory)
        first.begin(at: t0)
        let second = RunLogStore(directory: directory)
        second.closeAborted(at: t0.addingTimeInterval(60))
        XCTAssertEqual(second.run(id: 1)?.end, .abandoned)
    }

    func testRunRecordCodeForAbortedIsStable() {
        XCTAssertEqual(RunEventCode.bootAborted.rawValue, "BOOT-ABORTED")
        XCTAssertEqual(RunRecord.code(for: .aborted), .bootAborted)
        XCTAssertEqual(RunEndReason.aborted.label.key, "journal.end.aborted")
    }
}
