// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// «Docker по требованию»: не поднимается сам, поднимается под первый контейнер,
/// гаснет после последнего.
///
/// Требование владельца (`t_e9bce67f`): при открытии приложения ВМ не стартует,
/// при первом запуске сверху баннер настройки, запуск — только действием
/// человека, выключение — после того как остановлен последний контейнер, и одна
/// строка состояния на всех вкладках. Здесь проверяются правила, а не экран:
/// прогон на телефоне показывает, что они применены, но не то, что они верны.
final class EngineDemandTests: XCTestCase {
    func testLaunchNeverStartsEngine() {
        // Автозапуска нет ни при какой настройке: и на первом запуске после
        // установки, и когда Docker уже настроен.
        XCTAssertFalse(EngineDemand.autostartOnLaunch)
        XCTAssertEqual(EngineDemand.onLaunch(configured: true), .idle)
        XCTAssertEqual(EngineDemand.onLaunch(configured: false), .setupBanner)
    }

    func testConfiguredDockerStillDoesNotStartOnLaunch() {
        // Второй вход в приложение: баннера нет, но и подъёма нет — статус
        // «Docker не запущен», списки из хранилища iPhone.
        XCTAssertEqual(EngineDemand.onLaunch(configured: true), .idle)
        XCTAssertNotEqual(EngineDemand.onLaunch(configured: true), .setupBanner)
    }

    func testContainerStartPullsEngineUp() {
        // Нажали «Запустить» у контейнера при выключенном Docker — движок
        // поднимается, контейнер стартует после готовности демона.
        XCTAssertEqual(EngineDemand.beforeStart(.stopped), .startNow)
        XCTAssertEqual(EngineDemand.beforeStart(.ready), .reuse)
    }

    func testContainerStartWhileBootingDoesNotStartSecondEngine() {
        // Второй `qemu_init` в том же процессе убивает приложение: пока идёт
        // подъём, второй раз не запускаем, а ждём.
        XCTAssertEqual(EngineDemand.beforeStart(.preparing), .waitForBoot)
        XCTAssertEqual(EngineDemand.beforeStart(.booting), .waitForBoot)
    }

    func testContainerStartWhilePausedResumesGuest() {
        // Приложение было в фоне: гость стоит на паузе, но жив — его снимают с
        // паузы, а не грузят заново.
        XCTAssertEqual(EngineDemand.beforeStart(.paused), .resume)
    }

    func testFailedEngineGetsAnotherChanceOnStart() {
        // Отказ прошлой попытки — не повод отказывать человеку в кнопке.
        XCTAssertEqual(EngineDemand.beforeStart(.failed), .startNow)
    }

    // MARK: - Отсчёт «последний контейнер остановлен»

    func testIdleStopWaitsBeforeShuttingDown() {
        var idle = IdleStop()
        let now = Date()
        idle.arm(at: now, engine: .ready)
        XCTAssertEqual(idle.deadline, now.addingTimeInterval(EngineDemand.idleStopDelay))

        // Сразу после остановки — не гасим: человек может запустить другой
        // контейнер, и перезапуск ВМ стоил бы минуты ожидания.
        XCTAssertFalse(idle.shouldStop(at: now, engine: .ready, runningContainers: 0))
        XCTAssertFalse(idle.shouldStop(
            at: now.addingTimeInterval(EngineDemand.idleStopDelay - 1),
            engine: .ready,
            runningContainers: 0
        ))
        XCTAssertTrue(idle.shouldStop(
            at: now.addingTimeInterval(EngineDemand.idleStopDelay),
            engine: .ready,
            runningContainers: 0
        ))
    }

