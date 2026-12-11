// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class ComposeTests: XCTestCase {
    private let sample = """
    name: shop
    services:
      db:
        image: postgres:${PG_VERSION:-17}-alpine
        environment:
          POSTGRES_PASSWORD: secret
          POSTGRES_DB: shop
        volumes:
          - "db-data:/var/lib/postgresql/data"
        healthcheck:
          test: ["CMD-SHELL", "pg_isready -U postgres"]
          interval: 5s
          retries: 10
      api:
        build:
          context: ./api
          dockerfile: Dockerfile.dev
        depends_on:
          db:
            condition: service_healthy
        ports:
          - "8080:8080"
          - "127.0.0.1:9090:9090/udp"
        deploy:
          resources:
            limits:
              memory: 256M
              cpus: "0.5"
        restart: unless-stopped
        profiles: ["dev"]
    volumes:
      db-data: {}
    """

    func testParsesServicesAndDependencies() throws {
        let result = try ComposeLoader().load(yaml: sample, environment: ["PG_VERSION": "16"])
        XCTAssertEqual(result.file.name, "shop")
        XCTAssertEqual(result.file.services.count, 2)

        let db = try XCTUnwrap(result.file.services["db"])
        XCTAssertEqual(db.image, "postgres:16-alpine")
        XCTAssertEqual(db.environment["POSTGRES_DB"], "shop")
        XCTAssertEqual(db.healthcheck?.test, ["CMD-SHELL", "pg_isready -U postgres"])
        XCTAssertEqual(db.healthcheck?.intervalSeconds, 5)
        XCTAssertEqual(db.healthcheck?.retries, 10)
        XCTAssertEqual(db.volumes.first?.kind, .named("db-data"))
        XCTAssertEqual(db.volumes.first?.containerPath, "/var/lib/postgresql/data")

        let api = try XCTUnwrap(result.file.services["api"])
        XCTAssertEqual(api.build?.context, "./api")
        XCTAssertEqual(api.build?.dockerfile, "Dockerfile.dev")
        XCTAssertEqual(api.dependsOn["db"], .serviceHealthy)
        XCTAssertEqual(api.ports.count, 2)
        XCTAssertEqual(api.ports[0], PortMapping(hostIP: nil, hostPort: 8080, containerPort: 8080))
        XCTAssertEqual(api.ports[1].proto, .udp)
        XCTAssertEqual(api.ports[1].hostIP, "127.0.0.1")
        XCTAssertEqual(api.memoryLimitBytes, 256_000_000)
        XCTAssertEqual(api.cpus, 0.5)
        XCTAssertEqual(api.restart, .unlessStopped)
        XCTAssertEqual(api.profiles, ["dev"])
        XCTAssertEqual(api.command?.first, nil, "command не задан")
    }

    func testDefaultSubstitutionWhenVariableMissing() throws {
        let yaml = """
        services:
          web:
            image: nginx:${TAG:-alpine}
        """
        let result = try ComposeLoader().load(yaml: yaml)
        XCTAssertEqual(result.file.services["web"]?.image, "nginx:alpine")
    }

    func testAnchorsAndMergeKeys() throws {
        let yaml = """
        services:
          base: &base
            image: alpine:3.21
            restart: always
          worker:
            <<: *base
            command: ["/bin/sh", "-c", "echo hi"]
        """
        let result = try ComposeLoader().load(yaml: yaml)
        let worker = try XCTUnwrap(result.file.services["worker"])
        XCTAssertEqual(worker.image, "alpine:3.21")
        XCTAssertEqual(worker.restart, .always)
        XCTAssertEqual(worker.command, ["/bin/sh", "-c", "echo hi"])
    }

    func testUnsupportedKeysAreReported() throws {
        let yaml = """
        services:
          gpu:
            image: alpine
            deploy:
              resources:
                reservations:
                  devices:
                    - driver: nvidia
            user: "1000"
        """
        let result = try ComposeLoader().load(yaml: yaml)
        let keys = result.unsupported.map(\.key)
        XCTAssertTrue(keys.contains("deploy.resources.reservations.devices"), "\(keys)")
        XCTAssertEqual(result.file.services["gpu"]?.user, "1000")
    }

    func testInvalidPortIsAnError() {
        let yaml = """
        services:
          web:
            image: nginx
            ports:
              - "8000-8010:80"
        """
        XCTAssertThrowsError(try ComposeLoader().load(yaml: yaml))
    }

    func testPortConflictsAreDetected() throws {
        let yaml = """
        services:
          a:
            image: nginx
            ports: ["8080:80"]
          b:
            image: nginx
            ports: ["8080:81"]
        """
        let result = try ComposeLoader().load(yaml: yaml)
        let conflicts = PortConflictDetector.find(in: result.file.services)
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts.first?.firstService, "a")
        XCTAssertEqual(conflicts.first?.secondService, "b")
    }

    func testComposeRequiresServicesSection() {
        XCTAssertThrowsError(try ComposeLoader().load(yaml: "version: '3'"))
    }

    func testDotEnvParsing() {
        let env = DotEnv.parse("""
        # comment
        POSTGRES_DB=shop
        export TOKEN="abc # not a comment"
        PLAIN=value # trailing comment
        """)
        XCTAssertEqual(env["POSTGRES_DB"], "shop")
        XCTAssertEqual(env["TOKEN"], "abc # not a comment")
        XCTAssertEqual(env["PLAIN"], "value")
    }
}

final class EnvironmentSubstitutorTests: XCTestCase {
    private let substitutor = EnvironmentSubstitutor(environment: ["SET": "value", "EMPTY": ""])

    func testPlainAndBraced() throws {
        XCTAssertEqual(try substitutor.expand("$SET-${SET}"), "value-value")
    }

    func testDefaultAndAlternative() throws {
        XCTAssertEqual(try substitutor.expand("${MISSING:-fallback}"), "fallback")
        XCTAssertEqual(try substitutor.expand("${MISSING-fallback}"), "fallback")
        XCTAssertEqual(try substitutor.expand("${EMPTY:-fallback}"), "fallback")
        XCTAssertEqual(try substitutor.expand("${EMPTY-fallback}"), "")
        XCTAssertEqual(try substitutor.expand("${SET:+alt}"), "alt")
        XCTAssertEqual(try substitutor.expand("${MISSING+alt}"), "")
    }

    func testRequiredVariableFails() {
        XCTAssertThrowsError(try substitutor.expand("${MISSING:?обязательна}"))
        XCTAssertThrowsError(try substitutor.expand("${EMPTY:?обязательна}"))
        XCTAssertNoThrow(try substitutor.expand("${EMPTY?непустая не требуется}"))
    }

    func testEscapedDollar() throws {
        XCTAssertEqual(try substitutor.expand("$$SET"), "$SET")
    }

    func testUnterminatedBracesFail() {
        XCTAssertThrowsError(try substitutor.expand("${SET"))
    }
}
