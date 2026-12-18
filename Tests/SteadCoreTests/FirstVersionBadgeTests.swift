// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

final class FirstVersionBadgeTests: XCTestCase {
    func testMajorVersionParsing() {
        XCTAssertEqual(FirstVersionBadge.majorVersion("1"), 1)
        XCTAssertEqual(FirstVersionBadge.majorVersion("1.0"), 1)
        XCTAssertEqual(FirstVersionBadge.majorVersion("1.9.3"), 1)
        XCTAssertEqual(FirstVersionBadge.majorVersion("2.0"), 2)
        XCTAssertEqual(FirstVersionBadge.majorVersion("0.5"), 0)
        XCTAssertNil(FirstVersionBadge.majorVersion(""))
        XCTAssertNil(FirstVersionBadge.majorVersion("  "))
        XCTAssertNil(FirstVersionBadge.majorVersion("x.y"))
        XCTAssertNil(FirstVersionBadge.majorVersion(".1"))
    }

    func testAppStoreReceiptDetection() {
        let appStore = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/abc/StoreKit/receipt")
        let sandbox = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/abc/StoreKit/sandboxReceipt")
        XCTAssertTrue(FirstVersionBadge.isAppStoreBuild(receiptURL: appStore, fileExists: { _ in true }))
        XCTAssertFalse(FirstVersionBadge.isAppStoreBuild(receiptURL: appStore, fileExists: { _ in false }))
        XCTAssertFalse(FirstVersionBadge.isAppStoreBuild(receiptURL: sandbox, fileExists: { _ in true }))
        XCTAssertFalse(FirstVersionBadge.isAppStoreBuild(receiptURL: nil, fileExists: { _ in true }))
    }

    func testOnlyAppStoreBuildOfMajorOneMarks() {
        XCTAssertTrue(FirstVersionBadge.shouldMark(appStoreBuild: true, marketingVersion: "1.0"))
        XCTAssertTrue(FirstVersionBadge.shouldMark(appStoreBuild: true, marketingVersion: "1.9.3"))
        // Установившие сразу 2.x иконку не получают.
        XCTAssertFalse(FirstVersionBadge.shouldMark(appStoreBuild: true, marketingVersion: "2.0"))
        // До v1 (текущая 0.x) — не ставим.
        XCTAssertFalse(FirstVersionBadge.shouldMark(appStoreBuild: true, marketingVersion: "0.5"))
        // Тестовые сборки (TestFlight/песочница/сборка из xtool) отметку не ставят.
        XCTAssertFalse(FirstVersionBadge.shouldMark(appStoreBuild: false, marketingVersion: "1.0"))
        // Уже поставленная отметка не пересчитывается.
        XCTAssertFalse(FirstVersionBadge.shouldMark(appStoreBuild: true, marketingVersion: "1.0", alreadyMarked: true))
        // Нечитаемая версия — fail closed.
        XCTAssertFalse(FirstVersionBadge.shouldMark(appStoreBuild: true, marketingVersion: ""))
        XCTAssertFalse(FirstVersionBadge.shouldMark(appStoreBuild: true, marketingVersion: "1.x"))
    }
}
