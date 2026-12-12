// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Число в диалоге должно согласовываться со словом: «2 контейнера», не
/// «2 контейнер» и не «2 контейнеров».
final class RussianPluralTests: XCTestCase {
    private func container(_ n: Int) -> String {
        RussianPlural.form(n, one: "контейнер", few: "контейнера", many: "контейнеров")
    }

    func testSingular() {
        XCTAssertEqual(container(1), "контейнер")
        XCTAssertEqual(container(21), "контейнер")
        XCTAssertEqual(container(101), "контейнер")
    }

    func testFew() {
        XCTAssertEqual(container(2), "контейнера")
        XCTAssertEqual(container(3), "контейнера")
        XCTAssertEqual(container(4), "контейнера")
        XCTAssertEqual(container(22), "контейнера")
    }

    func testMany() {
        XCTAssertEqual(container(0), "контейнеров")
        XCTAssertEqual(container(5), "контейнеров")
        XCTAssertEqual(container(11), "контейнеров")
        XCTAssertEqual(container(12), "контейнеров")
        XCTAssertEqual(container(14), "контейнеров")
        XCTAssertEqual(container(28), "контейнеров")
    }
}
