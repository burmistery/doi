// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Метки этапов импорта образа в журнале: архив → передача → `docker load` →
/// проверка digest. Одна строка показывает, какой этап съел минуты.
final class ImageImportTimingsTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    func testStagesAreComputedFromMarks() {
        let timings = ImageImportTimings(
            buildStartedAt: start,
            archiveBuiltAt: start.addingTimeInterval(2),
            transferFinishedAt: start.addingTimeInterval(12),
            loadFinishedAt: start.addingTimeInterval(30),
            verifyFinishedAt: start.addingTimeInterval(31.5)
        )

        XCTAssertEqual(
            timings,
            ImageImportTimings(archive: 2, transfer: 10, load: 18, verify: 1.5)
        )
    }

    func testJournalLineNamesAllStages() {
        let timings = ImageImportTimings(
            buildStartedAt: start,
            archiveBuiltAt: start.addingTimeInterval(2),
            transferFinishedAt: start.addingTimeInterval(12),
            loadFinishedAt: start.addingTimeInterval(30),
            verifyFinishedAt: start.addingTimeInterval(31.5)
        )

        let message = timings.journalMessage(reference: "it-tools:latest")
        XCTAssertEqual(message.key, "journal.image.import.timings")
        XCTAssertEqual(
            message.placeholders,
            ["it-tools:latest", "2.0", "10.0", "18.0", "1.5"]
        )
    }

    /// Транспорт не сообщил общий размер — конец передачи не пришёл. Всё время
    /// до конца `docker load` честно записываем в передачу, а не выдумываем
    /// нулевой или случайный `load`.
    func testMissingTransferMarkGoesToTransfer() {
        let timings = ImageImportTimings(
            buildStartedAt: start,
            archiveBuiltAt: start.addingTimeInterval(1),
            transferFinishedAt: nil,
            loadFinishedAt: start.addingTimeInterval(10),
            verifyFinishedAt: start.addingTimeInterval(11)
        )

        XCTAssertEqual(
            timings,
            ImageImportTimings(archive: 1, transfer: 9, load: 0, verify: 1)
        )
    }

    /// Метки пришли не по порядку (часы/потоки) — этапы не становятся
    /// отрицательными.
    func testOutOfOrderMarksDoNotGoNegative() {
        let timings = ImageImportTimings(
            buildStartedAt: start.addingTimeInterval(5),
            archiveBuiltAt: start.addingTimeInterval(4),
            transferFinishedAt: start.addingTimeInterval(3),
            loadFinishedAt: start.addingTimeInterval(2),
            verifyFinishedAt: start.addingTimeInterval(1)
        )

        XCTAssertEqual(
            timings,
            ImageImportTimings(archive: 0, transfer: 0, load: 0, verify: 0)
        )
    }
}
