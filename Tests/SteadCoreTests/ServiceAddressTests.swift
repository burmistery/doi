// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class ServiceAddressTests: XCTestCase {
    func testLoopbackIgnoresNetwork() {
        XCTAssertEqual(ServiceAddress.loopback(port: 8080), "http://127.0.0.1:8080")
    }

    func testExternalUsesPhoneAddress() {
        XCTAssertEqual(
            ServiceAddress.external(port: 8080, host: "192.168.1.7"),
            "http://192.168.1.7:8080"
        )
    }

    func testExternalFallsBackToLoopbackWithoutNetwork() {
        XCTAssertEqual(ServiceAddress.external(port: 8080, host: nil), "http://127.0.0.1:8080")
        XCTAssertEqual(ServiceAddress.external(port: 8080, host: ""), "http://127.0.0.1:8080")
    }

    func testExternalHostPresence() {
        XCTAssertTrue(ServiceAddress.hasExternalHost("192.168.1.7"))
        XCTAssertFalse(ServiceAddress.hasExternalHost(nil))
        XCTAssertFalse(ServiceAddress.hasExternalHost(""))
    }

    func testLoopbackDetection() {
        XCTAssertTrue(ServiceAddress.isLoopback("127.0.0.1"))
        XCTAssertTrue(ServiceAddress.isLoopback("LocalHost"))
        XCTAssertTrue(ServiceAddress.isLoopback("[::1]"))
        XCTAssertFalse(ServiceAddress.isLoopback("192.168.1.7"))
        XCTAssertFalse(ServiceAddress.isLoopback("example.com"))
        XCTAssertFalse(ServiceAddress.isLoopback(nil))
        XCTAssertFalse(ServiceAddress.isLoopback(""))
    }
}
