// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Каждый вызов демона с таймаутом: ни один не висит бесконечно.
///
/// Зависший демон — не редкость под TCI (`Removal In Progress`, стоящий гость,
/// отбитый `hostfwd`). Раньше такой запрос ждал ответа до десяти минут — срока
/// сессии, — и приложение говорило «Docker не отвечает», пока человек не закроет
/// его (`t_94b07ddc`).
final class DockerCallTimeoutTests: XCTestCase {
    /// Срок, который проверка успевает увидеть, не ожидая секунды.
    private let instant: TimeInterval = 0.05

    func testKillTimesOutInsteadOfHanging() async {
        let client = DockerClient(transport: SilentTransport())
        let deadline = instant
        await assertTimesOut { try await client.killContainer(id: "abc", deadline: deadline) }
    }

    func testStopTimesOutInsteadOfHanging() async {
        let client = DockerClient(transport: SilentTransport())
        let deadline = instant
        await assertTimesOut {
            try await client.stopContainer(id: "abc", timeoutSeconds: 1, deadline: deadline)
        }
    }

    func testRemoveTimesOutInsteadOfHanging() async {
        let client = DockerClient(transport: SilentTransport())
        let deadline = instant
        await assertTimesOut {
            try await client.removeContainer(id: "abc", force: true, deadline: deadline)
        }
    }

    func testContainerListTimesOutInsteadOfHanging() async {
        let client = DockerClient(transport: SilentTransport())
        let deadline = instant
        await assertTimesOut { _ = try await client.listContainers(deadline: deadline) }
    }

    func testPingTimesOutInsteadOfHanging() async {
        let client = DockerClient(transport: SilentTransport())
        let deadline = instant
        await assertTimesOut { try await client.ping(deadline: deadline) }
    }

    /// Срок уходит и в сам запрос: настоящий транспорт ставит из него
    /// `URLRequest.timeoutInterval` и закрывает соединение сам. Без этого гонка
    /// в клиенте отпускала бы ожидание, а сокет оставался занятым.
    func testDeadlineTravelsWithTheRequest() async throws {
        let transport = RecordingTransport()
        let client = DockerClient(transport: transport)
        try await client.killContainer(id: "abc", deadline: 10)
        XCTAssertEqual(transport.requests.first?.deadline, 10)
        XCTAssertEqual(transport.requests.first?.path, "/containers/abc/kill")
    }

    /// Без срока запрос идёт как раньше: скачивание крупного образа законно
    /// занимает минуты.
    func testNoDeadlineWhenNotAsked() async throws {
        let transport = RecordingTransport()
        let client = DockerClient(transport: transport)
        try await client.killContainer(id: "abc")
        XCTAssertNil(transport.requests.first?.deadline)
    }

    // MARK: - Помощники

    /// Ждёт отказа по сроку и проверяет, что ожидание не затянулось.
    private func assertTimesOut(
        _ body: @escaping @Sendable () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let started = ContinuousClock.now
        do {
            try await body()
            XCTFail("вызов обязан отвалиться по сроку, а вернулся успехом", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CallTimeout, "ждали таймаут, получили \(error)", file: file, line: line)
        }
        let waited = ContinuousClock.now - started
        XCTAssertLessThan(waited, .seconds(2), "срок в 0,05 с не должен ждать секундами", file: file, line: line)
    }
}

/// Демон, который принял соединение и молчит: ответа нет вовсе.
private struct SilentTransport: DockerTransport {
    func send(_ request: DockerRequest) async throws -> DockerResponse {
        try await Task.sleep(for: .seconds(3600))
        return DockerResponse(status: 200, body: Data())
    }
}

/// Запоминает запросы: по ним видно, что срок дошёл до транспорта.
private final class RecordingTransport: DockerTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [DockerRequest] = []

    var requests: [DockerRequest] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    func send(_ request: DockerRequest) async throws -> DockerResponse {
        record(request)
        return DockerResponse(status: 204, body: Data())
    }

    /// Замок берётся в обычной функции: `lock()` из `async` контекста
    /// запрещён — на async-safe замке можно застрять, держа поток.
    private func record(_ request: DockerRequest) {
        lock.lock()
        seen.append(request)
        lock.unlock()
    }
}
