// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import SteadCore

/// The seam between the UI and the virtual machine.
///
/// The real implementation lives in `QEMUEngineHost` and binds to the embedded
/// QEMU build; previews and unit tests use ``StubEngineHost``. Everything the UI
/// needs — start, stop, restart with new resources, container operations — goes
/// through this protocol so the rest of the app stays testable on a Mac or on
/// Linux without a device.
protocol EngineHosting: Sendable {
    func start(budget: SectionBudget) async throws
    func stop() async throws
    func restart(budget: SectionBudget, cpus: Int) async throws
    func containers() async throws -> [ContainerSummary]

    /// Создаёт и запускает контейнер из каталога. Возвращает его id.
    func startService(image: String, name: String, ports: [PortMapping], memoryMB: Int) async throws -> String

    /// Пробрасывает порт гостя в loopback приложения: `127.0.0.1:hostPort`.
    func publish(hostPort: Int, containerPort: Int) async throws

    /// Останавливает и удаляет контейнер.
    func removeService(containerID: String) async throws
}

/// Pretends to boot. Used by previews and by the Linux test suite.
struct StubEngineHost: EngineHosting {
    func start(budget: SectionBudget) async throws {}
    func stop() async throws {}
    func restart(budget: SectionBudget, cpus: Int) async throws {}
    func containers() async throws -> [ContainerSummary] { [] }
    func startService(image: String, name: String, ports: [PortMapping], memoryMB: Int) async throws -> String {
        "stub-\(name)"
    }
    func publish(hostPort: Int, containerPort: Int) async throws {}
    func removeService(containerID: String) async throws {}
}
