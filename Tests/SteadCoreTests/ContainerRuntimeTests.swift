// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Честное состояние контейнера в настройках.
///
/// Владелец видел «запущен» у остановленного контейнера и не мог править его
/// настройки: приложение отвечало на вопрос «есть ли у сервиса контейнер».
final class ContainerRuntimeTests: XCTestCase {
    func testRunningContainerIsRunning() {
        XCTAssertEqual(
            ContainerRuntime.state(engineReady: true, containerExists: true, containerIsRunning: true),
            .running
        )
    }

    func testStoppedContainerIsStopped() {
        XCTAssertEqual(
            ContainerRuntime.state(engineReady: true, containerExists: true, containerIsRunning: false),
            .stopped
        )
    }

    /// Контейнера ещё нет (сервис только создан) — он остановлен, а не «неизвестно».
    func testServiceWithoutContainerIsStopped() {
        XCTAssertEqual(
            ContainerRuntime.state(engineReady: true, containerExists: false, containerIsRunning: false),
            .stopped
        )
    }

    func testEngineNotReadyIsUnknown() {
        XCTAssertEqual(
            ContainerRuntime.state(engineReady: false, containerExists: false, containerIsRunning: false),
            .unknown
        )
        XCTAssertEqual(
            ContainerRuntime.state(engineReady: false, containerExists: true, containerIsRunning: true),
            .unknown
        )
    }

    func testTitlesAreCatalogKeysNotWords() {
        // Ядро отдаёт ключ: слово выбирает приложение по языку.
        XCTAssertEqual(ContainerRuntimeState.running.title, .text("state.running.word"))
        XCTAssertEqual(ContainerRuntimeState.stopped.title, .text("state.not.running.word"))
        XCTAssertEqual(ContainerRuntimeState.unknown.title, .text("state.unknown.word"))
    }

    /// Править можно всё, кроме запущенного: настройки остановленного
    /// сохраняются и применятся при запуске.
    func testOnlyRunningContainerForbidsEditing() {
        XCTAssertFalse(ContainerRuntimeState.running.allowsSettingsEdit)
        XCTAssertTrue(ContainerRuntimeState.stopped.allowsSettingsEdit)
        XCTAssertTrue(ContainerRuntimeState.unknown.allowsSettingsEdit)
    }
}
