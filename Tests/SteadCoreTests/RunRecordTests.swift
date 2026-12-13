// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Итог запуска в журнале: причина с машинным кодом и уликой.
///
/// Проверяем ровно то, по чему принимают решение: по строке журнала видно, из-за
/// чего запуск закончился, и код можно искать, а не угадывать по формулировке.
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

    // MARK: - Начало и конец запуска

    func testStartLineCarriesCode() {
        let log = store()
        log.begin(at: t0, note: "перезапуск Docker")

        let first = log.lines(of: 1).first ?? ""
        XCTAssertTrue(first.contains("перезапуск Docker"), "причина запуска сохранена: \(first)")
        XCTAssertTrue(first.contains("код RUN-START"), "у старта есть код: \(first)")
    }

    func testManualStopWritesCodeLine() throws {
        let log = store()
        log.begin(at: t0)
        log.end(.manual, at: t0.addingTimeInterval(42))

        let lines = log.lines(of: 1)
        let итог = try XCTUnwrap(lines.last)
        XCTAssertTrue(итог.contains("код RUN-STOP-MANUAL"), "остановка названа кодом: \(итог)")
        XCTAssertTrue(итог.contains("остановлен вручную"), "и словами тоже: \(итог)")
    }

    func testReplacedRunIsClosedWithItsOwnCode() {
        let log = store()
        log.begin(at: t0)
        log.append("шаг", at: t0)
        _ = log.begin(at: t0.addingTimeInterval(30))

        let text = log.lines(of: 1).joined(separator: "\n")
        XCTAssertTrue(text.contains("код RUN-STOP-REPLACED"), "причина замены записана в прошлый запуск: \(text)")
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
        let итог = try XCTUnwrap(lines.last)
        XCTAssertTrue(итог.contains("код BOOT-EXIT"), "код отказа — выход движка: \(итог)")
        XCTAssertTrue(итог.contains("код 1"), "сам код выхода сохранён: \(итог)")
        XCTAssertEqual(log.run(id: 1)?.end, .crashed)
    }

    /// Если вердикта нет, улика — в логе движка: файл назван, файл журнала тоже.
    func testCrashTakesEvidenceFromEngineLog() throws {
        let log = store()
        log.begin(at: t0)
        log.append("qemu: Could not open '/Guest/guest.img': No such file or directory", at: t0)
        log.end(.crashed, at: t0.addingTimeInterval(10))

        let итог = try XCTUnwrap(log.lines(of: 1).last)
        XCTAssertTrue(итог.contains("код BOOT-IMG-MISSING"), "опознан отсутствующий образ: \(итог)")
        XCTAssertTrue(итог.contains("источник qemu.log"), "видно, где улика: \(итог)")
        XCTAssertTrue(итог.contains("guest.img"), "видно, на каком файле споткнулись: \(итог)")
    }

    /// Отказ без улик не молчит: запись всё равно есть, с честным «причина
    /// не опознана».
    func testCrashWithoutEvidenceStillHasCode() throws {
        let log = store()
        log.begin(at: t0)
        log.end(.crashed, at: t0.addingTimeInterval(10))

        let итог = try XCTUnwrap(log.lines(of: 1).last)
        XCTAssertTrue(итог.contains("код RUN-FAILED"), "честный код «не опознана»: \(итог)")
        XCTAssertTrue(итог.contains("Docker не запустился"), "и словами тоже: \(итог)")
    }

    /// Итог — обычная строка журнала: номер запуска и время на месте, потому
    /// что скопированный кусок читают вне приложения.
    func testRecordLineLooksLikeJournalLine() throws {
        let log = store()
        log.begin(at: t0)
        log.end(.manual, at: t0.addingTimeInterval(5))

        let итог = try XCTUnwrap(log.lines(of: 1).last)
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
            (.unknown("что-то"), .failureUnknown)
        ]
        for (kind, expected) in cases {
            let failure = BootFailure(kind: kind)
            XCTAssertEqual(
                RunRecord.code(forHeadline: failure.headline),
                expected,
                "подпись «\(failure.headline)» потеряла свой код"
            )
            XCTAssertEqual(RunRecord.failure(failure).code, expected)
        }
    }

    /// Коды уникальны: по строке кода ищут в журнале, дубли сделали бы поиск
    /// бесполезным.
    func testCodesAreUniqueAndStable() {
        let raw = RunEventCode.allCases.map(\.rawValue)
        XCTAssertEqual(Set(raw).count, raw.count, "коды не повторяются: \(raw)")
        XCTAssertEqual(RunEventCode.start.rawValue, "RUN-START", "код в строке не переименовывается")
    }
}
