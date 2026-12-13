// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Три случая проверки перед запуском контейнера (`t_969daa28`): образ в
/// демоне, образ в хранилище iPhone, образа нет нигде. До правки проверка знала
/// только демон, и скачанный образ снова предлагался к скачиванию.
final class ImageImportTests: XCTestCase {
    private let reference = "nginx:alpine"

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

    // MARK: - Статусы

    func testStatusLoadedWhenEngineConfirms() {
        let status = ImageImport.status(reference: reference, engine: [reference], stored: [reference])
        XCTAssertEqual(status.phase, .loaded)
        XCTAssertEqual(status.title, "в хранилище · в Docker")
        XCTAssertTrue(status.inStore)
        XCTAssertTrue(status.inDocker)
        XCTAssertFalse(status.canDownload)
        XCTAssertFalse(status.canRetryImport)
    }

    func testStatusStoredWhenOnlyOnPhone() {
        let status = ImageImport.status(reference: reference, engine: [], stored: [reference])
        XCTAssertEqual(status.phase, .stored)
        XCTAssertEqual(status.title, "скачано, ждёт Docker")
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
        XCTAssertEqual(status.title, "импортирую образ…")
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
        XCTAssertEqual(status.title, "в хранилище · в Docker")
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
        XCTAssertEqual(status.title, "ошибка импорта: archive/tar: invalid tar header")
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
        XCTAssertEqual(status.title, "в Docker")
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
