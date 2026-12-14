// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Маппинг рецепта в тело `POST /containers/create`: где ключ в корне, где в
/// `HostConfig`, и что незаданный параметр в JSON не попадает.
final class CreateRequestTests: XCTestCase {
    // MARK: - Базовый путь

    func testRequestWithoutOptionsIsTheSameAsBefore() throws {
        let spec = ContainerCreateSpec(
            image: "nginx:alpine",
            environment: ["TZ": "Europe/Moscow", "A": "1"],
            ports: [try PortMapping.parse("8082:80")],
            volumes: ["data:/var/lib/data"],
            memoryMB: 256,
            labels: ["stead.service": "custom-1"]
        )
        let request = try spec.request()

        XCTAssertEqual(request.image, "nginx:alpine")
        // Переменные — отсортированными: иначе порядок в теле «прыгает».
        XCTAssertEqual(request.environment, ["A=1", "TZ=Europe/Moscow"])
        XCTAssertEqual(request.exposedPorts.keys.sorted(), ["80/tcp"])
        XCTAssertEqual(request.hostConfig.portBindings["80/tcp"]?.first?.hostPort, "8082")
        XCTAssertEqual(request.hostConfig.binds, ["data:/var/lib/data"])
        XCTAssertEqual(request.hostConfig.memoryBytes, 256_000_000)
        XCTAssertEqual(request.hostConfig.restartPolicy, .init())
        XCTAssertEqual(request.labels, ["stead.service": "custom-1"])

        // Ничего лишнего: параметров нет — ключей нет.
        XCTAssertNil(request.hostname)
        XCTAssertNil(request.healthcheck)
        XCTAssertNil(request.cmd)
        XCTAssertNil(request.entrypoint)
        XCTAssertNil(request.workingDir)
        XCTAssertNil(request.user)
        XCTAssertNil(request.hostConfig.capAdd)
        XCTAssertNil(request.hostConfig.dns)
        XCTAssertNil(request.hostConfig.nanoCPUs)

        // По умолчанию — обычная сеть docker: сеть не задаём, как раньше.
        XCTAssertNil(request.hostConfig.networkMode)
        XCTAssertNil(request.networkingConfig)
    }

    // MARK: - Сеть

    func testGroupMembersJoinTheirGroupNetworkWithNameAsAlias() throws {
        let spec = ContainerCreateSpec(
            image: "memos:latest",
            name: "memos-1a2b3c",
            groupNetwork: "stead-g1a2b3c4d",
            ports: [try PortMapping.parse("8082:80")]
        )
        let request = try spec.request()

        XCTAssertEqual(request.hostConfig.networkMode, "stead-g1a2b3c4d")
        let endpoint = try XCTUnwrap(request.networkingConfig?.endpoints["stead-g1a2b3c4d"])
        XCTAssertEqual(endpoint.aliases, ["memos-1a2b3c"])
        // Порты на телефон пробрасываются и в сети группы: внешний доступ цел.
        XCTAssertEqual(request.hostConfig.portBindings["80/tcp"]?.first?.hostPort, "8082")
    }

    func testContainerOutsideAGroupStaysOnTheUsualNetwork() throws {
        let request = try ContainerCreateSpec(
            image: "busybox",
            name: "busybox-1a2b"
        ).request()
        XCTAssertNil(request.hostConfig.networkMode)
        XCTAssertNil(request.networkingConfig)
    }

    func testHostModeDoesNotPublishPorts() throws {
        let options = ContainerOptions(network: "host")
        let request = try ContainerCreateSpec(
            image: "app:1",
            name: "app-1",
            groupNetwork: "stead-g1a2b3c4d",
            ports: [try PortMapping.parse("8082:80")],
            options: options
        ).request()

        XCTAssertEqual(request.hostConfig.networkMode, "host")
        // Docker отверг бы порт-маппинг в сети среды: в тело он не попадает.
        XCTAssertTrue(request.hostConfig.portBindings.isEmpty)
        XCTAssertTrue(request.exposedPorts.isEmpty)
        // Имени в сети нет: DNS-записи создавать негде.
        XCTAssertNil(request.networkingConfig)
    }

