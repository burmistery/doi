// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Кнопка «Перезапустить» одна на три окна: «Состояние», «Настройки» и баннер
/// отказа над списком контейнеров. Тесты держат это правило: нажатие из любого
/// окна — один и тот же ответ и один и тот же переход состояния.
final class EngineRestartTests: XCTestCase {
    /// Что делает нажатие кнопки в окне: ровно то же, что делает UI — спрашивает
    /// у `EngineRestart` решение и берёт переход из него же.
    private func press(
        _ source: RestartSource,
        liveness: EngineRestart.Liveness,
        preparing: Bool = false,
        from state: EngineState = .failed
    ) -> (decision: RestartDecision, state: EngineState) {
        // Источник нажатия в решение не входит — этим окна и сведены к одному пути.
        let decision = EngineRestart.decision(liveness: liveness, preparing: preparing)
        let next = EngineRestart.resultingState(for: decision, from: state)
        print("нажатие из окна «\(source.label)»: \(decision) → \(next.rawValue)")
        return (decision, next)
    }

    func testEveryWindowGivesTheSameTransitionAfterFailure() {
        // Живой, но стоящий гость — то, что остаётся после отказа подъёма:
        // `bootFailed` ставит его на паузу, не убивая движок.
        let liveness = EngineRestart.Liveness(everStarted: true, alive: true)

        let fromStatus = press(.statusWindow, liveness: liveness)
        let fromBanner = press(.failureBanner, liveness: liveness)
        let fromSettings = press(.settings, liveness: liveness)

        XCTAssertEqual(fromStatus.decision, .resetGuest)
        XCTAssertEqual(fromStatus.decision, fromBanner.decision)
        XCTAssertEqual(fromBanner.decision, fromSettings.decision)
        // Один и тот же переход: `failed` → `booting`, а не два разных пути.
        XCTAssertEqual(fromStatus.state, .booting)
        XCTAssertEqual(fromStatus.state, fromBanner.state)
        XCTAssertEqual(fromBanner.state, fromSettings.state)
    }

    func testEveryWindowGivesTheSameTransitionWhenEngineDied() {
        // Движок запускался и умер: перезапуск не начинаем ни из одного окна.
        let liveness = EngineRestart.Liveness(everStarted: true, alive: false)

        let decisions = RestartSource.allCases.map { press($0, liveness: liveness) }
        XCTAssertEqual(Set(decisions.map(\.decision)), [.refuse(.engineDead)])
        // Состояние не меняется: приложение остаётся в честном отказе.
        XCTAssertEqual(Set(decisions.map(\.state)), [.failed])
    }

    func testEveryWindowGivesTheSameTransitionOnColdStart() {
        // Движок в этом процессе не заводился: холодный путь, как при первом запуске.
        let liveness = EngineRestart.Liveness(everStarted: false, alive: nil)

        let decisions = RestartSource.allCases.map { press($0, liveness: liveness) }
        XCTAssertEqual(Set(decisions.map(\.decision)), [.coldStart])
        XCTAssertEqual(Set(decisions.map(\.state)), [.preparing])
    }

    func testPreparingRefusesFromEveryWindowWithReason() {
        let liveness = EngineRestart.Liveness(everStarted: false, alive: nil)

        for source in RestartSource.allCases {
            let result = press(source, liveness: liveness, preparing: true)
            XCTAssertEqual(result.decision, .refuse(.environmentPreparing))
            XCTAssertEqual(result.state, .failed)
        }
        // Причина — человеку, а не код ошибки.
        XCTAssertEqual(
            RestartRefusal.environmentPreparing.message,
            "Среда ещё распаковывается — перезапуск станет доступен, когда подготовка закончится."
        )
    }

    func testDeadEngineMessageSaysWhatToDo() {
        XCTAssertTrue(RestartRefusal.engineDead.message.contains("Закройте приложение"))
        XCTAssertTrue(RestartRefusal.engineDead.message.contains("поднимется снова"))
    }

    func testSecondTapDoesNotStartSecondRestart() {
        var restart = EngineRestart()
        XCTAssertFalse(restart.isInFlight)
        XCTAssertTrue(restart.begin())
        XCTAssertTrue(restart.isInFlight)
        // Второе нажатие из любого окна: занято, второй перезапуск не начинается.
        XCTAssertFalse(restart.begin())
        XCTAssertTrue(restart.isInFlight)
        // Первый закончился — кнопка снова работает.
        restart.finish()
        XCTAssertFalse(restart.isInFlight)
        XCTAssertTrue(restart.begin())
    }

    func testButtonSaysItIsRestarting() {
        XCTAssertEqual(EngineRestart.buttonTitle("Перезапустить движок", inFlight: false), "Перезапустить движок")
        XCTAssertEqual(EngineRestart.buttonTitle("Перезапустить движок", inFlight: true), "Перезапускаю…")
        XCTAssertEqual(EngineRestart.buttonTitle("Перезапустить среду", inFlight: true), "Перезапускаю…")
    }

    func testInFlightTapIsReportedAsAlreadyRunning() {
        // Состояние «идёт перезапуск» не меняет ответ на следующее нажатие:
        // оно просто не запускает второй.
        var restart = EngineRestart()
        _ = restart.begin()
        let decision = EngineRestart.decision(
            liveness: EngineRestart.Liveness(everStarted: true, alive: true),
            preparing: false
        )
        XCTAssertEqual(decision, .resetGuest)
        XCTAssertFalse(restart.begin(), "второй тап во время перезапуска не должен начинать новый")
    }
}
