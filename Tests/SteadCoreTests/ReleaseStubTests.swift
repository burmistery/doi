// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest

/// Заглушек в релизном пути быть не должно.
///
/// Дефект `t_23e0fe3e` (запуск #110, 14.12): в журнале появилась строка
/// «пауза не удалась (Docker не вкомпилирован: нужен QEMU.xcframework) — гость
/// продолжает работать». Такого текста не может быть у человека: если движка
/// нет, сборка обязана падать (`scripts/check-engine.sh`), а не выпускать
/// билд, который на телефоне объясняет, чего не хватало на сборочной машине.
///
/// Тест читает исходники приложения как файлы: строки — часть релизного
/// поведения, и проверять их дешевле здесь, чем на устройстве.
final class ReleaseStubTests: XCTestCase {
    /// Признаки заглушки в коде приложения.
    private let forbidden = [
        "не вкомпилирован",
        "QEMU.xcframework",
        // Ветка сборки «без движка»: такая сборка не выпускается вовсе.
        "STEAD_WITH_QEMU"
    ]

    private var appSources: URL {
        // .../Tests/SteadCoreTests/ReleaseStubTests.swift → корень репозитория.
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("App/Sources", isDirectory: true)
    }

    func testAppSourcesHaveNoEngineStub() throws {
        let files = try swiftFiles(in: appSources)
        XCTAssertFalse(files.isEmpty, "не нашли исходники приложения: \(appSources.path)")

        var offences: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for phrase in forbidden where text.contains(phrase) {
                offences.append("\(file.path): «\(phrase)»")
            }
        }
        XCTAssertTrue(
            offences.isEmpty,
            "в релизном коде не должно быть заглушек движка:\n" + offences.joined(separator: "\n")
        )
    }

    func testBuildChecksEngineBeforePackaging() throws {
        // Проверка движка — до упаковки бандла, и в обеих сборках (debug и ipa).
        let root = appSources
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let script = try String(
            contentsOf: root.appendingPathComponent("scripts/ios.sh"),
            encoding: .utf8
        )
        XCTAssertTrue(script.contains("check-engine.sh"), "ios.sh не проверяет движок перед сборкой")
        XCTAssertTrue(
            script.contains("bash \"$ROOT/scripts/check-engine.sh\" \"$APP\""),
            "проверка движка должна идти до xtool, на каталог App"
        )
    }

    func testEngineCheckRejectsMissingLibrary() throws {
        // Скрипт обязан отказывать, а не предупреждать: без QEMU билда нет.
        let root = appSources
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let script = try String(
            contentsOf: root.appendingPathComponent("scripts/check-engine.sh"),
            encoding: .utf8
        )
        XCTAssertTrue(script.contains("die()"), script)
        XCTAssertTrue(script.contains("qemu_init"), script)
        XCTAssertTrue(script.contains("qemu_main_loop"), script)
        XCTAssertTrue(
            script.contains("exit 1"),
            "без отказа сборка выпустила бы приложение без движка"
        )
    }

    private func swiftFiles(in directory: URL) throws -> [URL] {
        guard let walker = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return [] }
        var files: [URL] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            files.append(url)
        }
        return files
    }
}
