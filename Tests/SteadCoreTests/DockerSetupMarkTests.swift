// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Отметка «настройка Docker пройдена» на диске.
///
/// Загрузка #118 (14.12): среда была настроена, а сверху висел баннер «Docker ещё
/// не настроен» — `UserDefaults` пуст, снимка состояния нет (прошлая съёмка
/// отказала), и оба подтверждения соврали. Отметка на диске — третья опора,
/// независимая от хранилища настроек и от снимка.
final class DockerSetupMarkTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-setup-mark-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    func testNoMarkInFreshDirectory() {
        XCTAssertFalse(DockerSetupMark.exists(in: directory), "чистая папка — настройка не пройдена")
    }

    func testWrittenMarkIsReadBack() throws {
        XCTAssertTrue(DockerSetupMark.write(in: directory), "отметка не записалась")
        XCTAssertTrue(DockerSetupMark.exists(in: directory))
        let text = try String(contentsOf: DockerSetupMark.url(in: directory), encoding: .utf8)
        XCTAssertEqual(text.trimmingCharacters(in: .whitespacesAndNewlines), DockerSetupMark.version)
    }

    func testWriteIsIdempotent() {
        XCTAssertTrue(DockerSetupMark.write(in: directory), "первая запись не удалась")
        XCTAssertTrue(DockerSetupMark.write(in: directory), "повторная запись не удалась")
        XCTAssertTrue(DockerSetupMark.exists(in: directory), "отметка пропала после повтора")
    }

    func testBrokenMarkIsNotTrusted() throws {
        // Огрызок и чужая версия — не подтверждение: по ним баннер соврал бы
        // снова, только уже в другую сторону.
        try Data().write(to: DockerSetupMark.url(in: directory))
        XCTAssertFalse(DockerSetupMark.exists(in: directory), "пустой файл — не подтверждение")

        try Data("99\n".utf8).write(to: DockerSetupMark.url(in: directory))
        XCTAssertFalse(DockerSetupMark.exists(in: directory), "чужая версия — не подтверждение")
    }

    func testWriteIntoMissingDirectoryReportsFailure() {
        let missing = directory.appendingPathComponent("нет-такой-папки", isDirectory: true)
        XCTAssertFalse(DockerSetupMark.write(in: missing), "без каталога запись не должна «удаваться»")
        XCTAssertFalse(DockerSetupMark.exists(in: missing))
    }
}
