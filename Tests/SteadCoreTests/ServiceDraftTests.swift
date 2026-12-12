// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class ServiceDraftTests: XCTestCase {
    func testMinimalDraftUsesImageAsTitle() throws {
        let service = try ServiceDraft(image: "nginx:alpine").makeService(id: "custom-1")
        XCTAssertEqual(service.title, "nginx")
        XCTAssertEqual(service.image, "nginx:alpine")
        XCTAssertEqual(service.imageReference, "nginx:alpine")
        XCTAssertEqual(service.origin, .custom)
        XCTAssertEqual(service.ports, [])
        XCTAssertEqual(service.memoryLimitMB, 256)
    }

    func testRegistryPrefixIsApplied() throws {
        let service = try ServiceDraft(image: "nginx:alpine", registry: "mirror.gcr.io")
            .makeService(id: "custom-2")
        XCTAssertEqual(service.imageReference, "mirror.gcr.io/nginx:alpine")
    }

    func testEmptyImageFails() {
        XCTAssertThrowsError(try ServiceDraft(image: "   ").makeService(id: "x")) { error in
            XCTAssertEqual(error as? ServiceDraftError, .emptyImage)
        }
    }

    func testPortsAreValidated() throws {
        let service = try ServiceDraft(image: "nginx", ports: ["8082:80", "  ", "9000:9000"])
            .makeService(id: "x")
        XCTAssertEqual(service.ports, ["8082:80", "9000:9000"])

        XCTAssertThrowsError(try ServiceDraft(image: "nginx", ports: ["8080-8090:80"]).makeService(id: "x"))
        XCTAssertThrowsError(try ServiceDraft(image: "nginx", ports: ["abc:80"]).makeService(id: "x"))
    }

    func testVolumesAreValidated() throws {
        let service = try ServiceDraft(image: "nginx", volumes: ["data:/usr/share/nginx/html"])
            .makeService(id: "x")
        XCTAssertEqual(service.volumes, ["data:/usr/share/nginx/html"])

        XCTAssertThrowsError(try ServiceDraft(image: "nginx", volumes: ["/data"]).makeService(id: "x"))
        XCTAssertThrowsError(try ServiceDraft(image: "nginx", volumes: [":/data"]).makeService(id: "x"))
    }

    func testEnvironmentIsParsed() throws {
        let service = try ServiceDraft(image: "nginx", environment: ["TZ=Europe/Moscow", "EMPTY="])
            .makeService(id: "x")
        XCTAssertEqual(service.environment["TZ"], "Europe/Moscow")
        XCTAssertEqual(service.environment["EMPTY"], "")

        XCTAssertThrowsError(try ServiceDraft(image: "nginx", environment: ["NOEQUALS"]).makeService(id: "x"))
    }

    func testShellCharactersAreTakenLiterally() throws {
        // Docker получает значения массивом строк и ничего не подставляет:
        // `$(whoami)` в переменной — это просто текст, а не команда.
        let service = try ServiceDraft(
            image: "nginx",
            ports: ["8082:80"],
            environment: ["PASSWORD=$(whoami)", "QUOTED=`date`"]
        ).makeService(id: "x")
        XCTAssertEqual(service.environment["PASSWORD"], "$(whoami)")
        XCTAssertEqual(service.environment["QUOTED"], "`date`")
    }

    func testContainerNameIsTakenAsIs() throws {
        let service = try ServiceDraft(image: "nginx:alpine", containerName: " my-nginx ")
            .makeService(id: "custom-1")
        XCTAssertEqual(service.resolvedName, "my-nginx")
    }

    func testDefaultContainerNameIsReadable() throws {
        let service = try ServiceDraft(image: "nginx:alpine").makeService(id: "custom-7d2addb4")
        XCTAssertEqual(service.resolvedName, "nginx-2addb4")
        XCTAssertFalse(service.resolvedName.hasPrefix("stead-"))
    }

    func testContainerNameIsValidated() {
        XCTAssertThrowsError(try ServiceDraft(image: "nginx", containerName: "My Nginx").makeService(id: "x"))
        XCTAssertThrowsError(try ServiceDraft(image: "nginx", containerName: "nginx;rm -rf").makeService(id: "x"))
        XCTAssertThrowsError(try ServiceDraft(image: "nginx", containerName: "-nginx").makeService(id: "x"))
        XCTAssertThrowsError(try ServiceDraft(image: "nginx", containerName: "nginx_верх").makeService(id: "x"))
        XCTAssertNoThrow(try ServiceDraft(image: "nginx", containerName: "nginx_1.0").makeService(id: "x"))
    }

    func testTitleFromImageWithRegistryAndPort() {
        XCTAssertEqual(ServiceDraft.title(from: "ghcr.io/org/app:1.2"), "app")
        XCTAssertEqual(ServiceDraft.title(from: "redis"), "redis")
        XCTAssertEqual(ServiceDraft.title(from: "registry:5000/app"), "app")
    }
}