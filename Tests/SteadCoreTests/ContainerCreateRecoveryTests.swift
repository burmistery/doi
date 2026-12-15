// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Пересоздание контейнера без 409 Conflict и повтор после 20-секундного
/// таймаута (`t_32e7f65c`).
final class ContainerCreateRecoveryTests: XCTestCase {
    private func request() throws -> CreateContainerRequest {
        try ContainerCreateSpec(
            image: "codercom/code-server:latest",
            name: "code-server-d758",
            labels: ["stead.service": "svc-1"]
        ).request()
    }

    func testOwnedRemnantByNameIsStoppedAndRemovedBeforeCreate() async throws {
        let daemon = RecoveryDaemon()
        daemon.seedContainer(id: "old-id", name: "code-server-d758", serviceID: "svc-1", state: "running")
        daemon.createActions = [.success("new-id")]
        let pauses = PauseRecorder()
        let recovery = ContainerCreateRecovery(pause: { pauses.record($0) })
        let client = DockerClient(transport: daemon)

        let id = try await recovery.createAndStart(
            client: client,
            request: try request(),
            name: "code-server-d758",
            serviceID: "svc-1",
            replaceContainerID: nil
        )

        XCTAssertEqual(id, "new-id")
        let calls = daemon.requestLines
        let stopIndex = try XCTUnwrap(calls.firstIndex { $0.hasPrefix("POST /containers/old-id/stop") })
        let deleteIndex = try XCTUnwrap(calls.firstIndex { $0.hasPrefix("DELETE /containers/old-id") })
        let createIndex = try XCTUnwrap(calls.firstIndex { $0.hasPrefix("POST /containers/create") })
        XCTAssertLessThan(stopIndex, deleteIndex)
        XCTAssertLessThan(deleteIndex, createIndex)
        XCTAssertTrue(calls[deleteIndex].contains("force=1"), calls[deleteIndex])
        XCTAssertFalse(pauses.values.isEmpty, "после удаления нужна короткая пауза")
    }

    func test409RemovesConflictingContainerByNameAndRetries() async throws {
        let daemon = RecoveryDaemon()
        daemon.createActions = [.conflict, .success("new-id")]
        let recovery = ContainerCreateRecovery(pause: { _ in })
        let client = DockerClient(transport: daemon)

        let id = try await recovery.createAndStart(
            client: client,
            request: try request(),
            name: "code-server-d758",
            serviceID: "svc-1",
            replaceContainerID: nil
        )

        XCTAssertEqual(id, "new-id")
        let calls = daemon.requestLines
        XCTAssertEqual(calls.filter { $0.hasPrefix("POST /containers/create") }.count, 2)
        XCTAssertTrue(
            calls.contains { $0.hasPrefix("DELETE /containers/code-server-d758") && $0.contains("force=1") },
            "\(calls)"
        )
    }

    func test409GivesUpAfterThreeAttempts() async throws {
        let daemon = RecoveryDaemon()
        daemon.createActions = [.conflict, .conflict, .conflict, .success("never")]
        let recovery = ContainerCreateRecovery(pause: { _ in })
        let client = DockerClient(transport: daemon)

        do {
            _ = try await recovery.createAndStart(
                client: client,
                request: try request(),
                name: "code-server-d758",
                serviceID: "svc-1",
                replaceContainerID: nil
            )
            XCTFail("после трёх 409 create обязан отдать ошибку")
        } catch {
            guard case DockerClientError.unexpectedStatus(let code, _) = error else {
                return XCTFail("ждали 409, получили \(error)")
            }
            XCTAssertEqual(code, 409)
        }
        XCTAssertEqual(daemon.requestLines.filter { $0.hasPrefix("POST /containers/create") }.count, 3)
    }

    func testCreateTimeoutRemovesHalfCreatedAndRetriesSameName() async throws {
        let daemon = RecoveryDaemon()
        daemon.createActions = [.timeout, .success("new-id")]
        let pauses = PauseRecorder()
        let recovery = ContainerCreateRecovery(
            createTimeout: 0.05,
            pause: { pauses.record($0) }
        )
        let client = DockerClient(transport: daemon)

        let id = try await recovery.createAndStart(
            client: client,
            request: try request(),
            name: "code-server-d758",
            serviceID: "svc-1",
            replaceContainerID: nil
        )

        XCTAssertEqual(id, "new-id")
        let calls = daemon.requestLines
        let creates = calls.filter { $0.hasPrefix("POST /containers/create") }
        XCTAssertEqual(creates.count, 2)
        XCTAssertTrue(creates.allSatisfy { $0.contains("name=code-server-d758") }, "\(creates)")
        XCTAssertTrue(
            calls.contains { $0.hasPrefix("DELETE /containers/code-server-d758") && $0.contains("force=1") },
            "полу-созданный контейнер обязан быть убран по имени: \(calls)"
        )
    }

