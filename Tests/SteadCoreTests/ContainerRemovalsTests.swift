// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Удалённый контейнер не возвращается снимком, пришедшим с опозданием —
/// ни в список, ни в кэш, ни в расчёт портов (`t_b2002cb4`).
final class ContainerRemovalsTests: XCTestCase {
    private func container(_ id: String, port: Int) -> ContainerSummary {
        ContainerSummary(
            id: id,
            names: ["/\(id)"],
            image: "nginx",
            state: .running,
            publicPorts: [port]
        )
    }

    /// Опрос гостя ушёл до удаления и вернулся после: карточка с портом не
    /// появляется снова.
    func testLateSnapshotDoesNotBringDeletedContainerBack() {
        var removals = ContainerRemovals()
        removals.mark("c1")

        let late = removals.filter([container("c1", port: 5230), container("c2", port: 8080)])
        XCTAssertEqual(late.map(\.id), ["c2"])
        XCTAssertTrue(PortOccupancy(containers: late).isFree(5230))
    }

    /// Демон подтвердил отсутствие — отметка снимается сама, набор не растёт.
    func testMarkIsDroppedWhenDaemonConfirmsRemoval() {
        var removals = ContainerRemovals()
        removals.mark("c1")

        _ = removals.filter([container("c1", port: 5230)])
        XCTAssertTrue(removals.contains("c1"))

        _ = removals.filter([container("c2", port: 8080)])
        XCTAssertFalse(removals.contains("c1"))
    }

    /// Удаление не удалось — отметку снимаем, иначе карточка живого контейнера
    /// исчезла бы навсегда.
    func testFailedRemovalUnmarksTheContainer() {
        var removals = ContainerRemovals()
        removals.mark("c1")
        removals.unmark("c1")

        let fetched = removals.filter([container("c1", port: 5230)])
        XCTAssertEqual(fetched.map(\.id), ["c1"])
        XCTAssertTrue(PortOccupancy(containers: fetched).occupiedPorts.contains(5230))
    }

    /// Кэш списка на диске подчиняется тому же правилу: после перезапуска
    /// приложения удалённый контейнер не всплывает из файла.
    func testCachedListHidesRemovedContainer() {
        let removals = ContainerRemovals(["c1"])
        let cached = removals.filter(cached: [container("c1", port: 5230)])
        XCTAssertTrue(cached.isEmpty)
    }

    /// Пустые id не отмечаем: отметка «ничего» скрывала бы слишком много.
    func testEmptyIdentifierIsIgnored() {
        var removals = ContainerRemovals()
        removals.mark("")
        XCTAssertTrue(removals.ids.isEmpty)
    }
}
