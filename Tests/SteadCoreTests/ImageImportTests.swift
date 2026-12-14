// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Три случая проверки перед запуском контейнера (`t_969daa28`): образ в
/// демоне, образ в хранилище iPhone, образа нет нигде. До правки проверка знала
/// только демон, и скачанный образ снова предлагался к скачиванию.
final class ImageImportTests: XCTestCase {
    private let reference = "nginx:alpine"

    /// Текст сообщения ядра на языке-источнике: подпись статуса ядро отдаёт
    /// ключом, слова выбирает приложение.
    private func ru(_ message: LocalizedMessage?) -> String {
        guard let message else { return "" }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    // MARK: - Три случая проверки

    func testImageInEngineStartsWithoutImport() {
        let plan = ImageImport.plan(reference: reference, engine: [reference], stored: [])
        XCTAssertEqual(plan, .present)
    }

    func testImageInStoreIsImportedNotDownloaded() {
        let plan = ImageImport.plan(reference: reference, engine: [], stored: [reference])
        XCTAssertEqual(plan, .importFromStore)
    }

    /// Единственный случай, когда человеку предлагают скачать.
    func testImageNowhereIsOfferedForDownload() {
        let plan = ImageImport.plan(reference: reference, engine: [], stored: [])
        XCTAssertEqual(plan, .download)
    }

    /// Демон главнее хранилища: образ подтверждён им — импортировать нечего.
    func testEngineWinsWhenImageIsInBothPlaces() {
        let plan = ImageImport.plan(reference: reference, engine: [reference], stored: [reference])
        XCTAssertEqual(plan, .present)
    }

    /// Другой образ в хранилище не делает текущий «имеющимся».
    func testOtherStoredImageDoesNotCount() {
        let plan = ImageImport.plan(reference: reference, engine: [], stored: ["redis:7"])
        XCTAssertEqual(plan, .download)
    }

    // MARK: - Одно имя образа — одно состояние (`t_322a4e89`)

    /// Сценарий владельца: контейнер с `codercom/code-server`, скачан
    /// `codercom/code-server:latest` — второй загрузки быть не должно.
    func testTaggedImageInEngineMatchesUntaggedReference() {
        let plan = ImageImport.plan(
            reference: "codercom/code-server",
            engine: ["codercom/code-server:latest"],
            stored: []
        )
        XCTAssertEqual(plan, .present)
    }

    /// `nginx`, `nginx:latest`, `docker.io/library/nginx:latest` — один образ и в
    /// движке, и в хранилище: ни второй загрузки, ни второго импорта.
    func testAllDockerSpellingsAreOneImage() {
        for engine in [["nginx"], ["nginx:latest"], ["docker.io/library/nginx:latest"]] {
            XCTAssertEqual(
                ImageImport.plan(reference: "nginx:latest", engine: Set(engine), stored: []),
                .present,
                engine.joined(separator: ",")
            )
        }
        XCTAssertEqual(
            ImageImport.plan(reference: "nginx", engine: [], stored: ["docker.io/library/nginx:latest"]),
            .importFromStore
        )
    }

    /// Приватный реестр: без тега — `:latest`, и это тот же образ.
    func testPrivateRegistryWithoutTagIsLatest() {
        XCTAssertEqual(
            ImageImport.plan(
                reference: "ghcr.io/owner/app",
                engine: ["ghcr.io/owner/app:latest"],
                stored: []
            ),
            .present
        )
    }

    /// Импорт идёт по написанию хранилища, а не по канонической ссылке: архив
    /// ищут в индексе по тому имени, под которым скачали.
    func testStoredSpellingIsFoundForImport() {
        XCTAssertEqual(
            ImageImport.storedSpelling(of: "nginx", in: ["docker.io/library/nginx:latest"]),
            "docker.io/library/nginx:latest"
        )
        XCTAssertNil(ImageImport.storedSpelling(of: "nginx", in: ["redis:7"]))
    }

    // MARK: - Статусы

    func testStatusLoadedWhenEngineConfirms() {
        let status = ImageImport.status(reference: reference, engine: [reference], stored: [reference])
        XCTAssertEqual(status.phase, .loaded)
        XCTAssertEqual(status.title, .text("images.presence.both"))
        XCTAssertTrue(status.inStore)
        XCTAssertTrue(status.inDocker)
        XCTAssertFalse(status.canDownload)
        XCTAssertFalse(status.canRetryImport)
    }

    func testStatusStoredWhenOnlyOnPhone() {
        let status = ImageImport.status(reference: reference, engine: [], stored: [reference])
        XCTAssertEqual(status.phase, .stored)
        XCTAssertEqual(status.title, .text("images.presence.store"))
        XCTAssertFalse(status.canDownload)
    }

    func testStatusImportingWhileLoadRuns() {
        let status = ImageImport.status(
            reference: reference,
            engine: [],
            stored: [reference],
            importState: .importing
        )
        XCTAssertEqual(status.phase, .importing)
        XCTAssertEqual(status.title, .text("status.importing.image"))
        XCTAssertTrue(status.isImporting)
    }

    /// Статусные переходы после скачивания и импорта: в хранилище →
    /// импортируется → загружен в Docker.
    func testStatusTransitionsAfterDownloadAndImport() {
        // Скачали при выключенном движке.
        var status = ImageImport.status(reference: reference, engine: [], stored: [reference])
        XCTAssertEqual(status.phase, .stored)

        // Движок поднялся, импорт идёт.
        status = ImageImport.status(
            reference: reference, engine: [], stored: [reference], importState: .importing
        )
        XCTAssertEqual(status.phase, .importing)

        // `docker load` прошёл, `docker image inspect` подтвердил.
        status = ImageImport.status(
            reference: reference, engine: [reference], stored: [reference], importState: .loaded
        )
        XCTAssertEqual(status.phase, .loaded)
        XCTAssertEqual(status.title, .text("images.presence.both"))
    }

    func testStatusFailedImportShowsReasonAndRetry() {
        let status = ImageImport.status(
            reference: reference,
            engine: [],
            stored: [reference],
            importState: .failed(reason: "archive/tar: invalid tar header")
        )
        XCTAssertEqual(status.phase, .importFailed)
        XCTAssertEqual(status.failureReason, "archive/tar: invalid tar header")
        XCTAssertEqual(
            status.title,
            LocalizedMessage("images.import.failed", .text("archive/tar: invalid tar header"))
        )
        // Причина — ответ Docker как есть; переводится только фраза вокруг неё.
        XCTAssertEqual(ru(status.title), "ошибка импорта: archive/tar: invalid tar header")
        XCTAssertTrue(status.canRetryImport)
        XCTAssertFalse(status.canDownload)
    }

    /// Отказ импорта не перекрывает подтверждение демона: образ всё-таки
    /// загрузился — статус честный «загружен».
    func testFailedImportIsForgottenOnceEngineHasImage() {
        let status = ImageImport.status(
            reference: reference,
            engine: [reference],
            stored: [reference],
            importState: .failed(reason: "было")
        )
        XCTAssertEqual(status.phase, .loaded)
        XCTAssertNil(status.failureReason)
    }

    /// Образ только в демоне — так и говорим: «в Docker».
    func testStatusIsSilentForEngineOnlyImage() {
        let status = ImageImport.status(reference: reference, engine: [reference], stored: [])
        XCTAssertEqual(status.phase, .loaded)
        XCTAssertEqual(status.title, .text("images.presence.docker"))
        XCTAssertFalse(status.inStore)
        XCTAssertTrue(status.inDocker)
    }

    func testStatusMissingHasNoTitleButCanBeDownloaded() {
        let status = ImageImport.status(reference: reference, engine: [], stored: [])
        XCTAssertEqual(status.phase, .missing)
        XCTAssertNil(status.title)
        XCTAssertTrue(status.canDownload)
    }

    // MARK: - Автоимпорт

    /// Скачали при выключенном движке: после старта среды импорт идёт сам.
    func testQueuedForEngineStartAfterDownloadWithoutEngine() {
        let queue = ImageImport.queuedForEngineStart(references: [reference], engine: [])
        XCTAssertEqual(queue, [reference])
    }

    func testNothingQueuedWhenImageAlreadyInEngine() {
        let queue = ImageImport.queuedForEngineStart(references: [reference], engine: [reference])
        XCTAssertTrue(queue.isEmpty)
    }

    func testNothingQueuedWhileImportIsRunning() {
        let queue = ImageImport.queuedForEngineStart(
            references: [reference],
            engine: [],
            states: [reference: .importing]
        )
        XCTAssertTrue(queue.isEmpty)
    }

    /// Отказ прошлой попытки очередью не повторяется: повтор — по кнопке.
    func testNothingQueuedAfterFailedImport() {
        let queue = ImageImport.queuedForEngineStart(
            references: [reference],
            engine: [],
            states: [reference: .failed(reason: "нет места")]
        )
        XCTAssertTrue(queue.isEmpty)
    }

    /// Повтор в списке хранилища не превращается в две загрузки.
    func testQueueHasNoDuplicates() {
        let queue = ImageImport.queuedForEngineStart(
            references: [reference, reference, "redis:7"],
            engine: []
        )
        XCTAssertEqual(queue, [reference, "redis:7"])
    }
}
