// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class ServiceIconTests: XCTestCase {
    func testWebImagesGetGlobe() {
        XCTAssertEqual(ServiceIcon.symbol(for: "nginx:alpine"), "globe")
        XCTAssertEqual(ServiceIcon.symbol(for: "docker.io/library/httpd:latest"), "globe")
        XCTAssertEqual(ServiceIcon.kind(for: "excalidraw"), .web)
    }

    func testCodeImagesGetCodeSymbol() {
        XCTAssertEqual(ServiceIcon.symbol(for: "gitea/gitea:latest"), "chevron.left.forwardslash.chevron.right")
        XCTAssertEqual(ServiceIcon.kind(for: "ghcr.io/coder/code-server:latest"), .code)
    }

    func testDatabaseImagesGetCylinder() {
        XCTAssertEqual(ServiceIcon.symbol(for: "postgres:16-alpine"), "cylinder")
        XCTAssertEqual(ServiceIcon.kind(for: "redis:7"), .database)
        XCTAssertEqual(ServiceIcon.kind(for: "docker.io/bitnami/mariadb:11"), .database)
    }

    func testOtherCategories() {
        XCTAssertEqual(ServiceIcon.kind(for: "nextcloud:latest"), .files)
        XCTAssertEqual(ServiceIcon.kind(for: "lscr.io/linuxserver/jellyfin:latest"), .media)
        XCTAssertEqual(ServiceIcon.kind(for: "transmission:4"), .download)
        XCTAssertEqual(ServiceIcon.kind(for: "grafana/grafana:latest"), .monitoring)
        XCTAssertEqual(ServiceIcon.kind(for: "tailscale/tailscale:latest"), .network)
        XCTAssertEqual(ServiceIcon.kind(for: "mailhog/mailhog:latest"), .mail)
        XCTAssertEqual(ServiceIcon.kind(for: "alpine:3.20"), .terminal)
        XCTAssertEqual(ServiceIcon.kind(for: "registry:2"), .registry)
    }

    func testUnknownImageGetsNeutralIcon() {
        XCTAssertEqual(ServiceIcon.kind(for: "myprivate/unknown-app:1"), .generic)
        XCTAssertEqual(ServiceIcon.symbol(for: ""), "shippingbox")
    }

    func testRegistryPortAndDigestDoNotBreakDetection() {
        XCTAssertEqual(ServiceIcon.kind(for: "localhost:5000/library/postgres:16"), .database)
        XCTAssertEqual(
            ServiceIcon.kind(for: "ghcr.io/owner/nginx@sha256:abcdef123456"),
            .web
        )
    }

    func testEveryCategoryHasNonEmptySymbol() {
        for kind in ServiceIcon.Kind.allCases {
            XCTAssertFalse(kind.symbol.isEmpty, "\(kind)")
        }
    }
}
