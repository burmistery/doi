// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Одна кнопка запуска: на время любой операции она «Отменить» с секундомером и
/// этапом, а после — снова обычное состояние.
///
/// Проверяются переходы в каждой операции (подъём движка, скачивание, импорт,
/// создание, запуск), сигнал отмены (что именно прерывать) и честные финальные
/// статусы: «успел, запущен» не перебивается словом «отменён».
final class StartButtonTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 2_000_000)

    private func at(_ seconds: TimeInterval) -> Date {
        base.addingTimeInterval(seconds)
    }

    /// Все этапы запуска, какие бывают у операции.
    private let allStages: [StartStage] = [
        .queued, .engine, .digest,
        .downloading(downloaded: 120 * 1024 * 1024, total: 377 * 1024 * 1024),
        .extracting, .verifying, .saving, .importing,
        .creating, .starting, .waiting
    ]

    // MARK: - Подписи и переходы

    func testIdleButtonOffersStart() {
        XCTAssertEqual(StartButton.start.title(at: base), .text("card.start"))
        XCTAssertEqual(StartButton.start.action, .start)
        XCTAssertTrue(StartButton.start.isEnabled)
        XCTAssertNil(StartButton.start.status(at: base))
        XCTAssertFalse(StartButton.start.isActive)
    }

    func testRunningButtonOffersCancelWithTimer() {
        let state = StartButton.running(stage: .importing, since: base)
        XCTAssertEqual(state.action, .cancel)
        XCTAssertTrue(state.isEnabled)
        XCTAssertTrue(state.isActive)
        XCTAssertEqual(
            state.title(at: at(134)),
            LocalizedMessage("start.title.cancel.timed", .text("2:14"))
        )
        XCTAssertEqual(state.title(at: at(0)), LocalizedMessage("start.title.cancel.timed", .text("0:00")))
        XCTAssertEqual(state.title(at: at(59)), LocalizedMessage("start.title.cancel.timed", .text("0:59")))
        XCTAssertEqual(state.title(at: at(60)), LocalizedMessage("start.title.cancel.timed", .text("1:00")))
        XCTAssertEqual(state.title(at: at(3600)), LocalizedMessage("start.title.cancel.timed", .text("1:00:00")))
    }

    /// Дробная секунда не округляется вверх: цифра не опережает время.
    func testTimerDoesNotRoundUp() {
        let state = StartButton.running(stage: .engine, since: base)
        XCTAssertEqual(
            state.title(at: at(7.9)),
            LocalizedMessage("start.title.cancel.timed", .text("0:07"))
        )
    }

    /// Кнопка ведёт себя одинаково во всех операциях: пока идёт любой этап,
    /// подпись — «Отменить · время», нажатие — отмена, рядом есть этап.
    func testEveryStageOffersCancelWithStatus() {
        for stage in allStages {
            let state = StartButton.running(stage: stage, since: base)
            XCTAssertEqual(state.action, .cancel, "этап \(stage)")
            XCTAssertEqual(state.symbol, "xmark.circle.fill", "этап \(stage)")
            XCTAssertEqual(
                state.title(at: at(10)),
                LocalizedMessage("start.title.cancel.timed", .text("0:10")),
                "этап \(stage)"
            )
            XCTAssertEqual(state.status(at: at(10)), stage.message, "этап \(stage)")
        }
    }

    func testDownloadingStageNamesBytes() {
        let stage = StartStage.downloading(
            downloaded: 120 * 1024 * 1024,
            total: 377 * 1024 * 1024
        )
        let message = stage.message
        XCTAssertEqual(message.key, "start.stage.downloading")
        XCTAssertEqual(message.placeholders, ["bytes.mb(120)", "bytes.mb(377)"])
    }

    /// Размер ещё неизвестен (манифест не пришёл) — не врём «из 0 МБ».
    func testDownloadingStageWithoutTotalNamesOnlyDownloaded() {
        let message = StartStage.downloading(downloaded: 0, total: 0).message
        XCTAssertEqual(message.key, "start.stage.downloading.unknown")
        XCTAssertEqual(message.placeholders, ["bytes.kb(0)"])
    }

    func testEachStageSpeaksItsOwnKey() {
        let keys = allStages.map(\.message.key)
        XCTAssertEqual(Set(keys).count, allStages.count, "этапы не должны сливаться в одну подпись")
        for key in keys {
            XCTAssertFalse(key.isEmpty)
        }
        XCTAssertEqual(StartStage.engine.message, .text("start.stage.engine"))
        XCTAssertEqual(StartStage.importing.message, .text("start.stage.importing"))
        XCTAssertEqual(StartStage.creating.message, .text("start.stage.creating"))
        XCTAssertEqual(StartStage.starting.message, .text("start.stage.starting"))
    }

    // MARK: - Отмена идёт и заканчивается честно

    func testCancellingStateShowsWordAndDisablesButton() {
        let state = StartButton.cancelling(since: base)
        XCTAssertEqual(state.title(at: at(2)), .text("start.title.cancelling"))
        XCTAssertEqual(state.status(at: at(2)), .text("start.status.cancelling"))
        XCTAssertFalse(state.isEnabled)
        XCTAssertTrue(state.isActive)
        XCTAssertTrue(state.isCancelling)
        XCTAssertEqual(state.advanced(at: at(600)), state, "отмена не должна гаснуть сама")
    }

    func testCancelledStateShowsOutcomeThenReturnsToStart() {
        let state = StartButton.cancelled(at: base)
        XCTAssertEqual(state.title(at: at(1)), .text("card.start"))
        XCTAssertEqual(state.status(at: at(1)), .text("start.status.cancelled"))
        XCTAssertEqual(state.action, .start)
        XCTAssertTrue(state.isEnabled)
        XCTAssertFalse(state.isActive)
        XCTAssertTrue(state.isCancelled)

        XCTAssertEqual(state.advanced(at: at(StartButton.cancelledGrace - 0.1)), state)
        XCTAssertEqual(state.advanced(at: at(StartButton.cancelledGrace)), .start)
        XCTAssertNil(state.advanced(at: at(StartButton.cancelledGrace)).status(at: base))
    }

    func testCancelledGraceIsFourSeconds() {
        XCTAssertEqual(StartButton.cancelledGrace, 4)
    }

    // MARK: - Доска операций: переходы кнопки

    func testButtonIsNilWithoutOperation() {
        let board = StartOperationBoard()
        XCTAssertNil(board.button(serviceID: "nginx", at: base))
        XCTAssertFalse(board.isRunning(serviceID: "nginx"))
        XCTAssertFalse(board.hasRunningOperation)
    }

    func testBeginShowsCancelWithStageAndTimer() {
        var board = StartOperationBoard()
        XCTAssertTrue(board.begin(serviceID: "nginx", stage: .engine, at: base))
        XCTAssertEqual(
            board.button(serviceID: "nginx", at: at(15)),
            .running(stage: .engine, since: base)
        )
        XCTAssertTrue(board.isRunning(serviceID: "nginx"))
        XCTAssertTrue(board.hasRunningOperation)
        XCTAssertEqual(board.stage(for: "nginx"), .engine)
    }

    func testAdvanceMovesStageWithoutRestartingTimer() {
        var board = StartOperationBoard()
        board.begin(serviceID: "nginx", stage: .engine, at: base)
        XCTAssertTrue(board.advance(serviceID: "nginx", to: .creating))
        XCTAssertTrue(board.advance(serviceID: "nginx", to: .starting))
        XCTAssertEqual(
            board.button(serviceID: "nginx", at: at(20)),
            .running(stage: .starting, since: base)
        )
    }

    func testBeginDoesNotRestartRunningOperation() {
        var board = StartOperationBoard()
        board.begin(serviceID: "nginx", stage: .creating, at: base)
        XCTAssertFalse(board.begin(serviceID: "nginx", stage: .engine, at: at(5)))
        XCTAssertEqual(
            board.button(serviceID: "nginx", at: at(10)),
            .running(stage: .creating, since: base)
        )
    }

    // MARK: - Сигнал отмены: что именно прерывать

    func testCancelTargetForQueuedServiceIsQueue() {
        XCTAssertEqual(StartOperationBoard.cancelTarget(for: .queued), .queued)
    }

    func testCancelTargetForImageDownloadIsDownload() {
        for stage: StartStage in [
            .digest,
            .downloading(downloaded: 1, total: 2),
            .extracting,
            .verifying,
            .saving
        ] {
            XCTAssertEqual(StartOperationBoard.cancelTarget(for: stage), .download, "этап \(stage)")
        }
    }

    func testCancelTargetForImportIsImport() {
        XCTAssertEqual(StartOperationBoard.cancelTarget(for: .importing), .importImage)
    }

    func testCancelTargetForLaunchStepsIsTask() {
        for stage: StartStage in [.engine, .creating, .starting, .waiting] {
            XCTAssertEqual(StartOperationBoard.cancelTarget(for: stage), .launchTask, "этап \(stage)")
        }
    }

    func testRequestCancelSendsSignalAndEntersCancelling() {
        var board = StartOperationBoard()
        board.begin(serviceID: "nginx", stage: .importing, at: base)
        XCTAssertEqual(board.requestCancel(serviceID: "nginx", at: at(30)), .importImage)
        XCTAssertEqual(
            board.button(serviceID: "nginx", at: at(31)),
            .cancelling(since: at(30))
        )
        XCTAssertTrue(board.isCancelling(serviceID: "nginx"))
        XCTAssertTrue(board.isRunning(serviceID: "nginx"))
        XCTAssertNil(board.stage(for: "nginx"), "этап подменён словом «Отменяется…»")
    }

    func testSecondPressDoesNotSendSecondSignal() {
        var board = StartOperationBoard()
        board.begin(serviceID: "nginx", stage: .creating, at: base)
        XCTAssertEqual(board.requestCancel(serviceID: "nginx", at: at(1)), .launchTask)
        XCTAssertEqual(board.requestCancel(serviceID: "nginx", at: at(2)), .none)
        XCTAssertEqual(
            board.button(serviceID: "nginx", at: at(3)),
            .cancelling(since: at(1)),
            "время отмены не сдвигается вторым нажатием"
        )
    }

    func testCancelWithoutOperationIsNone() {
        var board = StartOperationBoard()
        XCTAssertEqual(board.requestCancel(serviceID: "nginx", at: base), .none)
    }

    func testStageDoesNotMoveAfterCancelRequested() {
        var board = StartOperationBoard()
        board.begin(serviceID: "nginx", stage: .creating, at: base)
        board.requestCancel(serviceID: "nginx", at: at(1))
        XCTAssertFalse(board.advance(serviceID: "nginx", to: .starting))
        XCTAssertEqual(board.button(serviceID: "nginx", at: at(2)), .cancelling(since: at(1)))
    }

    // MARK: - Финальные статусы

    /// Отмену нажали, но контейнер успел подняться — итог «успел, запущен»:
    /// кнопка снова обычная, а не «Запуск отменён».
    func testStartedWinsRaceAgainstCancel() {
        var board = StartOperationBoard()
        board.begin(serviceID: "nginx", stage: .starting, at: base)
        board.requestCancel(serviceID: "nginx", at: at(3))
        XCTAssertEqual(
            board.finish(serviceID: "nginx", running: true, failed: false, at: at(4)),
            .started
        )
        XCTAssertNil(board.button(serviceID: "nginx", at: at(4)))
        XCTAssertFalse(board.isRunning(serviceID: "nginx"))
    }

    /// Отмену нажали, контейнер не поднялся — «Запуск отменён», а не «ошибка»
    /// и не бесконечное «Отменяется…».
    func testCancelledWhenContainerDidNotStart() {
        var board = StartOperationBoard()
        board.begin(serviceID: "nginx", stage: .creating, at: base)
        board.requestCancel(serviceID: "nginx", at: at(3))
        XCTAssertEqual(
            board.finish(serviceID: "nginx", running: false, failed: false, at: at(5)),
            .cancelled
        )
        XCTAssertEqual(
            board.button(serviceID: "nginx", at: at(6)),
            .cancelled(at: at(5))
        )
        XCTAssertFalse(board.isRunning(serviceID: "nginx"), "операция закончилась")
        XCTAssertFalse(board.hasRunningOperation)
        XCTAssertNil(board.button(serviceID: "nginx", at: at(5 + StartButton.cancelledGrace)))
    }

    func testCancelledWithoutPressIsAbandoned() {
        var board = StartOperationBoard()
        board.begin(serviceID: "nginx", stage: .creating, at: base)
        XCTAssertEqual(
            board.finish(serviceID: "nginx", running: false, failed: false, at: at(5)),
            .abandoned
        )
        XCTAssertNil(board.button(serviceID: "nginx", at: at(6)))
    }

    func testFailureClearsOperation() {
        var board = StartOperationBoard()
        board.begin(serviceID: "nginx", stage: .creating, at: base)
        board.requestCancel(serviceID: "nginx", at: at(1))
        XCTAssertEqual(
            board.finish(serviceID: "nginx", running: false, failed: true, at: at(2)),
            .failed
        )
        XCTAssertNil(board.button(serviceID: "nginx", at: at(2)))
    }

    /// Отмена скачивания и импорта завершается вне задачи запуска.
    func testFinishCancelledOutsideLaunchTask() {
        var board = StartOperationBoard()
        board.begin(serviceID: "nginx", stage: .downloading(downloaded: 1, total: 2), at: base)
        board.requestCancel(serviceID: "nginx", at: at(5))
        XCTAssertEqual(board.finishCancelled(serviceID: "nginx", at: at(6)), .cancelled)
        XCTAssertEqual(board.button(serviceID: "nginx", at: at(7)), .cancelled(at: at(6)))
        // Повторное завершение не двигает время итога.
        XCTAssertEqual(board.finishCancelled(serviceID: "nginx", at: at(8)), .cancelled)
        XCTAssertEqual(board.button(serviceID: "nginx", at: at(9)), .cancelled(at: at(6)))
    }

    func testFinishCancelledWithoutOperationIsAbandoned() {
        var board = StartOperationBoard()
        XCTAssertEqual(board.finishCancelled(serviceID: "nginx", at: base), .abandoned)
    }

    func testNewStartDuringCancelledGraceReplacesOutcome() {
        var board = StartOperationBoard()
        board.begin(serviceID: "nginx", stage: .creating, at: base)
        board.requestCancel(serviceID: "nginx", at: at(1))
        board.finish(serviceID: "nginx", running: false, failed: false, at: at(2))
        XCTAssertEqual(board.button(serviceID: "nginx", at: at(3)), .cancelled(at: at(2)))
        XCTAssertTrue(board.begin(serviceID: "nginx", stage: .engine, at: at(3)))
        XCTAssertEqual(
            board.button(serviceID: "nginx", at: at(4)),
            .running(stage: .engine, since: at(3))
        )
    }

    func testExpiredOutcomeIsCleared() {
        var board = StartOperationBoard()
        board.begin(serviceID: "nginx", stage: .creating, at: base)
        board.requestCancel(serviceID: "nginx", at: at(1))
        board.finish(serviceID: "nginx", running: false, failed: false, at: at(2))
        board.clearIfExpired(serviceID: "nginx", at: at(2 + StartButton.cancelledGrace - 0.1))
        XCTAssertNotNil(board.button(serviceID: "nginx", at: at(2.1)))
        board.clearIfExpired(serviceID: "nginx", at: at(2 + StartButton.cancelledGrace))
        XCTAssertNil(board.button(serviceID: "nginx", at: at(10)))
    }

    func testClearRemovesOperationWithoutOutcome() {
        var board = StartOperationBoard()
        board.begin(serviceID: "nginx", stage: .digest, at: base)
        board.clear(serviceID: "nginx")
        XCTAssertNil(board.button(serviceID: "nginx", at: at(1)))
        XCTAssertFalse(board.hasRunningOperation)
    }
}
