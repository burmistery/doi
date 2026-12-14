// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Порядок карточек: сохранение, перетаскивание, сброс.
///
/// Это единственное место, где «что стало после перетаскивания» видно без
/// телефона — `List.onMove` на хосте не нажать.
final class ServiceOrderTests: XCTestCase {
    private let ids = ["a", "b", "c", "d"]

    // MARK: - Применение сохранённого порядка

    func testSavedOrderWins() {
        XCTAssertEqual(
            ServiceOrderRules.arranging(["a", "b", "c"], by: ["c", "a", "b"]),
            ["c", "a", "b"]
        )
    }

    func testNewCardGoesToTheEnd() {
        // Порядок сохранён, новый контейнер появился позже — он в конце, а
        // ручной порядок остальных не поехал.
        XCTAssertEqual(
            ServiceOrderRules.arranging(["a", "b", "c", "fresh"], by: ["b", "a", "c"]),
            ["b", "a", "c", "fresh"]
        )
    }

    func testRemovedCardDoesNotShiftTheRest() {
        // «b» удалили: список пришёл без него, порядок остальных сохранён.
        XCTAssertEqual(
            ServiceOrderRules.arranging(["a", "c", "d"], by: ["b", "a", "c", "d"]),
            ["a", "c", "d"]
        )
    }

    func testEmptySavedOrderKeepsIncomingOrder() {
        // Сортировка включена — порядок диктует список, а не пустой массив.
        XCTAssertEqual(ServiceOrderRules.arranging(["c", "a"], by: []), ["c", "a"])
    }

    func testSavedOrderIgnoresDuplicatesAndStrangers() {
        XCTAssertEqual(
            ServiceOrderRules.arranging(["a", "b"], by: ["zzz", "b", "b", "a"]),
            ["b", "a"]
        )
    }

    // MARK: - Перетаскивание в списке

    func testMoveUpTwoPositions() {
        // «d» подняли на две позиции: это сценарий 1 из проверки на устройстве.
        let moved = ServiceOrderRules.moved(ids, id: "d", by: -2)
        XCTAssertEqual(moved, ["a", "d", "b", "c"])
    }

    func testMoveDownOnePosition() {
        XCTAssertEqual(ServiceOrderRules.moved(ids, id: "a", by: 1), ["b", "a", "c", "d"])
    }

    func testMoveAtEdgesIsNoOp() {
        XCTAssertEqual(ServiceOrderRules.moved(ids, id: "a", by: -1), ids)
        XCTAssertEqual(ServiceOrderRules.moved(ids, id: "d", by: 1), ids)
        XCTAssertEqual(ServiceOrderRules.moved(ids, id: "unknown", by: 1), ids)
        XCTAssertEqual(ServiceOrderRules.moved(ids, id: "b", by: 0), ids)
    }

    func testOnMoveDownMatchesSwiftUI() {
        // `List.onMove` вниз: элемент 0 на позицию 2 — он встаёт между «b» и «c».
        XCTAssertEqual(
            ServiceOrderRules.moved(ids, fromOffsets: IndexSet(integer: 0), toOffset: 2),
            ["b", "a", "c", "d"]
        )
        // На позицию 3 — после «c».
        XCTAssertEqual(
            ServiceOrderRules.moved(ids, fromOffsets: IndexSet(integer: 0), toOffset: 3),
            ["b", "c", "a", "d"]
        )
    }

    func testOnMoveUpMatchesSwiftUI() {
        // Элемент 3 на позицию 1 — встаёт вторым.
        XCTAssertEqual(
            ServiceOrderRules.moved(ids, fromOffsets: IndexSet(integer: 3), toOffset: 1),
            ["a", "d", "b", "c"]
        )
    }

    func testOnMoveToTheEndAndToTheStart() {
        XCTAssertEqual(
            ServiceOrderRules.moved(ids, fromOffsets: IndexSet(integer: 0), toOffset: 4),
            ["b", "c", "d", "a"]
        )
        XCTAssertEqual(
            ServiceOrderRules.moved(ids, fromOffsets: IndexSet(integer: 3), toOffset: 0),
            ["d", "a", "b", "c"]
        )
    }

    func testOnMoveSeveralRows() {
        XCTAssertEqual(
            ServiceOrderRules.moved(ids, fromOffsets: IndexSet([0, 1]), toOffset: 4),
            ["c", "d", "a", "b"]
        )
    }

    func testOnMoveIgnoresOutOfRange() {
        XCTAssertEqual(
            ServiceOrderRules.moved(ids, fromOffsets: IndexSet(integer: 9), toOffset: 0),
            ids
        )
        XCTAssertEqual(
            ServiceOrderRules.moved(ids, fromOffsets: IndexSet(), toOffset: 2),
            ids
        )
        // destination за пределами списка — обрезаем, а не падаем.
        XCTAssertEqual(
            ServiceOrderRules.moved(ids, fromOffsets: IndexSet(integer: 1), toOffset: 99),
            ["a", "c", "d", "b"]
        )
    }

