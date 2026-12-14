// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class EngineStateTests: XCTestCase {
    func testColdBootPath() throws {
        var machine = EngineStateMachine()
        XCTAssertEqual(machine.state, .stopped)
        try machine.apply(.prepare)
        XCTAssertEqual(machine.state, .preparing)
        try machine.apply(.booted)
        XCTAssertEqual(machine.state, .booting)
        try machine.apply(.booted)
        XCTAssertEqual(machine.state, .ready)
        XCTAssertTrue(machine.isRunning)
    }

    func testPauseAndResume() throws {
        var machine = EngineStateMachine(state: .ready)
        try machine.apply(.pause)
        XCTAssertEqual(machine.state, .paused)
        try machine.apply(.resume)
        XCTAssertEqual(machine.state, .ready)
    }

    func testInvalidTransitionThrows() {
        var machine = EngineStateMachine(state: .stopped)
        XCTAssertThrowsError(try machine.apply(.booted))
        XCTAssertEqual(machine.state, .stopped)
    }

    func testFailureKeepsMessageAndAllowsRestart() throws {
        var machine = EngineStateMachine(state: .booting)
        try machine.apply(.fail("dockerd не ответил"))
        XCTAssertEqual(machine.state, .failed)
        XCTAssertEqual(machine.lastError, "dockerd не ответил")
        try machine.apply(.prepare)
        XCTAssertEqual(machine.state, .preparing)
        XCTAssertNil(machine.lastError)
    }
}

final class SnapshotTests: XCTestCase {
    private let fingerprint = RuntimeFingerprint(
        appVersion: "1.0",
        qemuVersion: "9.2.0",
        guestImageDigest: "sha256:abc"
    )

    private func manifest(memory: Int = 2048, cpus: Int = 2) -> SnapshotManifest {
        SnapshotManifest(
            fingerprint: fingerprint,
            memoryMB: memory,
            cpuCount: cpus,
            diskSizeGB: 8,
            createdAt: Date(timeIntervalSince1970: 0),
            valid: true,
            disks: [SnapshotDisk(fileName: "guest.img", format: "raw")]
        )
    }

    func testRestoresWhenEverythingMatches() {
        let decision = SnapshotPolicy.decide(
            snapshot: manifest(),
            currentFingerprint: fingerprint,
            requestedMemoryMB: 2048,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 8,
            currentDisks: [SnapshotDisk(fileName: "guest.img", format: "raw")]
        )
        XCTAssertEqual(decision, .restoreSnapshot)
    }

    func testColdBootWithoutSnapshot() {
        let decision = SnapshotPolicy.decide(
            snapshot: nil,
            currentFingerprint: fingerprint,
            requestedMemoryMB: 2048,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 8,
            currentDisks: [SnapshotDisk(fileName: "guest.img", format: "raw")]
        )
        XCTAssertEqual(decision, .coldBoot(reason: .noSnapshot))
    }

    func testColdBootAfterResourceChange() {
        let decision = SnapshotPolicy.decide(
            snapshot: manifest(memory: 2048),
            currentFingerprint: fingerprint,
            requestedMemoryMB: 3072,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 8,
            currentDisks: [SnapshotDisk(fileName: "guest.img", format: "raw")]
        )
        XCTAssertEqual(decision, .coldBoot(reason: .resourcesChanged))
    }

    func testColdBootAfterAppUpdate() {
        let newer = RuntimeFingerprint(appVersion: "1.1", qemuVersion: "9.2.0", guestImageDigest: "sha256:abc")
        let decision = SnapshotPolicy.decide(
            snapshot: manifest(),
            currentFingerprint: newer,
            requestedMemoryMB: 2048,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 8,
            currentDisks: [SnapshotDisk(fileName: "guest.img", format: "raw")]
        )
        XCTAssertEqual(decision, .coldBoot(reason: .appUpdated))
    }

