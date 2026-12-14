// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Журнал запросов дописывается с конца и не переписывается: строки, попавшие
/// в него до маскирования, лежат открытым текстом. Их чистит `LogScrubber` —
/// иначе секрет остаётся и на диске телефона, и на экране «Логи».
final class LogScrubberTests: XCTestCase {
    private var folder: URL!
    /// Чем приложение заменяет значение переменной среды: маркер приходит из
    /// каталога (`L("log.masked")`) — ядро слова не выбирает.
    private let marker = StringsCatalog.bundled().text("log.masked", language: StringsCatalog.sourceLanguage)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-scrub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testEnvironmentValueInOneLineIsMaskedAndNeighboursStayIntact() {
        let old = #"20:11:52 → POST /containers/create?name=nginx {⏎ "Env":["K=secret"], ⏎ "Image":"nginx"}"#
        let text = [
            "20:11:50 → GET /containers/json",
            old,
            "20:11:53 ← 201 за 0.1 с"
        ].joined(separator: "\n")

        let result = LogScrubber.scrub(text, marker: marker)
        let lines = result.text.components(separatedBy: "\n")

        XCTAssertEqual(result.changedLines, 1, "менять надо ровно строку с секретом")
        XCTAssertEqual(lines[0], "20:11:50 → GET /containers/json")
        XCTAssertEqual(lines[2], "20:11:53 ← 201 за 0.1 с")
        XCTAssertFalse(result.text.contains("secret"))
        XCTAssertTrue(lines[1].contains(#""Env":["K=<скрыто>"]"#), lines[1])
    }

    func testAlreadyCleanLogIsUntouchedAndReportsNothing() {
        // Идемпотентность: по файлу, очищенному в прошлый запуск, второй прогон
        // не должен ни менять текст, ни считать строки изменёнными.
        let text = "20:11:52 → POST /containers/create {\"Env\":[\"K=<скрыто>\"]}\n"
        let result = LogScrubber.scrub(text, marker: marker)

        XCTAssertTrue(result.isClean)
        XCTAssertEqual(result.text, text)
    }

    func testTrailingNewlineAndEmptyLinesArePreserved() {
        let text = "\n20:11:52 → POST /containers/create {\"Env\":[\"K=secret\"]}\n\n"
        let result = LogScrubber.scrub(text, marker: marker)

        XCTAssertEqual(result.changedLines, 1)
        XCTAssertTrue(result.text.hasSuffix("\n\n"), "хвост файла — не наше дело")
        XCTAssertTrue(result.text.hasPrefix("\n"))
        XCTAssertFalse(result.text.contains("secret"))
    }

    func testFileOnDiskIsRewrittenAndOtherLinesKeepTheirBytes() throws {
        let url = folder.appendingPathComponent("docker-api.log")
        let text = [
            "20:11:52 → POST /containers/create?name=nginx-8e11 {⏎ \"Env\":[\"K=secret\"]}",
            "20:12:00 ← 201 за 0.2 с",
            ""
        ].joined(separator: "\n")
        try text.write(to: url, atomically: true, encoding: .utf8)

        let changed = try LogScrubber.scrubFile(at: url, marker: marker)

        let after = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(changed, 1)
        XCTAssertFalse(after.contains("secret"))
        XCTAssertTrue(after.contains(#""Env":["K=<скрыто>"]"#), after)
        XCTAssertTrue(after.contains("20:12:00 ← 201 за 0.2 с"))
        XCTAssertTrue(after.hasSuffix("\n"), "перевод строки в конце файла должен остаться")
        // Временный файл после подмены не остаётся.
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(names, ["docker-api.log"])
    }

    func testCleanFileOnDiskIsNotRewritten() throws {
        let url = folder.appendingPathComponent("docker-api.log")
        let text = "20:11:52 ← 200 за 0.1 с\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
        let before = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date

        let changed = try LogScrubber.scrubFile(at: url, marker: marker)

        let after = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        XCTAssertEqual(changed, 0)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
        XCTAssertEqual(before, after, "чистый журнал на старте приложения переписывать незачем")
    }

    func testMissingFileIsAnErrorTheCallerCanSwallow() {
        let url = folder.appendingPathComponent("нет-такого.log")
        XCTAssertThrowsError(try LogScrubber.scrubFile(at: url, marker: marker))
    }
}