    func testLostCreateResponseReusesExistingContainerByName() async throws {
        let daemon = RecoveryDaemon()
        daemon.createActions = [.lostResponse("recovered-id")]
        let recovery = ContainerCreateRecovery(pause: { _ in })
        let client = DockerClient(transport: daemon)

        let id = try await recovery.createAndStart(
            client: client,
            request: try request(),
            name: "code-server-d758",
            serviceID: "svc-1",
            replaceContainerID: nil
        )

        XCTAssertEqual(id, "recovered-id")
        let calls = daemon.requestLines
        XCTAssertEqual(
            calls.filter { $0.hasPrefix("POST /containers/create") }.count,
            1,
            "потерянный ответ не должен повторять create: \(calls)"
        )
        XCTAssertTrue(
            calls.contains { $0.hasPrefix("POST /containers/recovered-id/start") },
            "найденный по имени контейнер нужно запустить: \(calls)"
        )
        XCTAssertFalse(
            calls.contains { $0.hasPrefix("DELETE /containers/") },
            "свой контейнер после -1005 удалять нельзя: \(calls)"
        )
    }

    func testForeignContainerWithSameNameIsNotRemovedAndGivesClearError() async throws {
        let daemon = RecoveryDaemon()
        daemon.seedContainer(
            id: "foreign-id",
            name: "code-server-d758",
            serviceID: "other-service",
            state: "running"
        )
        daemon.createActions = [.success("never")]
        let recovery = ContainerCreateRecovery(pause: { _ in })
        let client = DockerClient(transport: daemon)

        do {
            _ = try await recovery.createAndStart(
                client: client,
                request: try request(),
                name: "code-server-d758",
                serviceID: "svc-1",
                replaceContainerID: nil
            )
            XCTFail("ждали ContainerNameConflict")
        } catch {
            XCTAssertTrue(error is ContainerNameConflict, "получили \\(error)")
            XCTAssertFalse("\\(error)".lowercased().contains("is already in use by container"), "\\(error)")
        }
        let calls = daemon.requestLines
        XCTAssertFalse(
            calls.contains { $0.hasPrefix("DELETE /containers/") },
            "чужой контейнер удалять нельзя: \\(calls)"
        )
        XCTAssertFalse(
            calls.contains { $0.hasPrefix("POST /containers/create") },
            "при чужом имени create не нужен: \\(calls)"
        )
    }

    func test409RetryWhenRemovalLosesConnection() async throws {
        let daemon = RecoveryDaemon()
        daemon.createActions = [.conflict, .success("new-id")]
        daemon.deleteConnectionFailures = 1
        let recovery = ContainerCreateRecovery(pause: { _ in })
        let client = DockerClient(transport: daemon)

        let id = try await recovery.createAndStart(
            client: client,
            request: try request(),
            name: "code-server-d758",
            serviceID: "svc-1",
            replaceContainerID: nil
        )

        XCTAssertEqual(id, "new-id")
        let calls = daemon.requestLines
        XCTAssertEqual(
            calls.filter { $0.hasPrefix("DELETE /containers/code-server-d758") }.count,
            2,
            "удаление после -1005 обязано повториться: \\(calls)"
        )
    }

    func testConcurrentCreatesWithSameNameRunOneAtATime() async throws {
        let daemon = RecoveryDaemon()
        daemon.createActions = [
            .slowSuccess("id-1", delay: .milliseconds(120)),
            .slowSuccess("id-2", delay: .milliseconds(30))
        ]
        let recovery = ContainerCreateRecovery(pause: { _ in }, gate: ContainerNameGate())
        let client = DockerClient(transport: daemon)
        let firstRequest = try request()
        let secondRequest = try request()

        async let first = recovery.createAndStart(
            client: client,
            request: firstRequest,
            name: "code-server-d758",
            serviceID: "svc-1",
            replaceContainerID: nil
        )
        async let second = recovery.createAndStart(
            client: client,
            request: secondRequest,
            name: "code-server-d758",
            serviceID: "svc-1",
            replaceContainerID: nil
        )
        let ids = try await [first, second]

        XCTAssertEqual(Set(ids), ["id-1", "id-2"])
        XCTAssertEqual(daemon.maxConcurrentCreates, 1, "create одного имени должны идти по одному")
    }

    func testNameConflictReasonIsLocalizedNotRawDockerText() throws {
        let conflict = StartFailureRules.classify(ContainerNameConflict(name: "code-server-d758"))
        XCTAssertEqual(conflict.kind, .other)
        XCTAssertEqual(conflict.reason.key, "start.failure.reason.name.taken")
        let raw = DockerClientError.unexpectedStatus(
            code: 409,
            message: #"{"message":"Conflict. The container name \"/code-server-d758\" is already in use by container \"old\"."}"#
        )
        XCTAssertEqual(StartFailureRules.classify(raw).reason.key, "start.failure.reason.name.taken")
    }