    func testBridgeModeKeepsPortsAndHasNoAliases() throws {
        let request = try ContainerCreateSpec(
            image: "app:1",
            name: "app-1",
            groupNetwork: "stead-g1a2b3c4d",
            ports: [try PortMapping.parse("8082:80")],
            options: ContainerOptions(network: "bridge")
        ).request()

        XCTAssertEqual(request.hostConfig.networkMode, "bridge")
        XCTAssertNil(request.networkingConfig)
        XCTAssertEqual(request.hostConfig.portBindings["80/tcp"]?.first?.hostPort, "8082")
    }

    /// Ключи в теле — как их ждёт API: `NetworkMode` в `HostConfig`,
    /// `NetworkingConfig.EndpointsConfig.<сеть>.Aliases` в корне.
    func testNetworkJSONShape() throws {
        let request = try ContainerCreateSpec(
            image: "memos:latest",
            name: "memos",
            options: ContainerOptions(network: "host")
        ).request()
        let json = try JSONEncoder().encode(request)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let host = try XCTUnwrap(object["HostConfig"] as? [String: Any])
        XCTAssertEqual(host["NetworkMode"] as? String, "host")
        XCTAssertNil(object["NetworkingConfig"])

        let joined = try ContainerCreateSpec(
            image: "memos:latest",
            name: "memos",
            groupNetwork: "stead-g1a2b3c4d"
        ).request()
        let joinedJSON = try JSONEncoder().encode(joined)
        let joinedObject = try XCTUnwrap(JSONSerialization.jsonObject(with: joinedJSON) as? [String: Any])
        let networking = try XCTUnwrap(joinedObject["NetworkingConfig"] as? [String: Any])
        let endpoints = try XCTUnwrap(networking["EndpointsConfig"] as? [String: Any])
        let group = try XCTUnwrap(endpoints["stead-g1a2b3c4d"] as? [String: Any])
        XCTAssertEqual(group["Aliases"] as? [String], ["memos"])
    }

    func testNoPortsMeansNoExposedPorts() throws {
        let request = try ContainerCreateSpec(image: "redis").request()
        XCTAssertTrue(request.exposedPorts.isEmpty)
        XCTAssertTrue(request.hostConfig.portBindings.isEmpty)
        XCTAssertNil(request.hostConfig.memoryBytes)
    }

    // MARK: - Где какой ключ

    func testRootParametersGoToRoot() throws {
        let options = ContainerOptions(
            hostname: "mail.local",
            user: "1000:1000",
            workdir: "/app",
            entrypoint: "/bin/sh -c",
            cmd: "echo hello world"
        )
        let request = try ContainerCreateSpec(image: "app:1", options: options).request()

        XCTAssertEqual(request.hostname, "mail.local")
        XCTAssertEqual(request.user, "1000:1000")
        XCTAssertEqual(request.workingDir, "/app")
        XCTAssertEqual(request.entrypoint, ["/bin/sh", "-c"])
        XCTAssertEqual(request.cmd, ["echo", "hello", "world"])
    }

    func testHostConfigParametersGoToHostConfig() throws {
        let options = ContainerOptions(
            capAdd: ["NET_ADMIN"],
            capDrop: ["NET_RAW"],
            privileged: true,
            securityOpt: ["no-new-privileges"],
            readOnlyRootfs: true,
            dns: ["1.1.1.1"],
            dnsSearch: ["example.local"],
            dnsOptions: ["ndots:2"],
            extraHosts: ["db:192.168.1.10"],
            initProcess: true,
            stopSignal: "SIGINT",
            tmpfs: ["/tmp:size=64m"],
            ulimits: ["nofile=1024:2048"],
            sysctls: ["net.ipv4.ip_forward=1"]
        )
        let host = try ContainerCreateSpec(image: "app:1", options: options).request().hostConfig

        XCTAssertEqual(host.capAdd, ["NET_ADMIN"])
        XCTAssertEqual(host.capDrop, ["NET_RAW"])
        XCTAssertEqual(host.privileged, true)
        XCTAssertEqual(host.securityOpt, ["no-new-privileges"])
        XCTAssertEqual(host.readOnlyRootfs, true)
        XCTAssertEqual(host.dns, ["1.1.1.1"])
        XCTAssertEqual(host.dnsSearch, ["example.local"])
        XCTAssertEqual(host.dnsOptions, ["ndots:2"])
        XCTAssertEqual(host.extraHosts, ["db:192.168.1.10"])
        XCTAssertEqual(host.initProcess, true)
        XCTAssertEqual(host.stopSignal, "SIGINT")
        XCTAssertEqual(host.tmpfs, ["/tmp": "size=64m"])
        XCTAssertEqual(host.ulimits, [UlimitSpec(name: "nofile", soft: 1024, hard: 2048)])
        XCTAssertEqual(host.sysctls, ["net.ipv4.ip_forward": "1"])
    }

