// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Готовность среды — единственный источник: ответ демона.
///
/// Дефект запуска #110 (14.12): в 01:23:49 демон ответил (`docker: 29.10.2`), а
/// в 01:29:02 снимок был пропущен с причиной «Docker не готов (booting)» —
/// состояние понизили намерением на возврате из фона, ни разу не спросив
/// демона. Эти тесты фиксируют правило: понижать состояние можно только после
/// пробы, на которую демон не ответил.
final class EngineReadinessTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_797_200_000)

    func testAnswerMakesEnvironmentReady() {
        var readiness = DaemonReadiness()
        XCTAssertFalse(readiness.everAnswered)
        XCTAssertTrue(readiness.allowsBooting, "до первого ответа «загрузка» — правда")

        readiness.answered(version: "29.10.2", at: start)
        XCTAssertTrue(readiness.isConfirmed)
        XCTAssertEqual(readiness.version, "29.10.2")
        XCTAssertFalse(readiness.allowsBooting, "ответ демона — запрет на «загрузку»")
    }

    func testConfirmedReadinessSurvivesSixMinutesOfSilence() {
        // Ровно дефект: ответ был, прошло шесть минут, никто демона не спрашивал.
        // Отсутствие новых проб — не повод объявлять загрузку.
        var readiness = DaemonReadiness()
        readiness.answered(version: "29.10.2", at: start)
        let sixMinutesLater = start.addingTimeInterval(361)
        XCTAssertFalse(readiness.allowsBooting)
        XCTAssertEqual(readiness.confirmedAge(at: sixMinutesLater), 361)
    }

    func testFailedProbeAllowsBooting() {
        var readiness = DaemonReadiness()
        readiness.answered(version: "29.10.2", at: start)
        readiness.refused(at: start.addingTimeInterval(10))
        XCTAssertTrue(readiness.allowsBooting, "проба не получила ответа — понижать можно")
        XCTAssertFalse(readiness.isConfirmed)
        XCTAssertEqual(readiness.version, "29.10.2", "что отвечал демон — не забываем")
    }

    func testNextAnswerRestoresConfirmation() {
        var readiness = DaemonReadiness()
        readiness.answered(version: "29.10.2", at: start)
        readiness.refused(at: start.addingTimeInterval(5))
        readiness.answered(version: "29.10.2", at: start.addingTimeInterval(6))
        XCTAssertTrue(readiness.isConfirmed, "ответ после отказа снова подтверждает готовность")
        XCTAssertFalse(readiness.allowsBooting)
    }

    func testForgettingEngineDropsEveryFact() {
        // Движок пересоздан: ответы прежнего к нему не относятся.
        var readiness = DaemonReadiness()
        readiness.answered(version: "29.10.2", at: start)
        readiness.forget()
        XCTAssertFalse(readiness.everAnswered)
        XCTAssertNil(readiness.version)
        XCTAssertTrue(readiness.allowsBooting)
        XCTAssertNil(readiness.confirmedAge(at: start))
    }

    func testRefusalWithoutAnswerKeepsNotReady() {
        // Демон не отвечал ни разу: это и есть загрузка, а не «нет ответа».
        var readiness = DaemonReadiness()
        readiness.refused(at: start)
        XCTAssertFalse(readiness.everAnswered)
        XCTAssertTrue(readiness.allowsBooting)
    }
}
