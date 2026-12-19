import XCTest
@testable import SteadCore

final class ContainerRunOptionsTests: XCTestCase {
    private func validate(
        entrypoint: [String]? = nil,
        hostname: String? = nil,
        workingDir: String? = nil,
        extraHosts: [String] = [],
        dns: [String] = [],
        dnsSearch: [String] = [],
        dnsOptions: [String] = [],
        capAdd: [String] = [],
        capDrop: [String] = [],
        devices: [ContainerDevice] = [],
        pidsLimit: Int? = nil,
        ulimits: [ContainerUlimit] = [],
        memoryLimitMB: Int? = nil,
        memorySwapMB: Int? = nil,
        cpuShares: Int? = nil,
        stopSignal: String? = nil,
        stopTimeout: Int? = nil,
        healthcheck: ContainerHealthcheck? = nil,
        ipcMode: String? = nil,
        pidMode: String? = nil,
        networkMode: String? = nil,
        groupID: String? = nil
    ) -> String? {
        ContainerRunRules.validationError(
            entrypoint: entrypoint,
            hostname: hostname,
            workingDir: workingDir,
            extraHosts: extraHosts,
            dns: dns,
            dnsSearch: dnsSearch,
            dnsOptions: dnsOptions,
            capAdd: capAdd,
            capDrop: capDrop,
            devices: devices,
            pidsLimit: pidsLimit,
            ulimits: ulimits,
            memoryLimitMB: memoryLimitMB,
            memorySwapMB: memorySwapMB,
            cpuShares: cpuShares,
            stopSignal: stopSignal,
            stopTimeout: stopTimeout,
            healthcheck: healthcheck,
            ipcMode: ipcMode,
            pidMode: pidMode,
            networkMode: networkMode,
            groupID: groupID
        )
    }

    func testValidationAcceptsFullDockerRunOptions() {
        XCTAssertNil(validate(
            entrypoint: ["/docker-entrypoint.sh", "nginx"],
            hostname: "web-1.example",
            workingDir: "/srv/app",
            extraHosts: ["db:172.20.0.3", "v6:::1"],
            dns: ["1.1.1.1", "2606:4700:4700::1111"],
            dnsSearch: ["example.com", "local."],
            dnsOptions: ["ndots:2", "edns0"],
            capAdd: ["NET_ADMIN", "CAP_SYS_NICE"],
            capDrop: ["CAP_NET_RAW", "ALL"],
            devices: [
                ContainerDevice(hostPath: "/dev/null"),
                ContainerDevice(hostPath: "/dev/zero", containerPath: "/dev/custom-zero", permissions: "rm"),
            ],
            pidsLimit: 256,
            ulimits: [
                ContainerUlimit(name: "nofile", soft: 1024, hard: 4096),
                ContainerUlimit(name: "nproc", soft: 100, hard: 100),
            ],
            memoryLimitMB: 256,
            memorySwapMB: 512,
            cpuShares: 512,
            stopSignal: "TERM",
            stopTimeout: 30,
            healthcheck: ContainerHealthcheck(
                test: ["CMD-SHELL", "wget -q -O /dev/null http://127.0.0.1/ || exit 1"],
                intervalSeconds: 30,
                timeoutSeconds: 5,
                retries: 3,
                startPeriodSeconds: 10
            )
        ))
        XCTAssertNil(validate(memoryLimitMB: 256, memorySwapMB: -1))
        XCTAssertNil(validate(normalized: ()))
        XCTAssertNil(validate(ipcMode: "private", pidMode: "private", networkMode: "bridge"))
        XCTAssertNil(validate(ipcMode: "", pidMode: "", networkMode: "front", groupID: "front"))
        XCTAssertNotNil(validate(ipcMode: "host"))
        XCTAssertNotNil(validate(pidMode: "host"))
        XCTAssertNotNil(validate(networkMode: "host"))
        XCTAssertNotNil(validate(networkMode: "host", groupID: "front"))
        let all = ContainerRunRules.unsupportedFlagErrors(
            ipcMode: "host",
            pidMode: "host",
            networkMode: "host",
            groupID: nil
        )
        XCTAssertEqual(all.count, 3)
        XCTAssertTrue(all.contains { $0.contains("--ipc=host") })
        XCTAssertTrue(all.contains { $0.contains("--pid=host") })
        XCTAssertTrue(all.contains { $0.contains("--network=host") && $0.contains("вне группы") })
    }