    func testLimitsAreConvertedToAPINumbers() throws {
        let options = ContainerOptions(cpus: "0.5", pidsLimit: 200, shmSize: "64m")
        let host = try ContainerCreateSpec(image: "app:1", options: options).request().hostConfig

        XCTAssertEqual(host.nanoCPUs, 500_000_000)
        XCTAssertEqual(host.pidsLimit, 200)
        XCTAssertEqual(host.shmSizeBytes, 64 * 1024 * 1024)
    }

    func testRestartPolicyIsBuiltFromOptions() throws {
        let options = ContainerOptions(restart: "on-failure:3")
        let policy = try ContainerCreateSpec(image: "app:1", options: options).request().hostConfig.restartPolicy
        XCTAssertEqual(policy.name, "on-failure")
        XCTAssertEqual(policy.maximumRetryCount, 3)
    }

    func testHealthcheckBecomesAPIShape() throws {
        let options = ContainerOptions(
            health: .init(command: "curl -f http://localhost/", interval: "30s", timeout: "5s", retries: 3)
        )
        let health = try XCTUnwrap(
            ContainerCreateSpec(image: "app:1", options: options).request().healthcheck
        )
        XCTAssertEqual(health.test, ["CMD-SHELL", "curl -f http://localhost/"])
        XCTAssertEqual(health.intervalNanoseconds, 30_000_000_000)
        XCTAssertEqual(health.timeoutNanoseconds, 5_000_000_000)
        XCTAssertEqual(health.retries, 3)
    }

    // MARK: - Незаданное — отсутствует

    func testUnsetParametersAreAbsentFromJSON() throws {
        let request = try ContainerCreateSpec(
            image: "nginx",
            options: ContainerOptions(dns: ["1.1.1.1"])
        ).request()
        let data = try JSONEncoder().encode(request)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let host = try XCTUnwrap(json["HostConfig"] as? [String: Any])

        XCTAssertEqual(host["Dns"] as? [String], ["1.1.1.1"])
        // Пустые списки и nil-ы не отправляем: движок должен получить ровно
        // то, что просили.
        for key in ["CapAdd", "CapDrop", "SecurityOpt", "DnsSearch", "DnsOptions", "ExtraHosts",
                    "Tmpfs", "Ulimits", "Sysctls", "Privileged", "ReadonlyRootfs", "Init",
                    "StopSignal", "NanoCpus", "PidsLimit", "ShmSize"] {
            XCTAssertNil(host[key], "ключ \(key) не должен появляться без значения")
        }
        XCTAssertNil(json["Hostname"])
        XCTAssertNil(json["Healthcheck"])
        XCTAssertNil(json["Cmd"])
        XCTAssertNil(json["Entrypoint"])
        XCTAssertNil(json["WorkingDir"])
        XCTAssertNil(json["User"])
    }

    // MARK: - Проверка до демона

    func testBadOptionFailsBeforeTheRequest() {
        let spec = ContainerCreateSpec(image: "app:1", options: ContainerOptions(cpus: "12xx"))
        XCTAssertThrowsError(try spec.request()) { error in
            guard case .badValue(let option, _, _)? = error as? ContainerOptionError else {
                return XCTFail("ожидали отказ по параметру, пришло: \(error)")
            }
            XCTAssertEqual(option.key, "container.param.cpus.title")
        }
    }

    func testAlwaysRestartIsRejected() {
        let spec = ContainerCreateSpec(image: "app:1", options: ContainerOptions(restart: "always"))
        XCTAssertThrowsError(try spec.request())
    }

    // MARK: - Порты

    func testUDPPortsAreNotPublishedAsTCP() throws {
        let spec = ContainerCreateSpec(
            image: "app:1",
            ports: [try PortMapping.parse("5353:53/udp"), try PortMapping.parse("8082:80")]
        )
        let request = try spec.request()
        XCTAssertEqual(request.exposedPorts.keys.sorted(), ["80/tcp"])
        XCTAssertEqual(request.hostConfig.portBindings.keys.sorted(), ["80/tcp"])
    }
}
