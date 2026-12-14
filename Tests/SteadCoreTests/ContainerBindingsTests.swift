// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Устаревшие привязки после сброса `docker-data.img` не действуют, но файл
/// привязок не переписывается: следующий запуск сервиса создаёт контейнер
/// заново и обновляет запись.
final class ContainerBindingsTests: XCTestCase {
    private func container(_ id: String) -> ContainerSummary {
        ContainerSummary(
            id: id,
            names: ["stead-demo"],
            image: "nginx:alpine",
            state: .exited
        )
    }

    func testLiveBindingStays() {
        let containers = [container("c-live")]
        let bindings = ["svc-a": "c-live", "svc-b": "c-gone"]
        XCTAssertEqual(
            ContainerBindings.live(bindings, containers: containers),
            ["svc-a": "c-live"]
        )
        XCTAssertEqual(
            ContainerBindings.staleServiceIDs(bindings, containers: containers),
            ["svc-b"]
        )
        XCTAssertTrue(ContainerBindings.isLive("c-live", in: containers))
        XCTAssertFalse(ContainerBindings.isLive("c-gone", in: containers))
    }

    func testAfterResetAllBindingsAreStaleAndIgnored() {
        let bindings = ["svc-a": "c-1", "svc-b": "c-2"]
        XCTAssertTrue(ContainerBindings.live(bindings, containers: []).isEmpty)
        XCTAssertEqual(
            ContainerBindings.staleServiceIDs(bindings, containers: []),
            ["svc-a", "svc-b"]
        )
    }
}