    /// Снимок без признака готовности не восстанавливается ни при каком
    /// совпадении отпечатка: это состояние, снятое посреди загрузки.
    func testColdBootWhenSnapshotWasNotTakenFromReadyState() {
        var untrusted = manifest()
        untrusted.valid = false
        let decision = SnapshotPolicy.decide(
            snapshot: untrusted,
            currentFingerprint: fingerprint,
            requestedMemoryMB: 2048,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 8,
            currentDisks: [SnapshotDisk(fileName: "guest.img", format: "raw")]
        )
        XCTAssertEqual(decision, .coldBoot(reason: .snapshotInvalid))
    }

    /// Другой набор дисков — восстанавливаться не на чем.
    func testColdBootWhenDiskSetChanged() {
        let decision = SnapshotPolicy.decide(
            snapshot: manifest(),
            currentFingerprint: fingerprint,
            requestedMemoryMB: 2048,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 8,
            currentDisks: [
                SnapshotDisk(fileName: "guest.img", format: "raw"),
                SnapshotDisk(fileName: "docker-data.img", format: "raw"),
            ]
        )
        XCTAssertEqual(decision, .coldBoot(reason: .disksChanged))
    }
}

final class BudgetTests: XCTestCase {
    func testDefaultGuestMemoryScalesWithDevice() {
        // Бюджет вычитает резерв приложения (384 МБ) и запас (256 МБ) из
        // потолка: 8 ГБ → 1536 − 640 = 896 → шаг 256 = 768 МБ; 6 ГБ → 1200 −
        // 640 = 560 → 512 МБ. Раньше отдавали 2048 МБ — без резерва на QEMU,
        // и гость упирался в jetsam.
        XCTAssertEqual(DeviceProfile.defaultGuestMemoryMB(totalRAMBytes: 8_000_000_000), 768)
        XCTAssertEqual(DeviceProfile.defaultGuestMemoryMB(totalRAMBytes: 6_000_000_000), 512)
        XCTAssertEqual(DeviceProfile.defaultGuestMemoryMB(totalRAMBytes: 4_000_000_000), 512)
    }

    func testDeviceGate() {
        XCTAssertTrue(DeviceProfile(totalRAMBytes: 8_000_000_000, osMajorVersion: 26, modelIdentifier: "iPhone17,2").isSupported)
        XCTAssertFalse(DeviceProfile(totalRAMBytes: 4_000_000_000, osMajorVersion: 26, modelIdentifier: "iPhone12,1").isSupported)
        XCTAssertFalse(DeviceProfile(totalRAMBytes: 8_000_000_000, osMajorVersion: 18, modelIdentifier: "iPhone17,2").isSupported)
    }

    func testFittingAndExceeding() {
        let services: [String: ComposeService] = [
            "db": ComposeService(image: "postgres", memoryLimitBytes: 512_000_000),
            "web": ComposeService(image: "nginx", memoryLimitBytes: 64_000_000)
        ]
        let tight = SectionBudget(guestMemoryMB: 512)
        let verdict = BudgetCalculator.evaluate(services: services, budget: tight)
        guard case .exceeds(let needed, let available, let offenders) = verdict else {
            return XCTFail("ожидалось превышение, получено \(verdict)")
        }
        XCTAssertEqual(needed, 576)
        XCTAssertEqual(available, 256)
        XCTAssertEqual(offenders, ["db"])

        let roomy = SectionBudget(guestMemoryMB: 2048)
        XCTAssertTrue(BudgetCalculator.evaluate(services: services, budget: roomy).isFitting)
    }

    func testServicesWithoutLimitGetDefaultShare() {
        let services = ["a": ComposeService(image: "alpine"), "b": ComposeService(image: "alpine")]
        let verdict = BudgetCalculator.evaluate(
            services: services,
            budget: SectionBudget(guestMemoryMB: 512),
            defaultLimitMB: 128
        )
        guard case .fits(let used, let available) = verdict else {
            return XCTFail("ожидалось, что поместится")
        }
        XCTAssertEqual(used, 256)
        XCTAssertEqual(available, 256)
    }
}
