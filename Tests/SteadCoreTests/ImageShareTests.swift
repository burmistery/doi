// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Конфиг QEMU: `-virtfs` (9p-шара с `Store/oci`) по умолчанию выключен, иначе
/// QEMU запрещает снимки и разморозку. Флаг — `ImageShare.defaultsKey`.
final class ImageShareTests: XCTestCase {
    private func ru(_ message: LocalizedMessage) -> String {
        message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    func testShareIsOffByDefault() {
        let defaults = UserDefaults(suiteName: "stead-share-\(UUID().uuidString)")!
        XCTAssertFalse(ImageShare.isEnabled(defaults: defaults), "без флага -virtfs не передаётся")
        defaults.set(true, forKey: ImageShare.defaultsKey)
        XCTAssertTrue(ImageShare.isEnabled(defaults: defaults))
    }

    func testVirtfsRefusalBecomesHumanCause() {
        let detail = "Migration is disabled when VirtFS export path '/x' is mounted "
            + "in the guest using mount_tag 'steadimg'"
        XCTAssertEqual(
            ImageShare.snapshotFailure(token: "engine-refused", detail: detail, shareEnabled: true),
            .sharedDirectory
        )
        // Без флага сырой отказ движка остаётся engine-refused.
        XCTAssertEqual(
            ImageShare.snapshotFailure(token: "engine-refused", detail: detail, shareEnabled: false),
            .engineRefused
        )
        // Другой отказ движка не подменяется.
        XCTAssertEqual(
            ImageShare.snapshotFailure(token: "engine-refused", detail: "other", shareEnabled: true),
            .engineRefused
        )
    }

    func testShareFailureTextIsHuman() {
        XCTAssertEqual(
            ru(SnapshotSaveFailure.sharedDirectory.human),
            "снимки недоступны, пока подключён общий каталог образов"
        )
        XCTAssertEqual(
            ru(SnapshotSaveFailure.sharedDirectory.technical),
            "снимки недоступны, пока подключён общий каталог образов"
        )
    }
}
