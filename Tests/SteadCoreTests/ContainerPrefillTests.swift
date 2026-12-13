// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Форма нового контейнера заполняется по элементу списка образов — без движка.
///
/// Дефект, который закрывается (`t_692c789a`): «Открыл раздел образов, нажал
/// создать контейнер — не произошло автозаполнение имени образа, пока не
/// запустилась среда». Имя и тег известны из списка, поэтому подстановка —
/// чистая функция над элементом списка: ей не нужны ни состояние среды, ни
/// ответ демона.
final class ContainerPrefillTests: XCTestCase {

    // MARK: - Поле «Образ»

    func testDockerHubPrefixIsStrippedAndTagKept() {
        XCTAssertEqual(ContainerPrefill.short("docker.io/library/nginx:alpine"), "nginx:alpine")
        XCTAssertEqual(ContainerPrefill.short("docker.io/bitnami/redis:7"), "bitnami/redis:7")
    }

    func testMissingTagBecomesLatest() {
        XCTAssertEqual(ContainerPrefill.short("nginx"), "nginx:latest")
        XCTAssertEqual(ContainerPrefill.short("ghcr.io/acme/app"), "ghcr.io/acme/app:latest")
    }

    func testRegistryHostStays() {
        XCTAssertEqual(ContainerPrefill.short("ghcr.io/acme/app:1.2.3"), "ghcr.io/acme/app:1.2.3")
        // Порт реестра — не тег.
        XCTAssertEqual(ContainerPrefill.short("registry:5000/app"), "registry:5000/app:latest")
    }

    func testDanglingImageGivesID() {
        let summary = ImageSummary(id: "sha256:abc", repoTags: ["<none>:<none>"], sizeBytes: 1)
        XCTAssertEqual(ContainerPrefill.image(from: summary), "sha256:abc")
    }

    func testFirstUsableTagOfImageSummary() {
        let summary = ImageSummary(
            id: "sha256:abc",
            repoTags: ["<none>:<none>", "docker.io/library/redis:7"],
            sizeBytes: 42
        )
        XCTAssertEqual(ContainerPrefill.image(from: summary), "redis:7")
    }

    // MARK: - Короткая ссылка вне поля формы

    /// Подпись образа на экранах: реестр снят, тег не дописан — строка говорит
    /// только то, что лежит в списке.
    func testDisplayStripsHubPrefixAndKeepsTagAsIs() {
        XCTAssertEqual(ContainerPrefill.display("docker.io/library/nginx"), "nginx")
        XCTAssertEqual(ContainerPrefill.display("docker.io/bitnami/redis:7"), "bitnami/redis:7")
        XCTAssertEqual(ContainerPrefill.display("ghcr.io/acme/app:1.2.3"), "ghcr.io/acme/app:1.2.3")
        // Висячий образ показывается как есть: пустая подпись читается как
        // пропавшая строка, а решает про `<none>` вызывающий.
        XCTAssertEqual(ContainerPrefill.display("<none>:<none>"), "<none>:<none>")
    }

    /// Баннер скачивания: узкая строка, длинный адрес режется до имени образа.
    func testBannerCutsLongRegistryPath() {
        XCTAssertEqual(ContainerPrefill.banner("docker.io/library/nginx:alpine"), "nginx:alpine")
        XCTAssertEqual(ContainerPrefill.banner("nginx:alpine"), "nginx:alpine")
        XCTAssertEqual(
            ContainerPrefill.banner("registry.example.com:5000/team/service:1"),
            "service:1"
        )
    }

    // MARK: - Форма без движка

    /// Заполненная форма сохраняется локально: черновик не ходит в движок.
    func testFilledFormSavesWithoutEngine() throws {
        let summary = ImageSummary(
            id: "sha256:abc",
            repoTags: ["docker.io/library/nginx:alpine"],
            sizeBytes: 1
        )
        let draft = ServiceDraft(image: ContainerPrefill.image(from: summary))
        let service = try draft.makeService(id: "custom-1")
        XCTAssertEqual(service.image, "nginx:alpine")
        XCTAssertTrue(service.resolvedName.hasPrefix("nginx"))
    }

    /// Тот же путь, что у шторки: «Создать контейнер» на открытом образе даёт
    /// ссылку с тегом в поле, а не пустую строку.
    func testFieldIsFilledFromSelectedImage() {
        let summary = ImageSummary(
            id: "sha256:abc",
            repoTags: ["docker.io/library/postgres:16"],
            sizeBytes: 1
        )
        XCTAssertFalse(ContainerPrefill.image(from: summary).isEmpty)
        XCTAssertEqual(ContainerPrefill.image(from: summary), "postgres:16")
    }
}
