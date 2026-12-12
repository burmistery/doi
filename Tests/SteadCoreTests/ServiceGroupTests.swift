// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class ServiceGroupTests: XCTestCase {
    private func group(
        _ id: String,
        _ name: String,
        color: GroupColor = .blue,
        members: [String] = []
    ) -> ServiceGroup {
        ServiceGroup(id: id, name: name, color: color, memberIDs: members)
    }

    // MARK: - Формат файла

    func testGroupRoundTripJSON() throws {
        let original = ServiceGroup(
            id: "group-1",
            name: "Стек",
            color: .teal,
            memberIDs: ["custom-a", "custom-b"]
        )
        let data = try JSONEncoder().encode([original])
        let decoded = try JSONDecoder().decode([ServiceGroup].self, from: data)
        XCTAssertEqual(decoded, [original])
        XCTAssertEqual(decoded.first?.color, .teal)
        XCTAssertEqual(decoded.first?.memberIDs, ["custom-a", "custom-b"])
    }

    // MARK: - Цвет

    func testNewGroupsGetDistinctColors() {
        var groups: [ServiceGroup] = []
        for index in 1...3 {
            groups.append(group("g\(index)", "Группа \(index)", color: GroupColor.next(taken: groups.map { $0.color })))
        }
        XCTAssertEqual(Set(groups.map { $0.color }).count, 3, "три группы подряд не должны делить цвет")
    }

    func testPaletteRepeatsOnlyWhenFull() {
        let taken = GroupColor.allCases
        let next = GroupColor.next(taken: taken + taken)
        XCTAssertEqual(next, GroupColor.allCases.first, "при занятой палитре цвета идут по кругу")
    }

    // MARK: - Имя

    func testEmptyNameIsRejected() {
        XCTAssertThrowsError(try ServiceGroupRules.validateName("   ", groups: [])) { error in
            XCTAssertEqual(error as? ServiceGroupError, .emptyName)
        }
    }

    func testDuplicateNameIsRejectedCaseInsensitively() throws {
        let existing = [group("g1", "Стек")]
        XCTAssertThrowsError(try ServiceGroupRules.validateName("стек", groups: existing)) { error in
            XCTAssertEqual(error as? ServiceGroupError, .nameTaken("Стек"))
        }
        XCTAssertEqual(try ServiceGroupRules.validateName("Стек", groups: existing, ignoringID: "g1"), "Стек")
    }

    func testNameIsTrimmedAndLimited() throws {
        XCTAssertEqual(try ServiceGroupRules.validateName("  Стек  ", groups: []), "Стек")
        let long = String(repeating: "я", count: 60)
        XCTAssertEqual(
            try ServiceGroupRules.validateName(long, groups: []).count,
            ServiceGroupRules.maxNameLength
        )
    }

    // MARK: - Состав

    func testAddingKeepsOrderAndDeduplicates() throws {
        let groups = [group("g1", "Стек")]
        let one = try ServiceGroupRules.adding(["a", "b", "c"], to: "g1", in: groups)
        XCTAssertEqual(one[0].memberIDs, ["a", "b", "c"])
        let again = try ServiceGroupRules.adding(["b"], to: "g1", in: one)
        XCTAssertEqual(again[0].memberIDs, ["a", "b", "c"], "повторное добавление ничего не меняет")
    }

    func testServiceMovesToAnotherGroup() throws {
        let groups = [
            group("g1", "Первая", members: ["a", "b"]),
            group("g2", "Вторая", members: ["c"])
        ]
        let moved = try ServiceGroupRules.adding(["b"], to: "g2", in: groups)
        XCTAssertEqual(moved.first { $0.id == "g1" }?.memberIDs, ["a"])
        XCTAssertEqual(moved.first { $0.id == "g2" }?.memberIDs, ["c", "b"])
    }

    func testAddingToUnknownGroupFails() {
        XCTAssertThrowsError(try ServiceGroupRules.adding(["a"], to: "nope", in: [])) { error in
            XCTAssertEqual(error as? ServiceGroupError, .groupNotFound)
        }
    }

    func testPruningDropsMissingServicesButKeepsEmptyGroup() {
        let groups = [group("g1", "Стек", members: ["a", "b", "c"]), group("g2", "Пустая", members: ["z"])]
        let pruned = ServiceGroupRules.pruned(groups, existingServiceIDs: ["a", "c"])
        XCTAssertEqual(pruned.first { $0.id == "g1" }?.memberIDs, ["a", "c"])
        XCTAssertEqual(pruned.first { $0.id == "g2" }?.memberIDs, [])
        XCTAssertEqual(pruned.count, 2, "пустая группа не исчезает сама")
    }
}
