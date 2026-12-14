// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Итог запуска в журнале: причина с машинным кодом и уликой.
///
/// Проверяем ровно то, по чему принимают решение: по строке журнала видно, из-за
/// чего запуск закончился, и код можно искать, а не угадывать по формулировке.
///
/// Тест держит **ключи и поля формата**, а не слова: формулировки живут в
/// каталоге (`journal.*`), их проверяют тесты терминологии. Поэтому
/// переформулировка не роняет тест, а смена формата журнала — роняет.
final class RunRecordTests: XCTestCase {
    private var root: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("runrecord-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func store(_ limits: RunLogLimits = .default) -> RunLogStore {
        RunLogStore(directory: root.appendingPathComponent("logs", isDirectory: true), limits: limits)
    }

    /// Рендер приложения: слова на языке-источнике. Проверка формата строки —
    /// то, что увидит человек, а не ключи, которые видит тест по умолчанию.
    private func render(_ message: LocalizedMessage) -> String {
        message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    // MARK: - Начало и конец запуска

    /// Заголовок записи — словами; код живёт отдельной строкой «Подробности»
    /// (ADR 0006: в журнале человек читает, что произошло, без кодов).
    func testStartLineIsWordsAndDetailsKeepCode() {
        let log = store()
        log.begin(at: t0, note: .untranslated("перезапуск Docker"))

        let lines = log.lines(of: 1)
        let first = RunLogLine.text(of: lines.first ?? "")
        XCTAssertTrue(first.contains("перезапуск Docker"), "причина запуска сохранена: \(first)")
        XCTAssertFalse(first.contains("RUN-START"), "кода в заголовке нет: \(first)")

        let details = lines.first(where: RunRecord.isDetailsLine) ?? ""
        XCTAssertTrue(details.contains("code=RUN-START"), "код не выброшен, он в «Подробностях»: \(details)")
        XCTAssertTrue(details.contains("key=run.start.title"), "ключ записи в файле: \(details)")
    }

    func testManualStopWritesWordsThenDetails() throws {
        let log = store()
        log.begin(at: t0)
        log.end(.manual, at: t0.addingTimeInterval(42))

        let lines = log.lines(of: 1)
        let headline = RunLogLine.text(of: try XCTUnwrap(lines.last(where: RunRecord.isHeadline)))
        XCTAssertTrue(headline.contains("journal.end.manual"), "заголовок — по ключу причины: \(headline)")
        XCTAssertFalse(headline.contains("code="), "кода в заголовке нет: \(headline)")

        let details = try XCTUnwrap(lines.last(where: RunRecord.isDetailsLine))
        XCTAssertTrue(details.contains("code=RUN-STOP-MANUAL"), "остановка названа кодом в «Подробностях»: \(details)")
        XCTAssertTrue(details.contains("key=journal.end.manual"), "и ключом: \(details)")
    }

    /// Заголовок и «Подробности» разделимы: экран показывает первое, второе
    /// прячет под раскрытие, а копирование из журнала уносит оба.
    func testRecordSplitsIntoHeadlineAndDetails() {
        let record = RunRecord(
            code: .bootImageMissing,
            message: .text("journal.end.crashed"),
            causeKey: "boot.failure.image.missing",
            source: "qemu.log",
            detail: .untranslated("guest.img: no such file")
        )
        XCTAssertEqual(record.line(), "journal.summary(journal.end.crashed)")
        XCTAssertEqual(
            record.detailsLine(),
            "details: code=BOOT-IMG-MISSING · key=boot.failure.image.missing"
                + " · source=qemu.log · detail=guest.img: no such file"
        )
        let lines = [
            "#1 10:00:00 шаг",
            "#1 10:00:01 \(record.line())",
            "#1 10:00:01 \(record.detailsLine())"
        ]
        let split = RunRecord.split(lines)
        XCTAssertEqual(split.summary.count, 2, "в списке — шаг и заголовок: \(split.summary)")
        XCTAssertEqual(split.details.count, 1, "«Подробности» отдельно: \(split.details)")
        XCTAssertEqual(split.summary + split.details, lines, "ни одна строка не потеряна")
        XCTAssertTrue(RunRecord.isHeadline(split.summary[1]), "заголовок узнан по подписи: \(split.summary[1])")
    }

    func testReplacedRunIsClosedWithItsOwnCode() {
        let log = store()
        log.begin(at: t0)
        log.append("шаг", at: t0)
        _ = log.begin(at: t0.addingTimeInterval(30))

        let text = log.lines(of: 1).joined(separator: "\n")
        XCTAssertTrue(text.contains("code=RUN-STOP-REPLACED"), "причина замены записана в прошлый запуск: \(text)")
        XCTAssertEqual(log.run(id: 1)?.end, .replaced)
        XCTAssertEqual(log.run(id: 2)?.end, nil, "новый запуск не закрыт")
    }

    // MARK: - Отказ

    /// Вердикт приложения важнее хвоста лога: в нём код выхода.
    func testCrashKeepsExitCodeFromVerdict() throws {
        let log = store()
        log.begin(at: t0)
        log.append("отказ: процесс Docker завершился: код 1", at: t0)
        log.append("qemu: segmentation fault at 0x0", at: t0)
        log.end(.crashed, at: t0.addingTimeInterval(10))

        let lines = log.lines(of: 1)
        let headline = RunLogLine.text(of: try XCTUnwrap(lines.last(where: RunRecord.isHeadline)))
        XCTAssertEqual(headline, "journal.summary(journal.end.crashed)", "заголовок — причина словами: \(headline)")

        let details = try XCTUnwrap(lines.last(where: RunRecord.isDetailsLine))
        XCTAssertTrue(details.contains("code=BOOT-EXIT"), "код отказа — выход Docker: \(details)")
        XCTAssertTrue(details.contains("key=boot.failure.process.code"), "ключ причины в файле: \(details)")
        XCTAssertTrue(details.contains("код 1"), "сам код выхода сохранён: \(details)")
        XCTAssertEqual(log.run(id: 1)?.end, .crashed)
    }

    /// Если вердикта нет, улика — в логе движка: файл назван, файл журнала тоже.
    func testCrashTakesEvidenceFromEngineLog() throws {
        let log = store()
        log.begin(at: t0)
        log.append("qemu: Could not open '/Guest/guest.img': No such file or directory", at: t0)
        log.end(.crashed, at: t0.addingTimeInterval(10))

        let lines = log.lines(of: 1)
        let headline = RunLogLine.text(of: try XCTUnwrap(lines.last(where: RunRecord.isHeadline)))
        XCTAssertFalse(headline.contains("qemu"), "улики в заголовке нет: \(headline)")

        let details = try XCTUnwrap(lines.last(where: RunRecord.isDetailsLine))
        XCTAssertTrue(details.contains("code=BOOT-IMG-MISSING"), "опознан отсутствующий образ: \(details)")
        XCTAssertTrue(details.contains("source=qemu.log"), "видно, где улика: \(details)")
        XCTAssertTrue(details.contains("guest.img"), "видно, на каком файле споткнулись: \(details)")
    }

    /// Отказ без улик не молчит: запись всё равно есть, с честным «причина
    /// не опознана».
    func testCrashWithoutEvidenceStillHasCode() throws {
        let log = store()
        log.begin(at: t0)
        log.end(.crashed, at: t0.addingTimeInterval(10))

        let lines = log.lines(of: 1)
        let headline = RunLogLine.text(of: try XCTUnwrap(lines.last(where: RunRecord.isHeadline)))
        XCTAssertEqual(headline, "journal.summary(journal.end.crashed)", "и словами тоже: \(headline)")

        let details = try XCTUnwrap(lines.last(where: RunRecord.isDetailsLine))
        XCTAssertTrue(details.contains("code=RUN-FAILED"), "честный код «не опознана»: \(details)")
    }

    /// Итог — обычная строка журнала: номер запуска и время на месте, потому
    /// что скопированный кусок читают вне приложения.
    func testRecordLineLooksLikeJournalLine() throws {
        let log = store()
        log.begin(at: t0)
        log.end(.manual, at: t0.addingTimeInterval(5))

        let итог = try XCTUnwrap(log.lines(of: 1).last(where: RunRecord.isHeadline))
        XCTAssertTrue(итог.hasPrefix("#1 "), "метка запуска на месте: \(итог)")
        XCTAssertNotNil(RunLogLine.parse(итог), "строку можно разобрать обратно: \(итог)")
        XCTAssertEqual(RunLogLine.parse(итог)?.text, RunLogLine.text(of: итог))
    }

    // MARK: - Коды

    /// Подписи отказов из `BootFailure` переходят в код, а не в «прочее».
    ///
    /// Тест держит связь двух файлов: если подпись переформулируют, коды начнут
    /// схлопываться в `RUN-FAILED`, и это будет видно здесь, а не на телефоне.
    func testEachFailureHeadlineHasItsOwnCode() {
        let cases: [(BootFailure.Kind, RunEventCode)] = [
            (.engineExited(code: 1, signal: nil), .bootExit),
            (.engineExited(code: nil, signal: 9), .bootExit),
            (.imageMissing("/Guest/guest.img"), .bootImageMissing),
            (.imageEmpty("/Guest/guest.img"), .bootImageEmpty),
            (.imageCorrupt("/Guest/guest.img"), .bootImageCorrupt),
            (.dataDiskUnreadable("/Guest/docker-data.img"), .bootDataDisk),
            (.noSpace(freeMB: 10, neededMB: 100), .bootNoSpace),
            (.acceleratorUnavailable("QMP"), .bootAccelerator),
            (.mountFailed("/Guest/guest.img"), .bootMount),
            (.progressTimeout(seconds: 120), .bootTimeout),
            (.tookTooLong(seconds: 900), .bootTooLong),
            (.outOfMemory(peakMB: 1500, guestMB: 1024), .bootAborted),
            (.unknown("что-то"), .failureUnknown)
        ]
        for (kind, expected) in cases {
            let failure = BootFailure(kind: kind)
            XCTAssertEqual(
                RunRecord.code(forHeadline: failure.headline.key),
                expected,
                "сообщение «\(failure.headline.logText)» потеряло свой код"
            )
            XCTAssertEqual(RunRecord.failure(failure).code, expected)
            XCTAssertEqual(
                RunRecord.failure(failure).causeKey,
                failure.headline.key,
                "ключ причины уехал в журнал"
            )
        }
    }

    /// Вердикт, записанный при английском интерфейсе, опознаётся так же: код
    /// читается по началу подписи из каталога, а не по русским словам.
    func testVerdictInAnotherLanguageGivesTheSameCode() {
        let catalog = StringsCatalog.bundled()
        for language in catalog.languages {
            let headline = LocalizedMessage("boot.failure.process.code", .number(1))
                .text(using: catalog, language: language)
            XCTAssertEqual(RunRecord.code(forHeadline: headline), .bootExit,
                           "вердикт на «\(language)» опознан: \(headline)")
            XCTAssertEqual(RunRecord.key(forHeadline: headline), "boot.failure.process.code",
                           "ключ причины найден: \(headline)")
        }
    }

    /// Запуск, упавший при английском интерфейсе, получает свой код, а не
    /// `RUN-FAILED`: раньше вердикт разбирался по русским словам. Подпись
    /// вердикта тоже приходит из каталога (`journal.failure`), а не из кода.
    func testCrashInEnglishJournalKeepsItsCode() throws {
        let catalog = StringsCatalog.bundled()
        for language in catalog.languages {
            let log = store()
            log.begin(at: t0)
            let headline = LocalizedMessage("boot.failure.image.missing", .text("/Guest/guest.img"))
                .text(using: catalog, language: language)
            let verdict = LocalizedMessage("journal.failure", .text(headline))
                .text(using: catalog, language: language)
            log.append(verdict, at: t0)
            log.end(.crashed, at: t0.addingTimeInterval(10))

            let details = try XCTUnwrap(log.lines(of: 1).last(where: RunRecord.isDetailsLine))
            XCTAssertTrue(details.contains("code=BOOT-IMG-MISSING"),
                          "код опознан по подписи на «\(language)»: \(details)")
            XCTAssertTrue(details.contains("key=boot.failure.image.missing"),
                          "ключ причины в журнале: \(details)")
        }
    }

    /// Журнал прежней версии (словами, без `details:`) читается как раньше:
    /// архивы не теряются после перехода на новый формат.
    func testOldJournalFormatIsStillReadable() throws {
        let log = store()
        log.begin(at: t0)
        let legacy = [
            "#1 11:00:00 запуск Docker",
            "#1 11:00:00 итог: Docker упал",
            "#1 11:00:00 подробности: код BOOT-EXIT · источник qemu.log · деталь: код 1"
        ].joined(separator: "\n") + "\n"
        try legacy.write(to: log.fileURL("run-1.log"), atomically: true, encoding: .utf8)

        let lines = log.lines(of: 1)
        let split = RunRecord.split(lines)
        XCTAssertEqual(split.details.count, 1, "старая строка «подробности» узнана: \(split.details)")
        XCTAssertTrue(RunRecord.isHeadline(split.summary[1]), "старый заголовок «итог» узнан: \(split.summary[1])")
        XCTAssertEqual(RunRecord.code(forHeadline: "процесс Docker завершился: код 1"), .bootExit,
                       "старый вердикт даёт свой код")
    }

    /// В машинной строке нет русских подписей: иначе после смены языка она
    /// перестала бы разбираться.
    func testDetailsLineFieldsAreLanguageInvariant() {
        let record = RunRecord(
            code: .bootExit,
            message: .text("journal.end.crashed"),
            causeKey: "boot.failure.process.exited",
            source: "qemu.log",
            detail: .untranslated("exit 1")
        )
        let details = record.detailsLine()
        for field in ["code=BOOT-EXIT", "key=boot.failure.process.exited", "source=qemu.log", "detail=exit 1"] {
            XCTAssertTrue(details.contains(field), "поле «\(field)» на месте: \(details)")
        }
        XCTAssertNil(details.range(of: "[А-Яа-яЁё]", options: .regularExpression),
                     "русских подписей в строке формата нет: \(details)")
    }

    /// Коды уникальны: по строке кода ищут в журнале, дубли сделали бы поиск
    /// бесполезным.
    func testCodesAreUniqueAndStable() {
        let raw = RunEventCode.allCases.map(\.rawValue)
        XCTAssertEqual(Set(raw).count, raw.count, "коды не повторяются: \(raw)")
        XCTAssertEqual(RunEventCode.start.rawValue, "RUN-START", "код в строке не переименовывается")
    }
}