    private func validate(normalized: Void) -> String? {
        validate(healthcheck: ContainerHealthcheck(test: ["NONE"]))
    }

    func testValidationRejectsBadValues() {
        XCTAssertNotNil(validate(hostname: "bad host"))
        XCTAssertNotNil(validate(hostname: "-bad"))
        XCTAssertNotNil(validate(workingDir: "relative/path"))
        XCTAssertNotNil(validate(extraHosts: ["без-адреса"]))
        XCTAssertNotNil(validate(extraHosts: ["db:not-an-ip"]))
        XCTAssertNotNil(validate(dns: ["nameserver", "1.1.1.1"]))
        XCTAssertNotNil(validate(dns: ["999.1.1.1"]))
        XCTAssertNotNil(validate(dnsSearch: ["bad domain"]))
        XCTAssertNotNil(validate(dnsOptions: ["bad option"]))
        XCTAssertNotNil(validate(capAdd: ["CAP_DOES_NOT_EXIST"]))
        XCTAssertNotNil(validate(capDrop: ["BAD CAP"]))
        XCTAssertNotNil(validate(devices: [ContainerDevice(hostPath: "/etc/passwd")]))
        XCTAssertNotNil(validate(devices: [
            ContainerDevice(hostPath: "/dev/null"),
            ContainerDevice(hostPath: "/dev/null"),
        ]))
        XCTAssertNotNil(validate(devices: [ContainerDevice(hostPath: "/dev/zero", permissions: "rwx")]))
        XCTAssertNotNil(validate(devices: [ContainerDevice(hostPath: "/dev/zero", containerPath: "dev/zero")]))
        XCTAssertNotNil(validate(pidsLimit: 0))
        XCTAssertNotNil(validate(pidsLimit: 5_000_000))
        XCTAssertNotNil(validate(ulimits: [ContainerUlimit(name: "nonsense", soft: 1, hard: 1)]))
        XCTAssertNotNil(validate(ulimits: [ContainerUlimit(name: "nofile", soft: 10, hard: 5)]))
        XCTAssertNotNil(validate(ulimits: [
            ContainerUlimit(name: "nofile", soft: 1, hard: 2),
            ContainerUlimit(name: "NOFILE", soft: 1, hard: 2),
        ]))
        XCTAssertNotNil(validate(memorySwapMB: 512))
        XCTAssertNotNil(validate(memoryLimitMB: 512, memorySwapMB: 256))
        XCTAssertNotNil(validate(memoryLimitMB: 512, memorySwapMB: 0))
        XCTAssertNotNil(validate(cpuShares: 1))
        XCTAssertNotNil(validate(cpuShares: 262_145))
        XCTAssertNotNil(validate(stopSignal: "SIGBOGUS"))
        XCTAssertNotNil(validate(stopSignal: "999"))
        XCTAssertNotNil(validate(stopTimeout: 301))
        XCTAssertNotNil(validate(stopTimeout: -1))
        XCTAssertNotNil(validate(healthcheck: ContainerHealthcheck(test: [])))
        XCTAssertNotNil(validate(healthcheck: ContainerHealthcheck(test: ["RUN", "true"])))
        XCTAssertNotNil(validate(healthcheck: ContainerHealthcheck(test: ["CMD"])))
        XCTAssertNotNil(validate(healthcheck: ContainerHealthcheck(test: ["CMD-SHELL", "true", "extra"])))
        XCTAssertNotNil(validate(healthcheck: ContainerHealthcheck(test: ["NONE", "x"])))
        XCTAssertNotNil(validate(healthcheck: ContainerHealthcheck(
            test: ["CMD", "true"], intervalSeconds: 0
        )))
        XCTAssertNotNil(validate(healthcheck: ContainerHealthcheck(
            test: ["CMD", "true"], retries: 0
        )))
        XCTAssertNotNil(validate(entrypoint: ["", "nginx"]))
    }

