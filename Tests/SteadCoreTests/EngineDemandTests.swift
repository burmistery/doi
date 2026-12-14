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

    func testIdleStopCountsDownToShutdown() {
        // В окне «Состояние» человек видит «остановлю через N с»: N считается от
        // того же срока, по которому сработает таймер, а не от обновления списка.
        var idle = IdleStop()
        let now = Date()
        idle.arm(at: now, engine: .ready)
        XCTAssertEqual(idle.remaining(at: now), 60)
        XCTAssertEqual(idle.remaining(at: now.addingTimeInterval(30)), 30)
        // Доли секунды округляются вверх: «через 0 с» не показывается, пока
        // выключение действительно не началось.
        XCTAssertEqual(idle.remaining(at: now.addingTimeInterval(59.5)), 1)
        XCTAssertEqual(idle.remaining(at: now.addingTimeInterval(60)), 0)
        // Отсчёт снят — показывать нечего.
        idle.cancel()
        XCTAssertNil(idle.remaining(at: now))
    }

    func testIdleStopCountdownWithoutEngine() {
        // Docker не работает: окна простоя нет, и «остановлю через N с» врало бы.
        var idle = IdleStop()
        idle.arm(at: Date(), engine: .stopped)
        XCTAssertNil(idle.remaining(at: Date()))
    }

    func testIdleStopLabelMatchesOwnerWording() {
        // Ровно те слова, что назвал владелец: «остановлю через N с».
        XCTAssertEqual(
            EngineDemand.idleStopLabel(remaining: 60),
            LocalizedMessage("engine.idle.stop.remaining", .number(60))
        )
        XCTAssertEqual(
            EngineDemand.idleStopLabel(remaining: 1),
            LocalizedMessage("engine.idle.stop.remaining", .number(1))
        )
        // Отсчёт кончился — это уже действие, а не ожидание.
        XCTAssertEqual(EngineDemand.idleStopLabel(remaining: 0), .text("engine.idle.stop.now"))
    }

    // MARK: - Отказ Docker при запуске контейнера

    func testEngineFailureIsNotContainerFailure() {
        // Docker не поднялся — виноват не контейнер: чинить его (пересоздавать,
        // сбрасывать данные) бессмысленно, пока среда лежит. Карточка говорит
        // причину и предлагает «Повторить», а не «Пересоздать».
        let failure = EngineDemand.environmentFailure(
            reason: .text("start.failure.reason.environment.no.answer"),
            details: "ожидание демона 360 с"
        )
        XCTAssertEqual(failure.kind, .environmentUnavailable)
        XCTAssertTrue(failure.blamesEnvironment)
        XCTAssertEqual(failure.reason.key, "start.failure.reason.environment.no.answer")
        XCTAssertEqual(failure.advice.key, "start.failure.advice.raise.docker")
        XCTAssertEqual(failure.details, "ожидание демона 360 с")
    }

    func testRetryIsOfferedOnlyForEngineFailures() {
        XCTAssertTrue(EngineDemand.offersRetry(.environmentUnavailable))
        for kind: StartFailure.Kind in [.portBusy, .imageCorrupted, .other] {
            XCTAssertFalse(EngineDemand.offersRetry(kind), "\(kind.rawValue) лечится на карточке")
        }
        XCTAssertFalse(EngineDemand.offersRetry(nil))
    }

    // MARK: - Строка состояния на всех вкладках

    func testStatusWordsMatchOwnerWording() {
        XCTAssertEqual(EngineStatus.of(state: .ready).title, .text("engine.status.running"))
        XCTAssertEqual(EngineStatus.of(state: .stopped).title, .text("engine.status.stopped"))
        XCTAssertEqual(
            EngineStatus.of(state: .booting, seconds: 12).title,
            LocalizedMessage("engine.status.starting.seconds", .number(12))
        )
        XCTAssertEqual(EngineStatus.of(state: .preparing).title, .text("engine.status.starting"))
        XCTAssertEqual(EngineStatus.of(state: .ready, stoppingEngine: true).title, .text("engine.status.stopping"))
        XCTAssertEqual(
            EngineStatus.of(state: .failed, failure: .text("engine.failure.no.answer")).title,
            LocalizedMessage("engine.status.failed", .message(.text("engine.failure.no.answer")))
        )
    }

    func testReadyWithoutDaemonAnswerIsAnError() {
        // Индикатор отражает ответ демона, а не намерение интерфейса: «готово»
        // без ответа на запрос — это отказ, и он называется.
        let status = EngineStatus.of(state: .ready, daemonAnswers: false)
        XCTAssertEqual(status, .failed(reason: .text("engine.failure.no.answer")))
        XCTAssertFalse(status.isRunning)
    }

    func testFailedWithoutReasonStillExplains() {
        // Причина не названа — строка всё равно говорит, что случилось.
        let status = EngineStatus.of(state: .failed)
        XCTAssertEqual(status.failureReason, .text("engine.failure.not.started"))
        XCTAssertEqual(status.title.key, "engine.status.failed")
    }

    func testStartButtonOnlyWhenEngineOff() {
        XCTAssertTrue(EngineStatus.of(state: .stopped).offersStart)
        for status: EngineStatus in [
            .running,
            .starting(seconds: 3),
            .stopping,
            .failed(reason: .text("engine.failure.not.started")),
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
