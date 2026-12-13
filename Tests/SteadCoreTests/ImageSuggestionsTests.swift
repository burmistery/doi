// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Дефект 1 (`t_f41db789`): предложение скачать образ — производная от
/// состояния. Скачал → удалил образ → предложение вернулось; новый контейнер с
/// тем же образом не добавляет вторую строку.
final class ImageSuggestionsTests: XCTestCase {
    private let web = ImageSuggestions.Service(id: "s1", title: "веб", reference: "nginx:alpine")
    private let worker = ImageSuggestions.Service(id: "s2", title: "воркер", reference: "redis:7")

    func testMissingImageIsProposed() {
        let result = ImageSuggestions.missing(services: [web, worker], present: [])
        XCTAssertEqual(result.map(\.reference), ["nginx:alpine", "redis:7"])
        XCTAssertEqual(result.first?.serviceTitle, "веб")
    }

    func testNothingIsProposedWhenImageIsInGuest() {
        let result = ImageSuggestions.missing(services: [web, worker], present: ["nginx:alpine", "redis:7"])
        XCTAssertTrue(result.isEmpty)
    }

    /// Главный сценарий дефекта: образ скачали и удалили. Состояние «есть»
    /// обязано исчезнуть вместе с образом, и предложение возвращается.
    func testProposalReturnsAfterImageIsDeleted() {
        // Скачали оба: предлагать нечего.
        var present: Set<String> = ["nginx:alpine", "redis:7"]
        XCTAssertTrue(ImageSuggestions.missing(services: [web, worker], present: present).isEmpty)

        // Удалили nginx из «Образов» — состояние обновилось, предложение вернулось.
        present.remove("nginx:alpine")
        let afterDelete = ImageSuggestions.missing(services: [web, worker], present: present)
        XCTAssertEqual(afterDelete.map(\.reference), ["nginx:alpine"])
        XCTAssertEqual(afterDelete.count, 1)
    }

    /// Пока образ качается, предлагать его второй раз нельзя: это была бы
    /// вторая загрузка того же самого.
    func testNoProposalWhileDownloading() {
        let result = ImageSuggestions.missing(
            services: [web],
            present: [],
            downloading: ["nginx:alpine"]
        )
        XCTAssertTrue(result.isEmpty)
    }

    /// Пять контейнеров с одним образом — одна строка.
    func testOneRowPerImageEvenWithManyContainers() {
        let copies = (1...5).map {
            ImageSuggestions.Service(id: "s\($0)", title: "веб-\($0)", reference: "nginx:alpine")
        }
        let result = ImageSuggestions.missing(services: copies, present: [])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.reference, "nginx:alpine")
        // Подпись — первого по списку: остальные строки не нужны, а порядок
        // должен быть устойчивым, иначе строка «прыгает» между обновлениями.
        XCTAssertEqual(result.first?.serviceTitle, "веб-1")
    }

    /// Пустая ссылка — не повод для строки «скачать нечего».
    func testEmptyReferenceIsSkipped() {
        let broken = ImageSuggestions.Service(id: "s3", title: "сломанный", reference: "")
        XCTAssertTrue(ImageSuggestions.missing(services: [broken], present: []).isEmpty)
    }

    /// Идентификатор строки — образ: так список не дублируется, даже если
    /// сервисы пересозданы.
    func testIdentityIsTheImageReference() {
        XCTAssertEqual(ImageSuggestion(reference: "nginx:alpine", serviceTitle: "a").id, "nginx:alpine")
        XCTAssertEqual(
            ImageSuggestion(reference: "nginx:alpine", serviceTitle: "a"),
            ImageSuggestion(reference: "nginx:alpine", serviceTitle: "b")
        )
    }

    // MARK: - Одно имя образа — одна строка (`t_322a4e89`)

    /// Сценарий владельца: сервис с `codercom/code-server`, в госте
    /// `codercom/code-server:latest` — предлагать скачать нечего.
    func testNoProposalWhenImageIsPresentUnderAnotherSpelling() {
        let service = ImageSuggestions.Service(id: "s1", title: "код", reference: "codercom/code-server")
        let result = ImageSuggestions.missing(services: [service], present: ["codercom/code-server:latest"])
        XCTAssertTrue(result.isEmpty)
    }

    /// `nginx` и `docker.io/library/nginx:latest` в одном списке — одна строка, и
    /// она одна тянет одну загрузку.
    func testDifferentSpellingsOfOneImageAreOneRow() {
        let services = [
            ImageSuggestions.Service(id: "s1", title: "веб", reference: "nginx"),
            ImageSuggestions.Service(id: "s2", title: "веб-2", reference: "nginx:latest"),
            ImageSuggestions.Service(id: "s3", title: "веб-3", reference: "docker.io/library/nginx:latest"),
        ]
        let result = ImageSuggestions.missing(services: services, present: [])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.reference, "nginx:latest")
        XCTAssertEqual(result.first?.canonical, "docker.io/library/nginx:latest")
    }
}