    func testSignalAndCapabilityNormalization() {
        XCTAssertEqual(ContainerRunRules.normalizedCapability("CAP_NET_ADMIN"), "NET_ADMIN")
        XCTAssertEqual(ContainerRunRules.normalizedCapability(" net_admin "), "NET_ADMIN")
        XCTAssertEqual(ContainerRunRules.normalizedCapability("all"), "ALL")
        XCTAssertNil(ContainerRunRules.normalizedCapability("CAP- NET"))
        XCTAssertEqual(ContainerRunRules.normalizedSignal("term"), "SIGTERM")
        XCTAssertEqual(ContainerRunRules.normalizedSignal("SIGKILL"), "SIGKILL")
        XCTAssertEqual(ContainerRunRules.normalizedSignal("15"), "15")
        XCTAssertNil(ContainerRunRules.normalizedSignal("65"))
        XCTAssertNil(ContainerRunRules.normalizedSignal("SIGNOPE"))
    }

    func testLocalContainerAndRecipeRoundTripRunOptions() throws {
        let health = ContainerHealthcheck(
            test: ["CMD", "/bin/check"],
            intervalSeconds: 15,
            timeoutSeconds: 4,
            retries: 4,
            startPeriodSeconds: 3
        )
        let container = LocalContainer(
            name: "web",
            imageReference: "nginx:alpine",
            command: ["nginx"],
            arguments: ["-g", "daemon off;"],
            environment: ["A=1"],
            shmSizeBytes: 128 * 1_048_576,
            state: .pending,
            mounts: [ContainerMount(volumeName: "site", containerPath: "/usr/share/nginx/html")],
            ports: [PortMapping(hostPort: nil, containerPort: 80), PortMapping(hostPort: 8080, containerPort: 443)],
            lanAccess: true,
            restartPolicy: ContainerRestartPolicy(mode: .onFailure, maxRetries: 2),
            memoryLimitMB: 256,
            nanoCpus: 500_000_000,
            user: "1000:1000",
            privileged: false,
            labels: ["tier": "web"],
            groupID: "front",
            logConfig: ContainerLogConfig(driver: "json-file", maxSize: "10m", maxFile: 3),
            entrypoint: ["/docker-entrypoint.sh", "nginx"],
            hostname: "web-1",
            workingDir: "/srv/app",
            extraHosts: ["db:10.0.0.5"],
            dns: ["1.1.1.1"],
            dnsSearch: ["example.com"],
            dnsOptions: ["ndots:2"],
            capAdd: ["NET_ADMIN"],
            capDrop: ["NET_RAW"],
            devices: [ContainerDevice(hostPath: "/dev/null")],
            readonlyRootfs: true,
            pidsLimit: 128,
            ulimits: [ContainerUlimit(name: "nofile", soft: 1024, hard: 2048)],
            memorySwapMB: 512,
            cpuShares: 256,
            stopSignal: "SIGINT",
            stopTimeout: 20,
            healthcheck: health,
            initProcess: true,
            exposedPorts: [
                PortMapping(hostPort: nil, containerPort: 8080, protocol: "tcp"),
                PortMapping(hostPort: nil, containerPort: 5353, protocol: "udp"),
            ],
            tty: true,
            ipcMode: "private",
            pidMode: "private",
            networkMode: "bridge"
        )
        let data = try JSONEncoder().encode(container)
        let decoded = try JSONDecoder().decode(LocalContainer.self, from: data)
        XCTAssertEqual(decoded, container)

        let recipe = ContainerRecipe(container: container)
        let encoded = try recipe.encode()
        let parsed = try ContainerRecipe.parse(from: encoded)
        let restored = parsed.containers[0].makeLocalContainer(group: "front")
        XCTAssertEqual(restored.entrypoint, container.entrypoint)
        XCTAssertEqual(restored.hostname, container.hostname)
        XCTAssertEqual(restored.workingDir, container.workingDir)
        XCTAssertEqual(restored.extraHosts, container.extraHosts)
        XCTAssertEqual(restored.dns, container.dns)
        XCTAssertEqual(restored.dnsSearch, container.dnsSearch)
        XCTAssertEqual(restored.dnsOptions, container.dnsOptions)
        XCTAssertEqual(restored.capAdd, container.capAdd)
        XCTAssertEqual(restored.capDrop, container.capDrop)
        XCTAssertEqual(restored.devices, container.devices)
        XCTAssertEqual(restored.readonlyRootfs, container.readonlyRootfs)
        XCTAssertEqual(restored.pidsLimit, container.pidsLimit)
        XCTAssertEqual(restored.ulimits, container.ulimits)
        XCTAssertEqual(restored.memorySwapMB, container.memorySwapMB)
        XCTAssertEqual(restored.cpuShares, container.cpuShares)
        XCTAssertEqual(restored.stopSignal, container.stopSignal)
        XCTAssertEqual(restored.stopTimeout, container.stopTimeout)
        XCTAssertEqual(restored.healthcheck, container.healthcheck)
        XCTAssertEqual(restored.initProcess, true)
        XCTAssertEqual(restored.exposedPorts, container.exposedPorts)
        XCTAssertEqual(restored.tty, true)
        XCTAssertEqual(restored.ipcMode, "private")
        XCTAssertEqual(restored.pidMode, "private")
        XCTAssertEqual(restored.networkMode, "bridge")
        XCTAssertNil(ContainerRunRules.exposeValidationError(container.exposedPorts))
        XCTAssertNotNil(ContainerRunRules.exposeValidationError([
            PortMapping(hostPort: 8080, containerPort: 80, protocol: "tcp"),
        ]))
        XCTAssertNotNil(ContainerRunRules.exposeValidationError([
            PortMapping(hostPort: nil, containerPort: 0, protocol: "tcp"),
        ]))
        XCTAssertNotNil(ContainerRunRules.exposeValidationError([
            PortMapping(hostPort: nil, containerPort: 80, protocol: "sctp"),
        ]))
        XCTAssertNotNil(ContainerRunRules.exposeValidationError([
            PortMapping(hostPort: nil, containerPort: 80, protocol: "tcp"),
            PortMapping(hostPort: nil, containerPort: 80, protocol: "TCP"),
        ]))
    }

