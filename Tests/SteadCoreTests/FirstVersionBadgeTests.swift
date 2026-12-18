// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

final class FirstVersionBadgeTests: XCTestCase {
    private func calendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        return calendar().date(from: components)!
    }

    func testEmptyOrInvalidWindowEndFailsClosed() {
        let windowEnds = ["", "   ", "2027-13-01", "2026-02-30", "not-a-date", "2027-01", "2027-01-31x"]
        for raw in windowEnds {
            XCTAssertNil(FirstVersionBadge.windowEndDate(raw, calendar: calendar()), raw)
            XCTAssertFalse(
                FirstVersionBadge.shouldMark(now: date(2026, 12, 20), windowEndRaw: raw, calendar: calendar()),
                "пустая/неверная константа должна закрывать окно: \(raw)"
            )
        }
    }

    func testWindowOpenInsideInclusiveRange() {
        let raw = "2027-01-31"
        XCTAssertEqual(
            FirstVersionBadge.windowEndDate(raw, calendar: calendar()),
            calendar().startOfDay(for: date(2027, 1, 31))
        )
        XCTAssertTrue(FirstVersionBadge.shouldMark(now: date(2026, 12, 20), windowEndRaw: raw, calendar: calendar()))
        XCTAssertTrue(FirstVersionBadge.shouldMark(now: date(2027, 1, 31, hour: 23), windowEndRaw: raw, calendar: calendar()))
        XCTAssertFalse(FirstVersionBadge.shouldMark(now: date(2027, 2, 1, hour: 0), windowEndRaw: raw, calendar: calendar()))
        XCTAssertFalse(FirstVersionBadge.shouldMark(now: date(2026, 12, 20), windowEndRaw: raw, alreadyMarked: true, calendar: calendar()))
    }

    func testAlreadyMarkedNeverRecomputed() {
        // Отметка остаётся навсегда: даже после конца окна shouldMark не ставит новую.
        XCTAssertFalse(
            FirstVersionBadge.shouldMark(now: date(2030, 1, 1), windowEndRaw: "2027-01-31", calendar: calendar())
        )
        XCTAssertFalse(
            FirstVersionBadge.shouldMark(now: date(2026, 12, 20), windowEndRaw: "2027-01-31", alreadyMarked: true, calendar: calendar())
        )
    }
}
