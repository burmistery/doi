// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Принудительная остановка: срок на каждый вызов, эскалация `kill` → `rm -f`,
/// честный вердикт вместо «Docker не отвечает» навсегда.
///
/// Проверки не спят по-настоящему: сроки передаются параметром (0,05 с), а
/// «зависший демон» — это замыкание, которое не отвечает, пока его не отменят.
final class ForceStopTests: XCTestCase {
    /// Срок, за который проверка успевает увидеть таймаут и не ждёт секунды.
    private let instant: TimeInterval = 0.05

    // MARK: - Жёсткий стоп срабатывает

    func testKillStopsContainerWithoutRemoval() async {
        let calls = Recorder()
        let report = await ForceStop(
            callTimeout: instant,
            exitTimeout: instant,
            kill: { calls.note("kill") },
            remove: { calls.note("rm -f") },
            isRunning: { false },
            ping: { calls.note("ping") }
        ).run()

        XCTAssertEqual(report.verdict, .stopped)
        XCTAssertEqual(calls.events, ["kill"], "встал после SIGKILL — удалять нечего")
        XCTAssertEqual(report.attempts.count, 1)
        XCTAssertEqual(report.attempts[0].command, "kill --signal KILL")
        XCTAssertEqual(report.attempts[0].outcome, .ok)
    }

    /// Демон ответил 304/409 («уже стоит», «не работает») — останавливать нечего.
    func testNotRunningIsSuccess() async {
        let calls = Recorder()
        let report = await ForceStop(
            callTimeout: instant,
            exitTimeout: instant,
            kill: { throw DockerClientError.unexpectedStatus(code: 409, message: "is not running") },
            remove: { calls.note("rm -f") },
            isRunning: { false },
            ping: { calls.note("ping") }
        ).run()

        XCTAssertEqual(report.verdict, .stopped)
        XCTAssertEqual(calls.events, [], "удаление не нужно: контейнер и так стоял")
        XCTAssertEqual(report.attempts.first?.outcome, .status(409))
    }

    // MARK: - Эскалация: демон не ответил на kill

    func testHungKillTimesOutAndEscalatesToRemove() async {
        let calls = Recorder()
        let report = await ForceStop(
            callTimeout: instant,
            exitTimeout: instant,
            // Демон молчит: ответа нет вовсе.
            kill: { try await Task.sleep(for: .seconds(3600)) },
            remove: { calls.note("rm -f") },
            isRunning: { true },
            ping: { calls.note("ping") }
        ).run()

        XCTAssertEqual(report.verdict, .stopped)
        XCTAssertEqual(calls.events, ["rm -f"], "молчание kill — повод сразу удалять")
        XCTAssertEqual(report.attempts.map(\.command), ["kill --signal KILL", "rm -f"])
        XCTAssertEqual(report.attempts[0].outcome, .timedOut)
        XCTAssertEqual(
            report.attempts[0].seconds,
            instant,
            "у таймаута время — сам срок, а не «почти успел»"
        )
        XCTAssertEqual(report.attempts[1].outcome, .ok)
    }

    /// SIGKILL доставлен, а контейнер работает: только `rm -f` его снимет.
    func testContainerStillRunningAfterKillEscalatesToRemove() async {
        let calls = Recorder()
        let report = await ForceStop(
            callTimeout: instant,
            exitTimeout: instant,
            kill: { calls.note("kill") },
            remove: { calls.note("rm -f") },
            isRunning: { true },
            ping: { calls.note("ping") }
        ).run()

        XCTAssertEqual(report.verdict, .stopped)
        XCTAssertEqual(calls.events, ["kill", "rm -f"])
    }

    // MARK: - Ничего не помогло: причина и «Пересоздать»

