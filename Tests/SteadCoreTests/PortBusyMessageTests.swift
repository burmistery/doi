// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Отказ «порт уже занят»: наружу — причина и действие, а не текст демона.
final class PortBusyMessageTests: XCTestCase {
    func testFindsPortInDockerBindMessage() {
        let text = "Bind for 0.0.0.0:8080 failed: port is already allocated"
        XCTAssertEqual(PortBusyMessage.port(in: text), 8080)
    }

    func testFindsPortInListenMessage() {
        let text = "listen tcp [::]:5432: bind: address already in use"
        XCTAssertEqual(PortBusyMessage.port(in: text), 5432)
    }

    func testIgnoresOtherFailures() {
        XCTAssertNil(PortBusyMessage.port(in: "No such image: nginx:alpine"))
        XCTAssertNil(PortBusyMessage.port(in: "port is already allocated"))
        XCTAssertNil(PortBusyMessage.message(for: PortError.notPort))
    }

    func testMessageNamesPortAndAction() throws {
        let error = DockerClientError.unexpectedStatus(
            code: 500,
            message: "Bind for 0.0.0.0:8080 failed: port is already allocated"
        )
        let message = try XCTUnwrap(PortBusyMessage.message(for: error))
        XCTAssertTrue(message.contains("8080"), message)
        XCTAssertTrue(message.contains("уже занят"), message)
        XCTAssertTrue(message.contains("Измените порт"), message)
        // Кода движка в тексте для человека нет — он остаётся в «Подробностях».
        XCTAssertFalse(message.contains("500"), message)
    }

    private enum PortError: Error { case notPort }
}
