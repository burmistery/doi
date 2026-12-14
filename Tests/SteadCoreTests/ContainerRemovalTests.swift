// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Дефект 2 (`t_f41db789`): удаление контейнера идемпотентно, причина называется
/// словами, а загрузка, которая шла ради удалённого контейнера, отменяется (но
/// только если образ не нужен больше никому).
final class ContainerRemovalTests: XCTestCase {
    private func dockerError(_ status: Int, _ message: String) -> DockerClientError {
        .unexpectedStatus(code: status, message: message)
    }

    /// Успешный ответ демона — это отсутствие ошибки: проверяем только разбор
    /// ошибок, поэтому первый кейс — «контейнера уже нет», а не «204».

    /// Повторное нажатие «удалить» на уже удалённом контейнере — успех.
    /// Раньше 404 красил кнопку в красное, и человек жал второй раз.
    func testSecondDeleteIsSuccess() {
        XCTAssertEqual(
            ContainerRemovalRules.outcome(for: dockerError(404, #"{"message":"No such container: abc"}"#)),
            .alreadyGone
        )
        XCTAssertTrue(
            ContainerRemovalRules.outcome(for: dockerError(404, "no such id: abc")).isSuccess
        )
    }

    func testRemovalInProgressIsNotReportedAsGone() {
        let outcome = ContainerRemovalRules.outcome(
            for: dockerError(409, #"{"message":"removal of container abc is already in progress"}"#)
        )
        guard case .failed(let reason) = outcome else {
            return XCTFail("удаление ещё идёт — это не успех, пришло: \(outcome)")
        }
        XCTAssertEqual(reason, .text("container.removal.in.progress"))
    }

    /// Причина — словами. Никаких `NSURLErrorDomain Code=-1001`.
    func testUnreachableEnvironmentIsExplained() {
        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        let outcome = ContainerRemovalRules.outcome(for: timeout)
        guard case .failed(let reason) = outcome else {
            return XCTFail("таймаут — не успех, пришло: \(outcome)")
        }
        XCTAssertEqual(reason, .text("container.removal.no.answer"))
        XCTAssertFalse(outcome.isSuccess)
    }

    /// Отказ движка, который не про «уже удалён», не считается успехом: иначе
    /// карточка исчезала бы, а контейнер оставался жить.
    func testEngineFailureIsNotMistakenForGone() {
        let outcome = ContainerRemovalRules.outcome(
            for: dockerError(500, #"{"message":"driver failed programming external connectivity"}"#)
        )
        XCTAssertFalse(outcome.isSuccess)
    }

    /// Загрузка ради удалённого контейнера отменяется, если образ больше никому
    /// не нужен.
    func testDownloadIsCancelledWhenNobodyElseNeedsImage() {
        XCTAssertTrue(
            ContainerRemovalRules.shouldCancelDownload(
                reference: "nginx:alpine",
                remaining: ["redis:7"],
                wasManual: false
            )
        )
        XCTAssertTrue(
            ContainerRemovalRules.shouldCancelDownload(
                reference: "nginx:alpine",
                remaining: [],
                wasManual: false
            )
        )
    }

    /// …и остаётся, если образ нужен другим контейнерам или качался кнопкой.
    func testDownloadContinuesWhileImageIsStillNeeded() {
        XCTAssertFalse(
            ContainerRemovalRules.shouldCancelDownload(
                reference: "nginx:alpine",
                remaining: ["nginx:alpine", "redis:7"],
                wasManual: false
            )
        )
        XCTAssertFalse(
            ContainerRemovalRules.shouldCancelDownload(
                reference: "nginx:alpine",
                remaining: [],
                wasManual: true
            )
        )
    }
}
