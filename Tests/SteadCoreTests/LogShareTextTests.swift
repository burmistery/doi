// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Текст журнала для «Поделиться»: шапка со сборкой и устройством, журнал целиком.
final class LogShareTextTests: XCTestCase {
    private let build = BuildInfo(
        version: "0.5",
        build: "214",
        sha: "abc1234",
        date: "2026-12-15",
        branch: "develop"
    )

    func testHeaderNamesBuildModelAndIOS() {
        let header = LogShareText.header(build: build, model: "iPhone15,2", system: "26.1")
        XCTAssertEqual(header, "Stead 0.5 (214) @ abc1234 · iPhone15,2 · iOS 26.1")
        XCTAssertFalse(header.contains("\n"))
    }

    func testLogFollowsHeaderAfterBlankLine() {
        let text = LogShareText.compose(
            log: "#7 10:40:31 гость: загрузка",
            build: build,
            model: "iPhone15,2",
            system: "26.1"
        )
        XCTAssertEqual(
            text,
            "Stead 0.5 (214) @ abc1234 · iPhone15,2 · iOS 26.1\n\n#7 10:40:31 гость: загрузка"
        )
    }

    /// Длинный журнал уходит весь: ни многоточий, ни обрезки по строкам.
    func testLongLogIsNotTruncated() {
        let lines = (0..<2000).map { "#7 10:40:\(String(format: "%02d", $0 % 60)) строка \($0)" }
        let log = lines.joined(separator: "\n")
        let text = LogShareText.compose(log: log, build: build, model: "iPhone15,2", system: "26.1")
        XCTAssertTrue(text.hasSuffix(log))
        XCTAssertEqual(text, "Stead 0.5 (214) @ abc1234 · iPhone15,2 · iOS 26.1\n\n" + log)
        XCTAssertFalse(text.hasSuffix("..."))
    }

    func testEmptyBuildFallsBackToShaOrStead() {
        let withSha = BuildInfo(version: "", build: "", sha: "abc1234", date: "", branch: "")
        XCTAssertEqual(
            LogShareText.header(build: withSha, model: "", system: ""),
            "Stead @ abc1234"
        )
        XCTAssertEqual(
            LogShareText.header(build: .empty, model: "iPhone15,2", system: ""),
            "Stead · iPhone15,2"
        )
    }

    func testEmptyLogGivesHeaderOnly() {
        XCTAssertEqual(
            LogShareText.compose(log: "", build: build, model: "iPhone15,2", system: "26.1"),
            "Stead 0.5 (214) @ abc1234 · iPhone15,2 · iOS 26.1"
        )
    }
}