    func testIdleStopIsCancelledByRunningContainer() {
        var idle = IdleStop()
        let now = Date()
        idle.arm(at: now, engine: .ready)
        idle.cancel()
        XCTAssertNil(idle.deadline)
        XCTAssertFalse(idle.shouldStop(
            at: now.addingTimeInterval(EngineDemand.idleStopDelay * 2),
            engine: .ready,
            runningContainers: 0
        ))
        // Контейнер работает — гасить нечего, даже если отсчёт зачем-то остался.
        idle.arm(at: now, engine: .ready)
        XCTAssertFalse(idle.shouldStop(
            at: now.addingTimeInterval(EngineDemand.idleStopDelay * 2),
            engine: .ready,
            runningContainers: 1
        ))
    }

    func testIdleStopIsNotPostponedByRepeatedUpdates() {
        // Обновление списка идёт раз в 15 с; если бы каждое перезапускало
        // отсчёт, Docker не выключился бы никогда.
        var idle = IdleStop()
        let now = Date()
        idle.arm(at: now, engine: .ready)
        let deadline = idle.deadline
        idle.arm(at: now.addingTimeInterval(30), engine: .ready)
        XCTAssertEqual(idle.deadline, deadline)
    }

    func testIdleStopWithoutEngineIsNotArmed() {
        // Docker выключен (или грузится) — гасить нечего.
        var idle = IdleStop()
        let now = Date()
        idle.arm(at: now, engine: .stopped)
        XCTAssertNil(idle.deadline)
        XCTAssertFalse(idle.shouldStop(at: now.addingTimeInterval(600), engine: .stopped, runningContainers: 0))

        idle.arm(at: now, engine: .booting)
        XCTAssertNil(idle.deadline)
        XCTAssertFalse(idle.shouldStop(at: now.addingTimeInterval(600), engine: .booting, runningContainers: 0))
    }

    // MARK: - Строка состояния на всех вкладках

    func testStatusWordsMatchOwnerWording() {
        XCTAssertEqual(EngineStatus.of(state: .ready).title, "Docker работает")
        XCTAssertEqual(EngineStatus.of(state: .stopped).title, "Docker не запущен")
        XCTAssertEqual(EngineStatus.of(state: .booting, seconds: 12).title, "Запускается… (12 с)")
        XCTAssertEqual(EngineStatus.of(state: .preparing).title, "Запускается…")
        XCTAssertEqual(EngineStatus.of(state: .ready, stoppingEngine: true).title, "Останавливается…")
        XCTAssertEqual(
            EngineStatus.of(state: .failed, failure: "нет места").title,
            "Ошибка: нет места"
        )
    }

    func testReadyWithoutDaemonAnswerIsAnError() {
        // Индикатор отражает ответ демона, а не намерение интерфейса: «готово»
        // без ответа на запрос — это отказ, и он называется.
        let status = EngineStatus.of(state: .ready, daemonAnswers: false)
        XCTAssertEqual(status, .failed(reason: "Docker не отвечает"))
        XCTAssertFalse(status.isRunning)
    }

    func testFailedWithoutReasonStillExplains() {
        // Причина не названа — строка всё равно говорит, что случилось.
        let status = EngineStatus.of(state: .failed)
        XCTAssertEqual(status.failureReason, "Docker не запустился")
        XCTAssertTrue(status.title.hasPrefix("Ошибка: "))
    }

    func testStartButtonOnlyWhenEngineOff() {
        XCTAssertTrue(EngineStatus.of(state: .stopped).offersStart)
        for status: EngineStatus in [
            .running,
            .starting(seconds: 3),
            .stopping,
            .failed(reason: "отказ"),
            .paused
        ] {
            XCTAssertFalse(status.offersStart, "\(status) не предлагает запуск")
        }
    }

    func testOnlyRunningCountsAsWorking() {
        XCTAssertTrue(EngineStatus.of(state: .ready).isRunning)
        for state in [EngineState.stopped, .preparing, .booting, .paused, .failed] {
            XCTAssertFalse(
                EngineStatus.of(state: state).isRunning,
                "\(state.rawValue) — не «Docker работает»"
            )
        }
    }
}
