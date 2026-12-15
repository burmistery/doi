// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Запуск, пока образ ещё готовится (`t_42cca533`): карточка не говорит
/// «не удалось запустить», а показывает подготовку образа и ждёт.
final class ImagePreparationTests: XCTestCase {
    private let reference = "codercom/code-server:latest"

    func testImageInDockerIsReady() {
        let state = ImagePreparationRules.state(
            reference: reference,
            engine: [reference],
            stored: [reference],
            downloading: true,
            importing: true,
            engineReady: true
        )
        XCTAssertEqual(state, .ready)
        XCTAssertFalse(state.isPreparing)
    }

    func testDownloadingImageIsPreparingNotFailure() {
        let state = ImagePreparationRules.state(
            reference: reference,
            engine: [],
            stored: [],
            downloading: true,
            importing: false,
            engineReady: true
        )
        XCTAssertEqual(state, .downloading)
        XCTAssertTrue(state.isPreparing)
        XCTAssertEqual(state.phase?.key, "status.downloading.image")
    }

    func testImportingImageIsPreparingNotFailure() {
        let state = ImagePreparationRules.state(
            reference: reference,
            engine: [],
            stored: [reference],
            downloading: false,
            importing: true,
            engineReady: true
        )
        XCTAssertEqual(state, .importing)
        XCTAssertTrue(state.isPreparing)
        XCTAssertEqual(state.phase?.key, "status.preparing.image")
    }

    /// Образ в хранилище, среда ещё поднимается: гость подключает его из
    /// `oci.iso` — это тоже подготовка, а не ошибка.
    func testStoredImageWhileEngineBootsIsAttaching() {
        let state = ImagePreparationRules.state(
            reference: "codercom/code-server",
            engine: [],
            stored: [reference],
            downloading: false,
            importing: false,
            engineReady: false
        )
        XCTAssertEqual(state, .importing)
        XCTAssertEqual(state.phase?.key, "status.preparing.image")
    }

    /// Среда уже готова, dockerd отвечает, но образы ещё импортируются фоном:
    /// запуск контейнера ждёт подключения, а не падает с «нет образа».
    func testStoredImageWhileBackgroundImportIsAttaching() {
        let state = ImagePreparationRules.state(
            reference: reference,
            engine: [],
            stored: [reference],
            downloading: false,
            importing: false,
            engineReady: true,
            backgroundImport: true
        )
        XCTAssertEqual(state, .importing)
        XCTAssertTrue(state.isPreparing)
        XCTAssertEqual(state.phase?.key, "status.preparing.image")
    }

    func testStoredImageAfterEngineReadyAndImportDoneIsMissing() {
        let state = ImagePreparationRules.state(
            reference: reference,
            engine: [],
            stored: [reference],
            downloading: false,
            importing: false,
            engineReady: true,
            backgroundImport: false
        )
        XCTAssertEqual(state, .missing)
    }

    func testMissingImageIsNotPreparing() {
        let state = ImagePreparationRules.state(
            reference: reference,
            engine: [],
            stored: [],
            downloading: false,
            importing: false,
            engineReady: true
        )
        XCTAssertEqual(state, .missing)
        XCTAssertFalse(state.isPreparing)
        XCTAssertNil(state.phase)
    }

    /// Та же ссылка другим написанием — тот же образ.
    func testCanonicalNameMatches() {
        let state = ImagePreparationRules.state(
            reference: "codercom/code-server",
            engine: ["codercom/code-server:latest"],
            stored: [],
            downloading: false,
            importing: false,
            engineReady: true
        )
        XCTAssertEqual(state, .ready)
    }

    /// Все подписи подготовки есть в каталоге на обоих языках.
    func testPreparationPhasesExistInCatalog() {
        let catalog = StringsCatalog.bundled()
        for state in [ImagePreparation.downloading, .importing] {
            let message = try! XCTUnwrap(state.phase)
            let entry = try! XCTUnwrap(catalog.entries[message.key])
            XCTAssertFalse((entry["ru"] ?? "").isEmpty)
            XCTAssertFalse((entry["en"] ?? "").isEmpty)
        }
    }
}