    func testImageListInitializingIsClearError() async throws {
        XCTAssertEqual(DockerCallLimits.imageList, 20)
        let transport = StaticTransport(
            status: 503,
            body: Data(#"{"message":"daemon is initializing"}"#.utf8)
        )
        let client = DockerClient(transport: transport)
        do {
            _ = try await client.listImages(deadline: 1)
            XCTFail("ждали понятную ошибку инициализации")
        } catch {
            XCTAssertTrue(error is DockerDaemonInitializing, "получили \(error)")
            XCTAssertTrue("\(error)".contains("запускается"), "\(error)")
        }
    }
}

private final class PauseRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Duration] = []
    func record(_ duration: Duration) {
        lock.lock()
        storage.append(duration)
        lock.unlock()
    }
    var values: [Duration] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private struct StaticTransport: DockerTransport {
    var status: Int
    var body: Data
    func send(_ request: DockerRequest) async throws -> DockerResponse {
        DockerResponse(status: status, body: body)
    }
}

/// Демон для проверок: помнит контейнеры, отвечает на stop/delete/list и
/// проигрывает заранее заданный сценарий `create`.
private final class RecoveryDaemon: DockerTransport, @unchecked Sendable {
    enum CreateAction {
        case success(String)
        case conflict
        case timeout
        case lostResponse(String)
        case slowSuccess(String, delay: Duration)
    }

    private let lock = NSLock()
    private var containers: [[String: Any]] = []
    private var lines: [String] = []
    private var activeCreates = 0
    private var peakCreates = 0
    var createActions: [CreateAction] = []
    var deleteConnectionFailures = 0

    var maxConcurrentCreates: Int {
        lock.lock()
        defer { lock.unlock() }
        return peakCreates
    }

    private func addContainer(id: String, name: String) {
        lock.withLock {
            containers.append([
                "Id": id,
                "Names": ["/" + name],
                "Image": "codercom/code-server:latest",
                "State": "created",
                "Labels": ["stead.service": "svc-1"]
            ])
        }
    }

    func seedContainer(id: String, name: String, serviceID: String, state: String) {
        lock.lock()
        containers.append([
            "Id": id,
            "Names": ["/" + name],
            "Image": "codercom/code-server:latest",
            "State": state,
            "Labels": ["stead.service": serviceID]
        ])
        lock.unlock()
    }

    var requestLines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    func send(_ request: DockerRequest) async throws -> DockerResponse {
        let query = request.query.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "&")
        lock.withLock {
            lines.append("\(request.method) \(request.path)\(query.isEmpty ? "" : "?" + query)")
        }

        switch (request.method, request.path) {
        case ("GET", "/containers/json"):
            let snapshot = lock.withLock { containers }
            let data = try JSONSerialization.data(withJSONObject: snapshot)
            return DockerResponse(status: 200, body: data)

        case ("GET", "/images/json"):
            return DockerResponse(status: 200, body: Data("[]".utf8))

        case ("POST", let path) where path.hasPrefix("/containers/create"):
            lock.withLock {
                activeCreates += 1
                peakCreates = max(peakCreates, activeCreates)
            }
            defer { lock.withLock { activeCreates -= 1 } }
            let action = lock.withLock {
                createActions.isEmpty ? .success("new-id") : createActions.removeFirst()
            }
            switch action {
            case .success(let id):
                let name = request.query["name"] ?? "unnamed"
                addContainer(id: id, name: name)
                return DockerResponse(status: 201, body: Data(#"{"Id":"\#(id)"}"#.utf8))
            case .conflict:
                return DockerResponse(
                    status: 409,
                    body: Data(#"{"message":"Conflict. The container name \"/code-server-d758\" is already in use by container \"old\"."}"#.utf8)
                )
            case .timeout:
                try await Task.sleep(for: .seconds(3600))
                return DockerResponse(status: 201, body: Data())
            case .lostResponse(let id):
                let name = request.query["name"] ?? "unnamed"
                addContainer(id: id, name: name)
                throw NSError(
                    domain: NSURLErrorDomain,
                    code: NSURLErrorNetworkConnectionLost,
                    userInfo: nil
                )
            case .slowSuccess(let id, let delay):
                try? await Task.sleep(for: delay)
                let name = request.query["name"] ?? "unnamed"
                addContainer(id: id, name: name)
                return DockerResponse(status: 201, body: Data(#"{"Id":"\#(id)"}"#.utf8))
            }

        case ("POST", let path) where path.hasSuffix("/start"):
            return DockerResponse(status: 204, body: Data())

        case ("POST", let path) where path.hasSuffix("/stop"):
            return DockerResponse(status: 204, body: Data())

        case ("DELETE", let path) where path.hasPrefix("/containers/"):
            let lost = lock.withLock { () -> Bool in
                guard deleteConnectionFailures > 0 else { return false }
                deleteConnectionFailures -= 1
                return true
            }
            if lost {
                throw NSError(
                    domain: NSURLErrorDomain,
                    code: NSURLErrorNetworkConnectionLost,
                    userInfo: nil
                )
            }
            let target = String(path.dropFirst("/containers/".count))
            let removed = lock.withLock { () -> Bool in
                let before = containers.count
                containers.removeAll { item in
                    let id = item["Id"] as? String ?? ""
                    let names = (item["Names"] as? [String] ?? []).map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 }
                    return id == target || names.contains(target)
                }
                return containers.count < before
            }
            return DockerResponse(status: removed ? 204 : 404, body: Data())
        default:
            return DockerResponse(status: 200, body: Data())
        }
    }
}
