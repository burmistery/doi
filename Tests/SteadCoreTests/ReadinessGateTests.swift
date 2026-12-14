// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Шлюз готовности: фазы, запрет операций до готовности, один вход.
final class ReadinessGateTests: XCTestCase {
    func testGateStartsOpen() {
        let gate = ReadinessGate()
        XCTAssertFalse(gate.isBlocked)
        XCTAssertFalse(gate.isCollecting)
        XCTAssertEqual(gate.entries, 0)
    }

    func testRecoveryBlocksOperationsAndNamesPhase() {
        var gate = ReadinessGate()
        XCTAssertTrue(gate.beginEntry(.resumeFromPause))
        XCTAssertTrue(gate.isBlocked)
        XCTAssertEqual(gate.phaseTitle, .text("state.gate.phase.resume"))
        XCTAssertEqual(
            gate.statusTitle,
            LocalizedMessage("engine.status.collecting.phase", .message(.text("state.gate.phase.resume")))
        )
        XCTAssertEqual(StartBlock.restoringHint, "идёт восстановление, подождите")
    }

    func testSecondEntryIsRefusedWhileGateClosed() {
        var gate = ReadinessGate()
        XCTAssertTrue(gate.beginEntry(.resumeFromPause))
        // Возврат из паузы идёт — «запуск по нажатию» не открывает второй вход.
        XCTAssertFalse(gate.beginEntry(.coldBoot))
        XCTAssertEqual(gate.entries, 1)
        XCTAssertEqual(gate.phase, .recovering(.resumeFromPause))
    }

    func testGateCollectsAllFactsAndOnlyThenOpens() {
        var gate = ReadinessGate()
        XCTAssertTrue(gate.beginEntry(.coldBoot))
        XCTAssertTrue(gate.startCollecting())
        XCTAssertTrue(gate.isBlocked)
        for fact in [StateFact.daemon, .containers, .images, .imports] {
            XCTAssertTrue(gate.isBlocked, "после \(fact.rawValue) шлюз ещё закрыт")
            XCTAssertTrue(gate.collect(fact))
        }
        // Не хватает активных операций — шлюз обязан остаться закрытым.
        XCTAssertTrue(gate.isBlocked)
        XCTAssertEqual(gate.remainingFacts, [.operations])
        XCTAssertTrue(gate.collect(.operations))
        XCTAssertFalse(gate.isBlocked)
        XCTAssertEqual(gate.phase, .open)
    }

    func testOperationsAreBlockedUntilLastFact() {
        var gate = ReadinessGate()
        XCTAssertTrue(gate.beginEntry(.resumeFromPause))
        XCTAssertTrue(gate.startCollecting(facts: [.daemon, .containers, .images, .imports, .operations]))
        XCTAssertFalse(gate.allowsOperations)
        for fact in StateFact.allCases.dropLast() {
            gate.collect(fact)
            XCTAssertFalse(gate.allowsOperations)
        }
        gate.collect(.operations)
        XCTAssertTrue(gate.allowsOperations)
    }

    func testEmptyCollectionOpensImmediately() {
        var gate = ReadinessGate()
        XCTAssertTrue(gate.beginEntry(.coldBoot))
        XCTAssertTrue(gate.startCollecting(facts: []))
        XCTAssertFalse(gate.isBlocked)
    }

    func testFinishClosesGateOnFailure() {
        var gate = ReadinessGate()
        XCTAssertTrue(gate.beginEntry(.coldBoot))
        XCTAssertTrue(gate.startCollecting(facts: [.daemon, .containers]))
        gate.finish()
        XCTAssertFalse(gate.isBlocked)
        // После аварийного закрытия следующий вход снова разрешён.
        XCTAssertTrue(gate.beginEntry(.resumeFromPause))
    }

    // MARK: - Строка индикатора и кнопки

    func testEngineStatusWhileGateClosedShowsStateCollection() {
        let phase = RecoveryEntry.coldBoot.message
        let status = EngineStatus.of(state: .booting, gatePhase: phase)
        XCTAssertEqual(status, .syncing(phase: phase))
        XCTAssertEqual(
            status.title,
            LocalizedMessage("engine.status.collecting.phase", .message(phase))
        )
        XCTAssertEqual(status.stripTitle, .text("engine.status.collecting"))
        XCTAssertFalse(status.offersStart)
        XCTAssertFalse(status.isRunning)
    }

    func testStartBlockIsUnavailableWhileSyncing() {
        for state in [EngineState.ready, .stopped, .paused, .booting] {
            let block = StartBlock.of(state, syncing: true)
            XCTAssertEqual(block, .restoring)
            XCTAssertFalse(block.isAllowed)
            XCTAssertEqual(block.hint, "идёт восстановление, подождите")
        }
    }

    func testIdleStopDoesNotFireWhileOperationsAreActive() {
        var idle = IdleStop()
        let now = Date()
        idle.arm(at: now, engine: .ready)
        let afterDelay = now.addingTimeInterval(EngineDemand.idleStopDelay)
        // Импорт/скачивание/создание контейнера ещё идёт — движок не гасим.
        XCTAssertFalse(idle.shouldStop(
            at: afterDelay,
            engine: .ready,
            runningContainers: 0,
            activeOperations: 1
        ))
        // Операции закончились — таймер снова срабатывает.
        XCTAssertTrue(idle.shouldStop(
            at: afterDelay,
            engine: .ready,
            runningContainers: 0,
            activeOperations: 0
        ))
    }
}