    // MARK: - Сохранение и сброс

    func testAutomaticIsNotManual() {
        XCTAssertFalse(ServiceOrder.automatic.manual)
        XCTAssertTrue(ServiceOrder.automatic.ids.isEmpty)
    }

    func testOrderRoundTripsThroughJSON() throws {
        let order = ServiceOrder(ids: ["b", "a"], manual: true)
        let data = try JSONEncoder().encode(order)
        let restored = try JSONDecoder().decode(ServiceOrder.self, from: data)
        XCTAssertEqual(restored, order)
    }

    func testResetDropsManualFlag() {
        var order = ServiceOrder(ids: ["b", "a"], manual: true)
        // «Сортировать по имени»: ручной порядок сбрасывается целиком, иначе
        // после следующего запуска приложения он бы вернулся.
        order = .automatic
        XCTAssertEqual(order, ServiceOrder(ids: [], manual: false))
    }

    // MARK: - Группы

    func testMemberMovesInsideGroup() throws {
        let groups = [ServiceGroup(id: "g1", name: "Сайты", color: .blue, memberIDs: ["a", "b", "c"])]
        let moved = try ServiceGroupRules.moving("c", by: -2, in: "g1", groups: groups)
        XCTAssertEqual(moved[0].memberIDs, ["c", "a", "b"])
    }

    func testMovingUnknownGroupThrows() {
        XCTAssertThrowsError(
            try ServiceGroupRules.moving("a", by: 1, in: "nope", groups: [])
        ) { error in
            XCTAssertEqual(error as? ServiceGroupError, .groupNotFound)
        }
    }

    func testRemovingFromGroupReturnsCardToList() {
        let groups = [
            ServiceGroup(id: "g1", name: "Сайты", color: .blue, memberIDs: ["a", "b"]),
            ServiceGroup(id: "g2", name: "Базы", color: .teal, memberIDs: ["c"])
        ]
        let result = ServiceGroupRules.removing(["b"], in: groups)
        XCTAssertEqual(result[0].memberIDs, ["a"])
        XCTAssertEqual(result[1].memberIDs, ["c"])
    }

    func testRemovingKeepsEmptyGroup() {
        let groups = [ServiceGroup(id: "g1", name: "Сайты", color: .blue, memberIDs: ["a"])]
        XCTAssertEqual(ServiceGroupRules.removing(["a"], in: groups)[0].memberIDs, [])
        XCTAssertEqual(ServiceGroupRules.removing(["a"], in: groups).count, 1)
    }

    func testAddingMovesBetweenGroupsAndIgnoresRepeat() throws {
        // Правило «контейнер в одной группе» и no-op при повторном броске на
        // свою же группу — то, что должно быть видно без устройства.
        let groups = [
            ServiceGroup(id: "g1", name: "Сайты", color: .blue, memberIDs: ["a", "b"]),
            ServiceGroup(id: "g2", name: "Базы", color: .teal, memberIDs: ["c"])
        ]
        let first = try ServiceGroupRules.adding(["c"], to: "g1", in: groups)
        XCTAssertEqual(first[0].memberIDs, ["a", "b", "c"])
        XCTAssertEqual(first[1].memberIDs, [])

        let repeated = try ServiceGroupRules.adding(["a"], to: "g1", in: first)
        XCTAssertEqual(repeated[0].memberIDs, ["a", "b", "c"], "повторный бросок в свою группу — no-op")
    }
}

/// Что уходит наружу при перетаскивании карточки в другое приложение.
final class ServiceShareTests: XCTestCase {
    func testAddressOfPublishedPort() {
        XCTAssertEqual(
            ServiceShare.address(port: 8080, host: "192.168.1.5"),
            "http://192.168.1.5:8080"
        )
    }

    func testNoNetworkMeansNoPayload() {
        // Без адреса телефона отдавать нечего: loopback чужому приложению не нужен.
        XCTAssertNil(ServiceShare.address(port: 8080, host: nil))
        XCTAssertNil(ServiceShare.address(port: 8080, host: ""))
        XCTAssertNil(ServiceShare.address(port: 8080, host: "   "))
    }

    func testNoPortMeansNoPayload() {
        XCTAssertNil(ServiceShare.address(port: nil, host: "192.168.1.5"))
        XCTAssertNil(ServiceShare.address(port: 0, host: "192.168.1.5"))
        XCTAssertNil(ServiceShare.address(port: 70000, host: "192.168.1.5"))
    }

    func testAddressTrimsHost() {
        XCTAssertEqual(
            ServiceShare.address(port: 3000, host: " 10.0.0.2 "),
            "http://10.0.0.2:3000"
        )
    }

    func testPayloadIsPlainText() {
        // NSItemProvider собирается из строки — тип обязан быть текстовым,
        // иначе «Заметки» и мессенджеры не покажут адрес.
        XCTAssertEqual(ServiceShare.textTypeIdentifier, "public.plain-text")
    }
}
