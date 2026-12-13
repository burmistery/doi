// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Когда снимать состояние можно, а когда нет.
///
/// Проверка появилась после прогона #100 (13.12): приложение ушло в фон во
/// время загрузки, пауза перевела состояние в `.paused`, снимок снялся — и
/// следующий запуск восстанавливал недогруженный Docker, вися в ожидании
/// демона. Поэтому правило смотрит не на флаг состояния, а на факты: ответил
/// ли демон и читается ли список контейнеров.
final class SnapshotCaptureTests: XCTestCase {
    func testReadyEngineWithAnsweringDockerMayBeCaptured() {
        XCTAssertNil(
            SnapshotCaptureGate.refusal(
                for: .ready(dockerAnswers: true, containersReadable: true)
            )
        )
    }

    /// Тот самый случай из журнала владельца: «готово» по флагу, а демон ещё
    /// не ответил. Снимок запрещён.
    func testReadyEngineWithoutDockerAnswerIsRefused() {
        let refusal = SnapshotCaptureGate.refusal(
            for: .ready(dockerAnswers: false, containersReadable: false)
        )
        XCTAssertEqual(refusal?.code, "docker-not-answering")
        XCTAssertTrue(refusal?.reason.contains("/version") == true)
    }

    func testReadyEngineWithUnreadableContainerListIsRefused() {
        let refusal = SnapshotCaptureGate.refusal(
            for: .ready(dockerAnswers: true, containersReadable: false)
        )
        XCTAssertEqual(refusal?.code, "containers-unreadable")
    }

    /// Пауза посреди загрузки — не готовность: демон ни разу не отвечал.
    func testPauseDuringBootIsNotAReadyState() {
        let refusal = SnapshotCaptureGate.refusal(for: .paused(wasReady: false))
        XCTAssertEqual(refusal?.code, "engine-not-ready")
        XCTAssertTrue(refusal?.reason.contains("посреди загрузки") == true)
    }

    /// Гость на паузе после готовности: спросить демона нельзя (VCPU стоят),
    /// но состояние целое — снимать можно.
    func testPauseAfterReadinessMayBeCaptured() {
        XCTAssertNil(SnapshotCaptureGate.refusal(for: .paused(wasReady: true)))
    }

    func testBootingEngineIsNeverCaptured() {
        for state in ["preparing", "booting", "failed", "stopped"] {
            let refusal = SnapshotCaptureGate.refusal(for: .notReady(state: state))
            XCTAssertEqual(refusal?.code, "engine-not-ready", state)
            XCTAssertTrue(refusal?.reason.contains(state) == true, state)
        }
    }
}
