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
}

/// Pretends to boot. Used by previews and by the Linux test suite.
struct StubEngineHost: EngineHosting {
    func start(budget: SectionBudget) async throws {}
    func stop() async throws {}
    func restart(budget: SectionBudget, cpus: Int) async throws {}
    func containers() async throws -> [ContainerSummary] { [] }
}