    /// Демон отказал и на удаление, но сам жив (`ping` ответил) — виноват
    /// контейнер, и человеку предлагается пересоздание.
    func testRefusalsWithLiveDaemonReportReason() async {
        let report = await ForceStop(
            callTimeout: instant,
            exitTimeout: instant,
            kill: { throw DockerClientError.unexpectedStatus(code: 500, message: "boom") },
            remove: { throw DockerClientError.unexpectedStatus(code: 500, message: "removal in progress") },
            isRunning: { true },
            ping: {}
        ).run()

        XCTAssertEqual(
            report.verdict,
            .failed(.refused(command: "rm -f", status: 500)),
            "причина называет последнюю попытку, а не первую"
        )
        XCTAssertEqual(report.attempts.count, 3)
        XCTAssertEqual(report.attempts.last?.command, "ping")
        XCTAssertEqual(report.attempts.last?.outcome, .ok)
    }

    /// Молчит всё, включая `ping`: дело в движке, а не в контейнере.
    func testSilentDaemonIsEngineNotAnswering() async {
        let report = await ForceStop(
            callTimeout: instant,
            exitTimeout: instant,
            kill: { try await Task.sleep(for: .seconds(3600)) },
            remove: { try await Task.sleep(for: .seconds(3600)) },
            isRunning: { true },
            ping: { try await Task.sleep(for: .seconds(3600)) }
        ).run()

        XCTAssertEqual(report.verdict, .failed(.engineNotAnswering))
        XCTAssertTrue(report.verdict.messagesNeedsEngineRestart)
        XCTAssertEqual(report.attempts.map(\.command), ["kill --signal KILL", "rm -f", "ping"])
        XCTAssertEqual(report.attempts.map(\.outcome), [.timedOut, .timedOut, .timedOut])
    }

    /// Оборванная связь на удалении — не повод говорить «пересоздайте»: если
    /// движок не отвечает, вопрос к нему.
    func testDroppedConnectionWithSilentDaemonAsksForRestart() async {
        let report = await ForceStop(
            callTimeout: instant,
            exitTimeout: instant,
            kill: { throw URLError(.networkConnectionLost) },
            remove: { throw URLError(.networkConnectionLost) },
            isRunning: { true },
            ping: { throw URLError(.timedOut) }
        ).run()

        XCTAssertEqual(report.verdict, .failed(.engineNotAnswering))
        XCTAssertEqual(report.attempts.first?.outcome, .failed)
    }

    // MARK: - Журнал: команда, код и время

    func testAttemptsCarryCommandCodeAndTime() async {
        let report = await ForceStop(
            callTimeout: instant,
            exitTimeout: instant,
            kill: { throw DockerClientError.unexpectedStatus(code: 409, message: "is not running") },
            remove: {},
            isRunning: { false },
            ping: {}
        ).run()

        let attempt = report.attempts[0]
        XCTAssertEqual(attempt.command, "kill --signal KILL")
        XCTAssertEqual(attempt.code, LocalizedMessage("stop.code.status", .number(409)))
        XCTAssertGreaterThanOrEqual(attempt.seconds, 0, "время попытки в журнале")
    }

    /// Код таймаута говорит словами: «нет ответа за N с».
    func testTimeoutCodeNamesTheDeadline() {
        let attempt = StopAttempt(command: "rm -f", outcome: .timedOut, seconds: 10)
        XCTAssertEqual(attempt.code, LocalizedMessage("stop.code.timeout", .number(10)))
        let ok = StopAttempt(command: "ping", outcome: .ok, seconds: 0.2)
        XCTAssertEqual(ok.code, .text("stop.code.ok"))
    }
}

/// Собирает порядок шагов: без этого «эскалация была» остаётся словами.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []

    func note(_ event: String) {
        lock.lock()
        defer { lock.unlock() }
        seen.append(event)
    }

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }
}

private extension ForceStopVerdict {
    /// Удобная проверка в тестах: вердикт требует перезапуска движка.
    var messagesNeedsEngineRestart: Bool {
        if case .failed(let refusal) = self { return refusal.needsEngineRestart }
        return false
    }
}
