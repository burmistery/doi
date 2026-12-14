// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Значения переменных среды не должны попадать в журнал запросов: там их
/// читают при разборе проблем, и пароли оттуда утекают в чужие глаза.
final class LogMaskingTests: XCTestCase {
    /// Чем приложение заменяет значение переменной среды: маркер приходит из
    /// каталога (`L("log.masked")`) — ядро слова не выбирает.
    private let marker = StringsCatalog.bundled().text("log.masked", language: StringsCatalog.sourceLanguage)

    func testEnvironmentValueIsMasked() {
        let body = #"{"Image":"nginx:alpine","Env":["STEAD_PROBE=probe123"]}"#
        let masked = LogMasking.maskEnvironment(in: body, marker: marker)

        XCTAssertFalse(masked.contains("probe123"), "значение переменной осталось в теле")
        XCTAssertTrue(masked.contains(#""Env":["STEAD_PROBE=<скрыто>"]"#), masked)
        XCTAssertTrue(masked.contains(#""Image":"nginx:alpine""#), "остальное тело должно остаться как было")
    }

    func testEveryValueIsMaskedAndNamesStay() {
        let body = #"{"Env":["DB_PASSWORD=hunter2","DATABASE_URL=postgres://u:p@db/app","EMPTY="]}"#
        let masked = LogMasking.maskEnvironment(in: body, marker: marker)

        XCTAssertFalse(masked.contains("hunter2"))
        XCTAssertFalse(masked.contains("postgres://u:p@db/app"))
        XCTAssertTrue(masked.contains("DB_PASSWORD=<скрыто>"))
        XCTAssertTrue(masked.contains("DATABASE_URL=<скрыто>"))
        XCTAssertTrue(masked.contains("EMPTY=<скрыто>"))
    }

    func testBodyWithoutEnvironmentIsUntouched() {
        let body = #"{"Image":"alpine","Cmd":["sh","-c","echo [ok]"]}"#
        XCTAssertEqual(LogMasking.maskEnvironment(in: body, marker: marker), body)
    }

    func testInspectedContainerAnswerIsMasked() {
        // Так выглядит ответ `/containers/{id}/json`: Env приходит в Config.
        let body = #"{"Config":{"Image":"nginx","Env":["TOKEN=abc123"]},"Name":"/stead-nginx"}"#
        let masked = LogMasking.maskEnvironment(in: body, marker: marker)
        XCTAssertFalse(masked.contains("abc123"))
        XCTAssertTrue(masked.contains(#""Env":["TOKEN=<скрыто>"]"#))
    }

    func testTruncatedBodyDoesNotLeakHalfOfValue() {
        // Тело режется по длине: незакрытый литерал тоже должен быть скрыт.
        let body = #"{"Env":["SECRET=hunter"#
        let masked = LogMasking.maskEnvironment(in: body, marker: marker)
        XCTAssertFalse(masked.contains("hunter"))
    }

    func testValueWithEscapedQuoteIsMasked() {
        let body = #"{"Env":["PASS=a\"b"]}"#
        let masked = LogMasking.maskEnvironment(in: body, marker: marker)
        XCTAssertFalse(masked.contains("a\\\"b"))
        XCTAssertTrue(masked.contains("PASS=<скрыто>"))
    }
}
