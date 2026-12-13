// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Поведение экрана «Логи»: где он открывается и как следит за концом.
final class LogTailTests: XCTestCase {
    func testOpensOnLastLineWhenLayoutIsUnknown() {
        XCTAssertTrue(LogTail.shouldFollow(distanceFromBottom: nil),
                      "первый кадр: экран открывается на последней строке")
    }

    func testFollowsWhenUserIsAtTheBottom() {
        XCTAssertTrue(LogTail.shouldFollow(distanceFromBottom: 0))
        XCTAssertTrue(LogTail.shouldFollow(distanceFromBottom: LogTail.followThreshold))
    }

    func testDoesNotJumpWhileUserReadsAbove() {
        XCTAssertFalse(LogTail.shouldFollow(distanceFromBottom: 120),
                       "прокрутка вверх не дёргается, когда приходят новые строки")
        XCTAssertFalse(LogTail.shouldFollow(distanceFromBottom: 4000))
    }
}

/// Фильтры «только ошибки» и поиск по подстроке.
final class LogFilterTests: XCTestCase {
    private let lines = [
        "#3 10:40:00 движок: запуск…",
        "#3 10:40:02 гость: OpenRC starting",
        "#3 10:40:30 dockerd: error starting containerd",
        "#3 10:40:31 docker: не отвечает",
        "#3 10:40:40 шаг запуска завершён"
    ]

    func testEmptyFilterKeepsEverything() {
        XCTAssertEqual(LogFilter().apply(to: lines), lines)
    }

    func testOnlyErrorsKeepsErrorLines() {
        let errors = LogFilter(onlyErrors: true).apply(to: lines)
        XCTAssertEqual(errors.count, 2)
        XCTAssertTrue(errors[0].contains("containerd"))
        XCTAssertTrue(errors[1].contains("не отвечает"))
    }

    func testQueryIsCaseInsensitiveSubstring() {
        XCTAssertEqual(LogFilter(query: "DOCKERD").apply(to: lines).count, 1)
        XCTAssertEqual(LogFilter(query: "  запуск  ").apply(to: lines).count, 2)
    }

    func testQueryAndErrorsCombine() {
        // Совпадают две строки: «dockerd: error starting containerd» и
        // «docker: не отвечает» — обе содержат и запрос, и слово ошибки.
        XCTAssertEqual(LogFilter(query: "docker", onlyErrors: true).apply(to: lines).count, 2)
    }

    func testRunNumberIsNotSearchable() {
        // Иначе поиск «3» совпадал бы с каждой строкой третьего запуска.
        let filter = LogFilter(query: "#3")
        XCTAssertTrue(filter.apply(to: lines).isEmpty, "метка строки не участвует в поиске")
    }

    func testErrorWordsAreRecognised() {
        XCTAssertTrue(LogFilter.isError("#1 10:00:00 qemu: fatal: cannot open disk"))
        XCTAssertTrue(LogFilter.isError("#1 10:00:00 движок: не остановился — таймаут"))
        XCTAssertFalse(LogFilter.isError("#1 10:00:00 docker: 1.57"))
        XCTAssertFalse(LogFilter.isError("#1 10:00:00 среда: готова за 128.4 с"))
    }
}
