// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Аварийный флаг `docker load`: по умолчанию выключен, включается только явно.
final class DockerLoadFallbackTests: XCTestCase {
    func testDisabledByDefault() {
        let name = "steady-docker-load-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertFalse(DockerLoadFallback.isEnabled(defaults: defaults))
        defaults.set(true, forKey: DockerLoadFallback.defaultsKey)
        XCTAssertTrue(DockerLoadFallback.isEnabled(defaults: defaults))
    }
}
