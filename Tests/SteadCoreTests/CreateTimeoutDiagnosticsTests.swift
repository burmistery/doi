// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Таймауты всех вызовов демона и диагностика зависшего `create` (`t_d1bb4b19`).
final class CreateTimeoutDiagnosticsTests: XCTestCase {
    private let instant: TimeInterval = 0.05
    private var deadline: TimeInterval { instant }

    func testDefaultDeadlinesMatchRequirements() {
        XCTAssertEqual(DockerCallLimits.create, 20)
        XCTAssertEqual(DockerCallLimits.inspect, 10)
        XCTAssertEqual(DockerCallLimits.list, 10)
        XCTAssertEqual(DockerCallLimits.start, 20)
        XCTAssertEqual(DockerCallLimits.probe, 5)
        XCTAssertEqual(DockerCallLimits.version, 5)
    }

    func testCreateTimesOutOnSilentDaemon() async throws {
        let client = DockerClient(transport: SilentDaemon())
        let request = try ContainerCreateSpec(image: "codercom/code-server:latest").request()
        let limit = instant
        await assertTimeout { _ = try await client.createContainer(request, name: "dev", deadline: limit) }
    }

    func testInspectTimesOutOnSilentDaemon() async {
        let client = DockerClient(transport: SilentDaemon())
        let limit = instant
        await assertTimeout { _ = try await client.inspectImage(reference: "codercom/code-server:latest", deadline: limit) }
        await assertTimeout { _ = try await client.hasImage(reference: "codercom/code-server:latest", deadline: limit) }
        await assertTimeout { _ = try await client.imageVolumes(reference: "codercom/code-server:latest", deadline: limit) }
        await assertTimeout { _ = try await client.imagePlatform(reference: "codercom/code-server:latest", deadline: limit) }
    }

    func testListAndStartTimeOutOnSilentDaemon() async throws {
        let client = DockerClient(transport: SilentDaemon())
        let limit = instant
        await assertTimeout { _ = try await client.listContainers(deadline: limit) }
        await assertTimeout { _ = try await client.listImages(deadline: limit) }
        await assertTimeout { _ = try await client.listVolumes(deadline: limit) }
        await assertTimeout { _ = try await client.ping(deadline: limit) }
        await assertTimeout { try await client.startContainer(id: "abc", deadline: limit) }
    }

    /// Молчащий демон не должен блокировать другие опросы: `create` висит свой
    /// срок, а `ps` в это же время отвечает сразу.
    func testHangingCreateDoesNotBlockOtherPolls() async throws {
        let client = DockerClient(transport: HangingCreateDaemon())
        let request = try ContainerCreateSpec(image: "codercom/code-server:latest").request()
        let createLimit = instant * 4
        let listLimit = instant
        let create = Task {
            try await client.createContainer(request, name: "dev", deadline: createLimit)
        }
        try await Task.sleep(for: .milliseconds(10))
        let started = ContinuousClock.now
        let containers = try await client.listContainers(deadline: listLimit)
        let waited = ContinuousClock.now - started
        XCTAssertTrue(containers.isEmpty)
        XCTAssertLessThan(waited, .milliseconds(500), "опрос статуса встал в очередь за зависшим create")
        do {
            _ = try await create.value
            XCTFail("create обязан отвалиться по сроку")
        } catch {
            XCTAssertTrue(error is CallTimeout, "ждали таймаут, получили \(error)")
        }
    }

    /// Диагностика на молчащем демоне: пакет собирается по короткому сроку и
    /// называет все факты журнала (`docker info`, диск, ps, dmesg).
    func testCreateHangDiagnosticsOnSilentDaemon() async {
        let client = DockerClient(transport: SilentDaemon())
        let started = ContinuousClock.now
        let report = await CreateHangDiagnostics.collect(
            seconds: 20,
            client: client,
            probe: instant,
            console: {
                "dockerd[123]: starting\ncontainerd: ok\nps: dockerd running\next4-fs error on vdb: IO error\n"
            }
        )
        let waited = ContinuousClock.now - started
        XCTAssertLessThan(waited, .seconds(2), "пробы диагностики должны идти параллельно и по сроку")
        XCTAssertTrue(report.dockerInfo.contains("did not answer"), report.dockerInfo)
        XCTAssertTrue(report.disk.contains("did not answer"), report.disk)
        XCTAssertTrue(report.processes.contains("dockerd"), report.processes)
        XCTAssertTrue(report.kernel.contains("ext4"), report.kernel)
        XCTAssertEqual(report.journalMessages.map(\.key), [
            "journal.create.hang.timeout",
            "journal.create.hang.info",
            "journal.create.hang.disk",
            "journal.create.hang.processes",
            "journal.create.hang.kernel",
        ])
    }

    func testCreateHangReportNamesAllFacts() {
        let info = DockerResponse(status: 200, body: Data(#"{"ServerVersion":"29.10.2","Images":3,"NCPU":2}"#.utf8))
        let disk = DockerResponse(status: 200, body: Data(#"{"LayersSize":500000000,"Images":[{}],"Containers":[]}"#.utf8))
        let console = "dockerd[123]: starting\ncontainerd: ok\next4-fs error on vdb: IO error\nps: dockerd running\n"
        let report = CreateHangDiagnostics.report(
            seconds: 20,
            info: .success(info),
            disk: .success(disk),
            console: console
        )
        XCTAssertTrue(report.dockerInfo.contains("ServerVersion=29.10.2"))
        XCTAssertTrue(report.disk.contains("LayersSize=500MB"))
        XCTAssertTrue(report.processes.contains("dockerd"))
        XCTAssertTrue(report.kernel.contains("ext4-fs error"))
        XCTAssertEqual(report.journalMessages.map(\.key), [
            "journal.create.hang.timeout",
            "journal.create.hang.info",
            "journal.create.hang.disk",
            "journal.create.hang.processes",
            "journal.create.hang.kernel",
        ])
    }

    /// Таймаут `create` на карточке — «демон не отвечает (N с)», а не вечное
    /// «создаю контейнер».
    func testTimeoutBecomesEnvironmentFailureWithSeconds() {
        let failure = StartFailureRules.classify(CallTimeout(seconds: 20))
        XCTAssertEqual(failure.kind, .environmentUnavailable)
        XCTAssertEqual(failure.reason, LocalizedMessage("error.docker.call.timeout", .number(20)))
        XCTAssertFalse(failure.details.isEmpty)
    }

    private func assertTimeout(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: @escaping @Sendable () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("вызов обязан отвалиться по сроку", file: file, line: line)
        } catch {
            XCTAssertTrue(error is CallTimeout, "ждали таймаут, получили \(error)", file: file, line: line)
        }
    }
}

/// Демон, который принял соединение и молчит: ответа нет вовсе.
private struct SilentDaemon: DockerTransport {
    func send(_ request: DockerRequest) async throws -> DockerResponse {
        try await Task.sleep(for: .seconds(3600))
        return DockerResponse(status: 200, body: Data())
    }
}

/// Молчит только `create`; список контейнеров отвечает сразу.
private struct HangingCreateDaemon: DockerTransport {
    func send(_ request: DockerRequest) async throws -> DockerResponse {
        if request.path == "/containers/create" {
            try await Task.sleep(for: .seconds(3600))
        }
        if request.path == "/containers/json" {
            return DockerResponse(status: 200, body: Data("[]".utf8))
        }
        return DockerResponse(status: 200, body: Data())
    }
}
