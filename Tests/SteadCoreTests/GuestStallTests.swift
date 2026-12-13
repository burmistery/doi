// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// `soft lockup` в госте — дефект, который обязан быть назван в журнале.
///
/// Строки — из запуска #110 (14.12), как их напечатало ядро гостя:
///
/// ```
/// 01:30:37 watchdog: BUG: soft lockup - CPU#1 stuck for 81s! [containerd]
/// 01:30:37 watchdog: BUG: soft lockup - CPU#0 stuck for 81s! [containerd]
/// ```
final class GuestStallTests: XCTestCase {
    func testParsesKernelSoftLockupLine() {
        let line = "[ 4123.456789] watchdog: BUG: soft lockup - CPU#1 stuck for 81s! [containerd:412]"
        let stall = GuestStall.stall(in: line)
        XCTAssertNotNil(stall)
        XCTAssertEqual(stall?.cpu, 1)
        XCTAssertEqual(stall?.seconds, 81)
        XCTAssertEqual(stall?.process, "containerd", "«кто стоял» — часть причины")
        XCTAssertEqual(stall?.line, line)
    }

    func testParsesLineWithoutThreadSuffix() {
        let line = "watchdog: BUG: soft lockup - CPU#0 stuck for 81s! [containerd]"
        let stall = GuestStall.stall(in: line)
        XCTAssertEqual(stall?.cpu, 0)
        XCTAssertEqual(stall?.seconds, 81)
        XCTAssertEqual(stall?.process, "containerd")
    }

    func testParsesRCUStall() {
        let stall = GuestStall.stall(in: "rcu: INFO: rcu_preempt self-detected stall on CPU")
        XCTAssertNotNil(stall, "застой RCU — то же самое: ядро не получало процессор")
    }

    func testIgnoresOrdinaryGuestLines() {
        for line in [
            "stead-status: docker 29.10.2, containers 3",
            "random: crng init done",
            "[ OK ] Starting Networking",
            ""
        ] {
            XCTAssertNil(GuestStall.stall(in: line), "обычная строка консоли — не застой: \(line)")
        }
    }

    func testLastStallWins() {
        let lines = [
            "watchdog: BUG: soft lockup - CPU#1 stuck for 81s! [containerd]",
            "[ OK ] Starting Networking",
            "watchdog: BUG: soft lockup - CPU#0 stuck for 22s! [dockerd]"
        ]
        let stall = GuestStall.last(in: lines)
        XCTAssertEqual(stall?.cpu, 0)
        XCTAssertEqual(stall?.seconds, 22)
        XCTAssertEqual(stall?.process, "dockerd")
    }

    func testJournalLineNamesWhatStoodAndHowLong() {
        let stall = GuestStall.stall(
            in: "watchdog: BUG: soft lockup - CPU#1 stuck for 81s! [containerd]"
        )
        let line = stall?.journalLine ?? ""
        XCTAssertTrue(line.contains("soft lockup"), line)
        XCTAssertTrue(line.contains("CPU#1"), line)
        XCTAssertTrue(line.contains("81 с"), line)
        XCTAssertTrue(line.contains("[containerd]"), line)
        XCTAssertTrue(line.contains("не получало процессор"), "причина словами, а не «тормоза»: \(line)")
    }
}