    func testOldContainerJSONWithoutNewFieldsGetsDefaults() throws {
        let json = """
        {"id":"11111111-1111-1111-1111-111111111111","name":"old","imageReference":"nginx",
         "command":[],"arguments":[],"environment":[],"state":"exited","createdAt":0,
         "mounts":[],"ports":[],"lanAccess":false,
         "restartPolicy":{"mode":"no","maxRetries":0},"user":"","privileged":false,"labels":{},
         "logConfig":{"driver":"json-file"}}
        """
        let decoded = try JSONDecoder().decode(LocalContainer.self, from: Data(json.utf8))
        XCTAssertNil(decoded.entrypoint)
        XCTAssertNil(decoded.hostname)
        XCTAssertNil(decoded.workingDir)
        XCTAssertEqual(decoded.extraHosts, [])
        XCTAssertEqual(decoded.dns, [])
        XCTAssertEqual(decoded.dnsSearch, [])
        XCTAssertEqual(decoded.dnsOptions, [])
        XCTAssertEqual(decoded.capAdd, [])
        XCTAssertEqual(decoded.capDrop, [])
        XCTAssertEqual(decoded.devices, [])
        XCTAssertFalse(decoded.readonlyRootfs)
        XCTAssertNil(decoded.pidsLimit)
        XCTAssertEqual(decoded.ulimits, [])
        XCTAssertNil(decoded.memorySwapMB)
        XCTAssertNil(decoded.cpuShares)
        XCTAssertNil(decoded.stopSignal)
        XCTAssertNil(decoded.stopTimeout)
        XCTAssertNil(decoded.healthcheck)
        XCTAssertFalse(decoded.initProcess)
        XCTAssertEqual(decoded.exposedPorts, [])
        XCTAssertFalse(decoded.tty)
        XCTAssertNil(decoded.ipcMode)
        XCTAssertNil(decoded.pidMode)
        XCTAssertNil(decoded.networkMode)
    }

    func testGroupLanAccessDefaultsAndPriority() throws {
        let legacy = try JSONDecoder().decode(
            LocalGroup.self,
            from: Data("{\"name\":\"front\",\"createdAt\":0}".utf8)
        )
        XCTAssertFalse(legacy.lanAccess)
        let enabled = LocalGroup(name: "front", lanAccess: true)
        let disabled = LocalGroup(name: "front", lanAccess: false)
        XCTAssertTrue(ContainerNetworkAccess.effective(individual: false, group: enabled))
        XCTAssertTrue(ContainerNetworkAccess.effective(individual: true, group: disabled))
        XCTAssertFalse(ContainerNetworkAccess.effective(individual: false, group: disabled))
        XCTAssertFalse(ContainerNetworkAccess.effective(individual: false, group: nil))
        let data = try JSONEncoder().encode(enabled)
        XCTAssertTrue(try JSONDecoder().decode(LocalGroup.self, from: data).lanAccess)
    }
}
