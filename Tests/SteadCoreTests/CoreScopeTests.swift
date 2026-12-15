// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class CoreScopeTests: XCTestCase {
    func testCoreKeepsOnlyImagesAndContainersOff() {
        XCTAssertFalse(CoreScope.imagesAndContainersEnabled)
        XCTAssertFalse(CoreScope.temporarySnapshotsEnabled)
        XCTAssertFalse(CoreScope.goldenRecreationEnabled)
    }

    func testOnlyGoldenIsRestorableInCore() {
        XCTAssertTrue(CoreScope.allowsRestore(kind: .golden))
        XCTAssertFalse(CoreScope.allowsRestore(kind: .temporary))
    }

    func testGuestStampHasNoImagesInCore() {
        XCTAssertEqual(CoreScope.guestStamp(guest: "g1", images: "abc"), "g1")
        XCTAssertEqual(CoreScope.guestStamp(guest: "g1", images: nil), "g1")
    }
}
