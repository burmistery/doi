import XCTest
import DockerAPIKit
@testable import SteadCore

final class ContainerModelTests: XCTestCase {
    func testDecodesOldContainerWithoutNewFields() throws {
        let json = """
        {"id":"old-id","name":"legacy","imageReference":"nginx:alpine","command":["nginx"],
         "arguments":[],"environment":[],"containerPort":80,"hostPort":8080,
         "state":"exited","createdAt":0}
        """
        let container = try JSONDecoder().decode(LocalContainer.self, from: Data(json.utf8))
        XCTAssertEqual(container.name, "legacy")
        XCTAssertEqual(container.effectivePorts, [PortMapping(hostPort: 8080, containerPort: 80, protocol: "tcp")])
        // Старая запись без lanAccess мигрирует в выключенный доступ из сети.
        XCTAssertFalse(container.lanAccess)
        XCTAssertFalse(container.autoStart)
        XCTAssertEqual(container.restartPolicy, ContainerRestartPolicy(mode: .no, maxRetries: 0))
        XCTAssertEqual(container.mounts, [])
        XCTAssertEqual(container.labels, [:])
        XCTAssertEqual(container.logConfig, ContainerLogConfig())
    }

    func testRoundTripWithAllFields() throws {
        let original = LocalContainer(
            name: "web",
            imageReference: "nginx:alpine",
            command: ["nginx"],
            arguments: ["-g", "daemon off;"],
            environment: ["A=1"],
            containerPort: 80,
            hostPort: 8080,
            shmSizeBytes: 128 << 20,
            mounts: [ContainerMount(volumeName: "data", containerPath: "/data", readOnly: true)],
            ports: [
                PortMapping(hostPort: 8080, containerPort: 80, protocol: "tcp"),
                PortMapping(hostPort: 8443, containerPort: 443, protocol: "tcp"),
            ],
            lanAccess: false,
            autoStart: true,
            restartPolicy: ContainerRestartPolicy(mode: .onFailure, maxRetries: 3),
            memoryLimitMB: 256,
            nanoCpus: 500_000_000,
            user: "1000:1000",
            privileged: true,
            labels: ["com.example.role": "web"],
            groupID: "group-1",
            logConfig: ContainerLogConfig(driver: "json-file", maxSize: "10m", maxFile: 3)
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(LocalContainer.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.effectivePorts.count, 2)
        XCTAssertEqual(decoded.logConfig.maxFile, 3)
    }

    func testPortValidationRejectsBadPortsAndReserved() {
        let reserved: Set<Int> = [23750, 2375]
        XCTAssertNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 8080, containerPort: 80)],
            reservedPorts: reserved
        ))
        XCTAssertNotNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 80, containerPort: 80)],
            reservedPorts: reserved
        ))
        XCTAssertNotNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 23750, containerPort: 80)],
            reservedPorts: reserved
        ))
        XCTAssertNotNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 2375, containerPort: 80)],
            reservedPorts: reserved,
            reservedDescription: "2375–2377, 23750–23752"
        ))
        XCTAssertNotNil(ContainerPortRules.validationError(
            ports: [
                PortMapping(hostPort: 8080, containerPort: 80),
                PortMapping(hostPort: 8080, containerPort: 81),
            ],
            reservedPorts: reserved
        ))
        XCTAssertNotNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 8080, containerPort: 80, protocol: "udp")],
            reservedPorts: reserved
        ))
        XCTAssertNotNil(ContainerPortRules.validationError(
            ports: [PortMapping(hostPort: 8080, containerPort: 70000)],
            reservedPorts: reserved
        ))
    }

    func testPortConflictsBetweenContainers() {
        let messages = ContainerPortRules.conflicts(
            ports: [PortMapping(hostPort: 8080, containerPort: 80)],
            against: [
                (id: "a", name: "web", ports: [PortMapping(hostPort: 8080, containerPort: 80)]),
                (id: "b", name: "api", ports: [PortMapping(hostPort: 9090, containerPort: 90)]),
            ]
        )
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages[0].contains("web"))
        XCTAssertTrue(messages[0].contains("8080"))
        let excluded = ContainerPortRules.conflicts(
            ports: [PortMapping(hostPort: 8080, containerPort: 80)],
            against: [(id: "a", name: "web", ports: [PortMapping(hostPort: 8080, containerPort: 80)])],
            excludingID: "a"
        )
        XCTAssertTrue(excluded.isEmpty)
    }

    func testStartConflictUsesRunningContainers() {
        let running = DockerContainer(
            id: "cid", names: ["/web"], image: "nginx", state: "running",
            ports: [DockerPort(privatePort: 80, publicPort: 8080, type: "tcp")]
        )
        let stopped = DockerContainer(
            id: "old", names: ["/old"], image: "nginx", state: "exited",
            ports: [DockerPort(privatePort: 80, publicPort: 9090, type: "tcp")]
        )
        let occupied = ContainerPortRules.occupiedHostPorts(containers: [running, stopped])
        XCTAssertEqual(occupied.count, 1)
        XCTAssertEqual(occupied[0].name, "web")
        let conflict = ContainerPortRules.startConflict(
            ports: [PortMapping(hostPort: 8080, containerPort: 80)],
            occupied: occupied
        )
        XCTAssertEqual(conflict, "порт 8080 уже занят контейнером «web»")
        XCTAssertNil(ContainerPortRules.startConflict(
            ports: [PortMapping(hostPort: 9090, containerPort: 80)],
            occupied: occupied
        ))
    }

    func testPendingDeletesDecodesOldQueueAndKeepsNewFields() throws {
        let old = try JSONDecoder().decode(
            PendingDeletes.self,
            from: Data(#"{"containerIDs":["c1"],"imageReferences":["alpine"]}"#.utf8)
        )
        XCTAssertEqual(old.containerIDs, ["c1"])
        XCTAssertTrue(old.removeVolumes.isEmpty)
        XCTAssertTrue(old.renames.isEmpty)

        let pending = PendingDeletes(
            containerIDs: ["c1"],
            imageReferences: [],
            removeVolumes: ["c1"],
            renames: [PendingRename(containerID: "c2", name: "new-name")]
        )
        let decoded = try JSONDecoder().decode(PendingDeletes.self, from: JSONEncoder().encode(pending))
        XCTAssertEqual(decoded, pending)
        XCTAssertFalse(decoded.isEmpty)
        XCTAssertTrue(PendingDeletes().isEmpty)
    }
}
