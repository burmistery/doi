// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Одна нормализация ссылок на образ: `nginx` = `nginx:latest` =
/// `docker.io/library/nginx:latest` (`t_322a4e89`).
final class ImageNameTests: XCTestCase {
    private let digest = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

    func testOfficialImageWithoutOwnerGetsLibrary() {
        let name = ImageName.parse("nginx")
        XCTAssertEqual(name?.canonical, "docker.io/library/nginx:latest")
        XCTAssertEqual(name?.display, "nginx:latest")
        XCTAssertEqual(name?.registry, "docker.io")
        XCTAssertEqual(name?.repository, "library/nginx")
        XCTAssertEqual(name?.tag, "latest")
    }

    func testTagIsAddedWhenMissing() {
        XCTAssertEqual(ImageName.parse("codercom/code-server")?.canonical, "docker.io/codercom/code-server:latest")
        XCTAssertEqual(ImageName.parse("codercom/code-server:latest")?.canonical, "docker.io/codercom/code-server:latest")
    }

    func testExplicitRegistryIsKeptButHubAliasesAreOneName() {
        XCTAssertEqual(ImageName.parse("ghcr.io/owner/app")?.canonical, "ghcr.io/owner/app:latest")
        XCTAssertEqual(ImageName.parse("ghcr.io/owner/app")?.display, "ghcr.io/owner/app:latest")
        // `ghcr.io` — не хаб: без владельца префикса `library/` не бывает.
        XCTAssertEqual(ImageName.parse("ghcr.io/app")?.canonical, "ghcr.io/app:latest")
        // Три написания Docker Hub — одно имя.
        for raw in [
            "nginx",
            "nginx:latest",
            "library/nginx",
            "docker.io/nginx",
            "docker.io/library/nginx",
            "docker.io/library/nginx:latest",
            "index.docker.io/library/nginx:latest",
            "registry-1.docker.io/nginx:latest",
        ] {
            XCTAssertEqual(ImageName.parse(raw)?.canonical, "docker.io/library/nginx:latest", raw)
        }
    }

    func testTagSurvivesAndIsNotMistakenForAPort() {
        XCTAssertEqual(ImageName.parse("nginx:alpine")?.canonical, "docker.io/library/nginx:alpine")
        XCTAssertEqual(ImageName.parse("nginx:alpine")?.display, "nginx:alpine")
        // Двоеточие в первом компоненте — порт реестра, а не тег.
        let local = ImageName.parse("127.0.0.1:5000/app")
        XCTAssertEqual(local?.registry, "127.0.0.1:5000")
        XCTAssertEqual(local?.canonical, "127.0.0.1:5000/app:latest")
    }

    func testLocalhostRegistryWithPortIsNotATag() {
        // `localhost:5000/app` — порт реестра, а не тег: без тега это `:latest`.
        let local = ImageName.parse("localhost:5000/app")
        XCTAssertEqual(local?.registry, "localhost:5000")
        XCTAssertEqual(local?.repository, "app")
        XCTAssertEqual(local?.tag, "latest")
        XCTAssertEqual(local?.canonical, "localhost:5000/app:latest")
        XCTAssertEqual(local?.display, "localhost:5000/app:latest")
        XCTAssertTrue(ImageName.same("localhost:5000/app", "localhost:5000/app:latest"))
        XCTAssertFalse(ImageName.same("localhost:5000/app", "localhost:5000/app:1.0"))
        XCTAssertEqual(ImageName.parse("localhost:5000/app:1.0")?.canonical, "localhost:5000/app:1.0")
        XCTAssertEqual(ImageName.parse("localhost:5000/app@\(digest)")?.canonical, "localhost:5000/app@\(digest)")
    }

    func testDigestReference() {
        let name = ImageName.parse("nginx@\(digest)")
        XCTAssertEqual(name?.canonical, "docker.io/library/nginx@\(digest)")
        XCTAssertEqual(name?.display, "nginx@\(digest)")
        XCTAssertEqual(ImageName.digest(in: "nginx@\(digest)"), digest)
        XCTAssertNil(ImageName.digest(in: "nginx:latest"))
    }

    func testRepositoryIsLowercasedButTagIsNot() {
        XCTAssertEqual(ImageName.parse("Nginx")?.canonical, "docker.io/library/nginx:latest")
        XCTAssertEqual(ImageName.parse("nginx:ALPINE")?.tag, "ALPINE")
    }

    func testNotAnImageName() {
        XCTAssertNil(ImageName.parse(""))
        XCTAssertNil(ImageName.parse("   "))
        XCTAssertNil(ImageName.parse("my image"))
        XCTAssertNil(ImageName.parse("nginx@latest"))
    }

    func testKeyIsTheCanonicalAndFallsBackToTheRawString() {
        XCTAssertEqual(ImageName.key(" nginx "), "docker.io/library/nginx:latest")
        XCTAssertEqual(ImageName.key("my image"), "my image")
        XCTAssertEqual(ImageName.keys(["nginx", "nginx:latest", "docker.io/library/nginx:latest"]).count, 1)
    }

    func testSameImageIsOneImage() {
        XCTAssertTrue(ImageName.same("codercom/code-server", "codercom/code-server:latest"))
        XCTAssertTrue(ImageName.same("nginx", "docker.io/library/nginx:latest"))
        XCTAssertFalse(ImageName.same("nginx", "nginx:alpine"))
        XCTAssertFalse(ImageName.same("ghcr.io/owner/app", "docker.io/owner/app:latest"))
    }

    func testDisplayIsOneAgreedSpellingForOneImage() {
        // Один образ — одна подпись, чем бы его ни назвали.
        let spellings = ["nginx", "nginx:latest", "docker.io/library/nginx:latest"]
        XCTAssertEqual(Set(spellings.map(ImageName.display(of:))), ["nginx:latest"])
    }
}
