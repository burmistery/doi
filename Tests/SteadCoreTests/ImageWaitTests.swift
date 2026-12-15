// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Контейнер без образа — не ошибка: состояние «ждёт образ», а когда образ
/// появился в Docker — запуск без пересоздания контейнера.
///
/// Сценарий владельца: сервис создан, образа в Docker нет — карточка не
/// должна показывать «Не удалось запустить» с «Пересоздать»/«Сбросить
/// состояние»; она говорит «ждёт образ»/«образ подготавливается». Как только
/// образ появился в Docker — запуск проходит сам, без ручных действий.
final class ImageWaitTests: XCTestCase {
    private let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func ru(_ message: LocalizedMessage?) -> String {
        guard let message else { return "" }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    // MARK: - Ожидание вместо ошибки

    /// Демон ответил «нет образа» — это ожидание, а не отказ: по-русски и
    /// по-английски, в JSON-конверте и текстом.
    func testMissingImageTextIsRecognisedInBothLanguages() {
        let dockerJSON = DockerClientError.unexpectedStatus(
            code: 404,
            message: #"{"message":"No such image: foo:latest"}"#
        )
        XCTAssertTrue(ImageWaitRules.isMissingImage(dockerJSON))
        XCTAssertTrue(ImageWaitRules.isMissingImage(QEMULikeError("образ foo:latest не скачался. Проверьте сеть")))
        XCTAssertTrue(ImageWaitRules.isMissingImage(QEMULikeError("image foo:latest was not downloaded. Check the network")))
        XCTAssertFalse(ImageWaitRules.isMissingImage(QEMULikeError("port is already allocated")))
        XCTAssertFalse(ImageWaitRules.isMissingImage(QEMULikeError("failed to register layer: unexpected EOF")))
    }

    /// Сервис создан без образа: ни в Docker, ни в хранилище — статус
    /// «ждёт образ», и это не ошибка (`title` — ключ каталога, не «не удалось»).
    func testServiceCreatedWithoutImageWaits() {
        let wait = ImageWaitRules.begin(
            reference: "foo",
            engine: [],
            stored: [],
            at: fixedDate
        )
        let unwrapped = try? XCTUnwrap(wait)
        XCTAssertNotNil(unwrapped)
        XCTAssertEqual(unwrapped?.stage, .downloading)
        XCTAssertEqual(unwrapped?.reference, "foo")
        XCTAssertEqual(unwrapped?.title.key, "card.status.waitingImage")
        XCTAssertEqual(ru(unwrapped?.title), "ждёт образ")
        XCTAssertNotEqual(unwrapped?.title.key, "start.failure.title")
    }

    /// Образ скачан на iPhone, но ещё не в Docker — «образ подготавливается».
    func testImageOnPhoneOnlyIsPreparing() {
        let wait = ImageWaitRules.begin(
            reference: "foo:latest",
            engine: [],
            stored: ["docker.io/library/foo:latest"],
            at: fixedDate
        )
        XCTAssertEqual(wait?.stage, .preparing)
        XCTAssertEqual(wait?.title.key, "card.status.preparingImage")
        XCTAssertEqual(ru(wait?.title), "образ подготавливается")
    }

    /// Образ уже в Docker — ждать нечего: ожидания нет.
    func testNoWaitWhenImageIsAlreadyInDocker() {
        XCTAssertNil(
            ImageWaitRules.begin(
                reference: "foo",
                engine: ["foo:latest"],
                stored: [],
                at: fixedDate
            )
        )
    }

    // MARK: - Появился образ — запуск без пересоздания

    /// Сценарий целиком: создан без образа → «ждёт образ» → образ появился в
    /// Docker → правило говорит «запускать», а не «пересоздавать».
    func testImageAppearsThenStartWithoutRecreate() throws {
        let wait = try XCTUnwrap(
            ImageWaitRules.begin(reference: "foo", engine: [], stored: [], at: fixedDate)
        )
        XCTAssertEqual(ru(wait.title), "ждёт образ")

        // Образа ещё нет — ждём дальше, ничего не теряем.
        XCTAssertEqual(ImageWaitRules.next(wait, engine: []), .stillWaiting(wait))
        XCTAssertFalse(ImageWaitRules.isReady(wait, engine: ["redis:7"]))

        // Образ появился в Docker (импорт завершён) — запуск без пересоздания.
        XCTAssertEqual(ImageWaitRules.next(wait, engine: ["foo:latest"]), .startNow)
        XCTAssertTrue(ImageWaitRules.isReady(wait, engine: ["docker.io/library/foo:latest"]))
        XCTAssertEqual(ImageWaitRules.next(wait, engine: ["foo:latest"]), .startNow)
    }

    /// Ждущий сервис с образом из хранилища стартует, как только Docker
    /// подтвердил образ — в любом написании ссылки.
    func testPreparingWaitEndsWhenEngineConfirmsImage() throws {
        let wait = try XCTUnwrap(
            ImageWaitRules.begin(reference: "ghcr.io/owner/app", engine: [], stored: ["ghcr.io/owner/app:latest"], at: fixedDate)
        )
        XCTAssertEqual(wait.stage, .preparing)
        XCTAssertEqual(ImageWaitRules.next(wait, engine: ["ghcr.io/owner/app:latest"]), .startNow)
    }
}

/// Ошибка с текстом, как `HostError.startFailed`.
private struct QEMULikeError: Error, CustomStringConvertible {
    let text: String
    init(_ text: String) { self.text = text }
    var description: String { text }
}
