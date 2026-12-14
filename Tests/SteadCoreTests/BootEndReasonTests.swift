// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Итог запуска: «упал» или «не поднялся».
///
/// Загрузка #118 (14.12): загрузка стояла на `containerd [ok]`, движок был жив, а
/// итог в журнале — «Docker упал». Человек шёл искать падение и не находил его,
/// потому что падения не было: запуск не доехал до готовности. Правило, которое
/// здесь закреплено: слова «Docker упал» — только про завершившийся процесс.
final class BootEndReasonTests: XCTestCase {
    private var catalog: StringsCatalog { StringsCatalog.bundled() }

    private var notReadyKinds: [BootFailure.Kind] {
        [
            .imageMissing("/Guest/guest.img"),
            .imageEmpty("/Guest/guest.img"),
            .imageCorrupt("/Guest/guest.img"),
            .dataDiskUnreadable("/Guest/docker-data.img"),
            .noSpace(freeMB: 120, neededMB: 2_800),
            .acceleratorUnavailable("QMP не ответил"),
            .mountFailed("/Guest/guest.img"),
            .progressTimeout(seconds: 180),
            .tookTooLong(seconds: 480),
            .outOfMemory(peakMB: 1500, guestMB: 1024),
            .unknown("—"),
        ]
    }

    func testOnlyExitedProcessIsCrash() {
        XCTAssertEqual(
            BootFailure(kind: .engineExited(code: 1, signal: nil)).endReason,
            .crashed,
            "процесс завершился — это падение"
        )
        XCTAssertEqual(
            BootFailure(kind: .engineExited(code: nil, signal: 9)).endReason,
            .crashed,
            "сигнал — тоже падение"
        )
        for kind in notReadyKinds {
            XCTAssertEqual(
                BootFailure(kind: kind).endReason,
                .notReady,
                "незавершённый подъём (\(kind)) — не падение"
            )
        }
    }

    func testWordsMatchTheEndReason() {
        XCTAssertEqual(RunEndReason.notReady.label.key, "journal.end.notready")
        XCTAssertEqual(RunEndReason.crashed.label.key, "journal.end.crashed")
        // «Упал» не должно всплыть в словах о незавершённом подъёме ни на одном
        // языке: именно это и рождало ложную причину в журнале.
        for language in catalog.languages {
            let notReady = catalog.translation("journal.end.notready", language: language) ?? ""
            XCTAssertFalse(notReady.isEmpty, "нет перевода \(language)")
            XCTAssertFalse(
                notReady.lowercased().contains(language == "ru" ? "упал" : "crash"),
                "«\(notReady)» называет падением то, что им не было"
            )
        }
    }

    func testRunRecordUsesEndReasonWords() {
        let timeout = RunRecord.failure(BootFailure(kind: .tookTooLong(seconds: 480)))
        XCTAssertEqual(timeout.message.key, "journal.end.notready", "сторож сдался — «не поднялся»")
        XCTAssertEqual(timeout.code, .bootTooLong)

        let exited = RunRecord.failure(BootFailure(kind: .engineExited(code: 2, signal: nil)))
        XCTAssertEqual(exited.message.key, "journal.end.crashed", "процесс вышел — «упал»")
        XCTAssertEqual(exited.code, .bootExit)
    }

    func testJournalEntryKeepsTheNewEndReason() throws {
        // Запись журнала переживает перезапуск приложения: неизвестная причина не
        // должна читаться как «упал» по умолчанию.
        let encoded = try JSONEncoder().encode([RunEndReason.notReady, .crashed])
        let decoded = try JSONDecoder().decode([RunEndReason].self, from: encoded)
        XCTAssertEqual(decoded, [.notReady, .crashed])
        XCTAssertEqual(RunEventCode.bootTooLong.rawValue, "BOOT-TOO-LONG")
    }
}
