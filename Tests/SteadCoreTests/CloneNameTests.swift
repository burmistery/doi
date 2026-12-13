// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Имя клона: `<имя>-<id источника>-copy` вместо `nginx-copy` / `nginx-2`.
///
/// Из имени должно быть видно, из какого контейнера сделана копия, а нумерация
/// `-2`, `-3` — оставаться резервом, а не основным путём.
final class CloneNameTests: XCTestCase {
    // MARK: - Помощники

    private func propose(_ root: String, id: String, taken: [String] = []) -> String {
        CloneName.propose(root: root, sourceID: id, taken: Set(taken))
    }

    // MARK: - База

    func testTokenIsLastSegmentOfSourceID() {
        XCTAssertEqual(CloneName.idToken("custom-a3f1abcd"), "a3f1abcd")
        XCTAssertEqual(CloneName.idToken("a3f1abcd"), "a3f1abcd")
        XCTAssertEqual(CloneName.idToken("custom-8E11DC"), "8e11dc")
    }

    func testBaseNameCarriesSourceToken() {
        let name = propose("nginx", id: "custom-a3f1abcd")

        XCTAssertEqual(name, "nginx-a3f1-copy")
        XCTAssertTrue(ServiceDraft.isValidName(name))
    }

    func testTokenStartsAtFourCharactersNotWholeID() {
        // Первые 4 символа целого id у всех пользовательских сервисов — `cust`.
        XCTAssertNotEqual(propose("nginx", id: "custom-a3f1abcd"), "nginx-cust-copy")
        XCTAssertNotEqual(propose("redis", id: "custom-b2c3d4e5"), "redis-cust-copy")
    }

    // MARK: - Совпадение первых символов

    func testPrefixCollisionExtendsToken() {
        XCTAssertEqual(
            propose("nginx", id: "custom-a3f1abcd", taken: ["nginx-a3f1-copy"]),
            "nginx-a3f1a-copy"
        )
        XCTAssertEqual(
            propose("nginx", id: "custom-a3f1abcd", taken: ["nginx-a3f1-copy", "nginx-a3f1a-copy"]),
            "nginx-a3f1ab-copy"
        )
    }

    func testForeignKeyWithSamePrefixKeepsTokenLengthSane() {
        // Чужое имя источника с тем же началом токена не мешает: имя свободно,
        // и токен не обязан удлиняться.
        let name = propose("nginx", id: "custom-a3f1abcd", taken: ["redis-a3f1-copy"])
        let token = name.split(separator: "-")[1]

        XCTAssertEqual(name, "nginx-a3f1-copy")
        XCTAssertGreaterThanOrEqual(token.count, 4)
        XCTAssertLessThanOrEqual(token.count, 8)
    }

    // MARK: - Клон клона

    func testCloneOfCloneDoesNotAccumulateCopy() {
        let sourceID = "custom-a3f1abcd"
        var taken: Set<String> = []
        var names: [String] = []
        var root = "nginx"

        for _ in 0..<3 {
            let name = CloneName.propose(root: root, sourceID: sourceID, taken: taken)
            names.append(name)
            taken.insert(name)
            root = name
        }

        XCTAssertEqual(names, ["nginx-a3f1-copy", "nginx-a3f1a-copy", "nginx-a3f1ab-copy"])
        XCTAssertEqual(Set(names).count, 3)
        for name in names {
            XCTAssertFalse(name.contains("-copy-copy"))
            XCTAssertLessThanOrEqual(name.count, ContainerName.maxLength)
            XCTAssertTrue(ServiceDraft.isValidName(name))
        }
    }

    func testCloneOfCloneShowsClonedServiceID() {
        let root = "nginx-a3f1-copy"
        let taken: Set<String> = ["nginx-a3f1-copy"]

        let name = CloneName.propose(root: root, sourceID: "custom-b2c3d4e5", taken: taken)

        XCTAssertFalse(name.contains("-copy-copy"))
        XCTAssertTrue(name.hasSuffix("-b2c3-copy"), name)
        XCTAssertLessThanOrEqual(name.count, ContainerName.maxLength)
        XCTAssertTrue(ServiceDraft.isValidName(name))
    }

    // MARK: - Длинное имя

    func testLongRootKeepsTailAndFitsLimit() {
        let long = String(repeating: "a", count: ContainerName.maxLength)
        let name = propose(long, id: "custom-a3f1abcd")

        XCTAssertLessThanOrEqual(name.count, ContainerName.maxLength)
        XCTAssertTrue(ServiceDraft.isValidName(name))
        XCTAssertTrue(name.hasSuffix("-a3f1-copy"), name)
        XCTAssertTrue(name.hasPrefix("aaa"), name)
    }

    func testLongRootCutsMiddleNotTail() {
        let long = String(repeating: "x", count: 40) + "-middle-" + String(repeating: "y", count: 15)
        let name = propose(long, id: "custom-a3f1abcd")

        XCTAssertLessThanOrEqual(name.count, ContainerName.maxLength)
        XCTAssertTrue(ServiceDraft.isValidName(name))
        XCTAssertTrue(name.hasPrefix("xxx"), name)
        XCTAssertTrue(name.hasSuffix("-a3f1-copy"), name)
    }

    // MARK: - Резерв

    func testReserveSuffixGoesAfterCopy() {
        let id = "custom-a3f1abcd"
        let taken = [
            "nginx-a3f1-copy",
            "nginx-a3f1a-copy",
            "nginx-a3f1ab-copy",
            "nginx-a3f1abc-copy",
            "nginx-a3f1abcd-copy",
        ]

        let name = propose("nginx", id: id, taken: taken)

        XCTAssertEqual(name, "nginx-a3f1abcd-copy-2")
        XCTAssertTrue(ServiceDraft.isValidName(name))
    }

    func testReserveNeverProducesBareNumber() {
        let taken = Set(["nginx-a3f1-copy", "nginx-a3f1a-copy", "nginx-a3f1ab-copy",
                         "nginx-a3f1abc-copy", "nginx-a3f1abcd-copy", "nginx-a3f1abcd-copy-2"])

        let name = propose("nginx", id: "custom-a3f1abcd", taken: Array(taken))

        XCTAssertEqual(name, "nginx-a3f1abcd-copy-3")
        XCTAssertFalse(name == "nginx-2")
        XCTAssertFalse(name == "nginx-3")
    }

    // MARK: - Старые имена

    func testOldNumberedNameDoesNotBecomeBase() {
        XCTAssertEqual(propose("nginx-2", id: "custom-a3f1abcd"), "nginx-a3f1-copy")
        XCTAssertEqual(propose("nginx-copy-2", id: "custom-a3f1abcd"), "nginx-a3f1-copy")
        XCTAssertEqual(propose("nginx-copy", id: "custom-a3f1abcd"), "nginx-a3f1-copy")
    }

    // MARK: - Чистота корня

    func testDirtyRootIsSanitizedAndReadable() {
        let name = propose("My Nginx: Alpine!", id: "custom-a3f1abcd")

        XCTAssertTrue(ServiceDraft.isValidName(name))
        XCTAssertTrue(name.hasSuffix("-a3f1-copy"), name)
        XCTAssertTrue(name.hasPrefix("mynginx"), name)
    }

    func testEmptyRootFallsBackToContainer() {
        let name = propose("---", id: "custom-a3f1abcd")

        XCTAssertTrue(ServiceDraft.isValidName(name))
        XCTAssertTrue(name.hasSuffix("-a3f1-copy"), name)
    }
}
