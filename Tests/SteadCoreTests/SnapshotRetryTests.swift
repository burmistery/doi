// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Повтор съёмки состояния — правило, а не настроение: один автоматический
/// повтор там, где он имеет шанс (оборванная запись), и никогда там, где он
/// только съест фоновое время (нет места, движок не умеет).
final class SnapshotRetryTests: XCTestCase {
    func testInterruptedWriteIsRetriedOnce() {
        XCTAssertTrue(
            SnapshotRetry.shouldRetry(
                .writeFailed,
                alreadyRetried: false,
                remainingBackgroundSeconds: 120,
                attemptSeconds: 6
            )
        )
        XCTAssertFalse(
            SnapshotRetry.shouldRetry(
                .writeFailed,
                alreadyRetried: true,
                remainingBackgroundSeconds: 120,
                attemptSeconds: 6
            ),
            "повтор ровно один: иначе фоновое время уходит на цикл отказов"
        )
    }

    func testFinalCausesAreNotRetried() {
        for failure in [SnapshotSaveFailure.noSpace, .needsQcow2, .engineGone, .engineRefused] {
            XCTAssertFalse(
                SnapshotRetry.shouldRetry(
                    failure,
                    alreadyRetried: false,
                    remainingBackgroundSeconds: 120,
                    attemptSeconds: 1
                ),
                "\(failure.rawValue) повтором не лечится"
            )
        }
    }

    func testRetryNeedsEnoughBackgroundTime() {
        XCTAssertFalse(
            SnapshotRetry.shouldRetry(
                .writeFailed,
                alreadyRetried: false,
                remainingBackgroundSeconds: 20,
                attemptSeconds: 22
            ),
            "20 с меньше одной съёмки — повтор только оставит `.part`"
        )
        XCTAssertTrue(
            SnapshotRetry.shouldRetry(
                .writeFailed,
                alreadyRetried: false,
                remainingBackgroundSeconds: SnapshotRetry.minimumBackgroundSeconds,
                attemptSeconds: 22
            )
        )
    }

    /// Фонового времени нет вовсе (не iOS, тесты): решает длительность попытки.
    func testWithoutBackgroundClockQuickFailureIsRetried() {
        XCTAssertTrue(
            SnapshotRetry.shouldRetry(
                .writeFailed,
                alreadyRetried: false,
                remainingBackgroundSeconds: nil,
                attemptSeconds: 2
            )
        )
        XCTAssertFalse(
            SnapshotRetry.shouldRetry(
                .writeFailed,
                alreadyRetried: false,
                remainingBackgroundSeconds: nil,
                attemptSeconds: 24
            )
        )
    }

    /// Бюджет повтора обязан покрывать предел одной съёмки из движка (25 с,
    /// `STEAD_SNAPSHOT_TIMEOUT_MS` в `App/Sources/QEMUShim/shim.c`) с запасом.
    func testMinimumCoversOneEngineBudget() {
        XCTAssertGreaterThanOrEqual(SnapshotRetry.minimumBackgroundSeconds, 25 + 5)
    }
}
