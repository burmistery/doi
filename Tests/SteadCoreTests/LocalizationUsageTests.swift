// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Ключи, которые код просит у каталога, обязаны в нём быть.
///
/// Проверка идёт по исходникам приложения, а не по списку, написанному руками:
/// список разошёлся бы с кодом в первый же день. Опечатка в ключе иначе видна
/// только на устройстве — в виде `settings.addres.section` на месте заголовка.
final class LocalizationUsageTests: XCTestCase {
    /// Корень репозитория: тест лежит в `Tests/SteadCoreTests`.
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // SteadCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // корень пакета
    }

    private var catalog: StringsCatalog { StringsCatalog.bundled() }

    /// Все вызовы `L(...)` и `LP(...)` в исходниках приложения и ядра.
    private func requestedKeys() throws -> [(key: String, where: String)] {
        // Именно `L(`, а не `LP(`: у форм множественного числа ключи свои
        // (`base.one`), их проверяет отдельный тест.
        let pattern = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])L\("([A-Za-z0-9_.]+)""#)
        var result: [(String, String)] = []
        for directory in ["App/Sources/Stead", "Sources/SteadCore"] {
            let folder = root.appendingPathComponent(directory)
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
            while let url = files?.nextObject() as? URL {
                guard url.pathExtension == "swift" else { continue }
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                for match in pattern.matches(in: text, range: range) {
                    guard let keyRange = Range(match.range(at: 1), in: text) else { continue }
                    let key = String(text[keyRange])
                    // `L(title)` и подобные переменные — не ключи: шаблон требует
                    // точку в имени, у ключей каталога она всегда есть.
                    guard key.contains(".") else { continue }
                    result.append((key, "\(directory)/\(url.lastPathComponent):\(match.range.location)"))
                }
            }
        }
        return result
    }

    func testEveryRequestedKeyExists() throws {
        let keys = try requestedKeys()
        XCTAssertFalse(keys.isEmpty, "в коде нет ни одного обращения к каталогу — проверка ничего не значит")
        var missing: [String] = []
        for (key, where_) in keys where catalog.entries[key] == nil {
            missing.append("\(key) (\(where_))")
        }
        XCTAssertTrue(missing.isEmpty, "ключей нет в каталоге:\n" + missing.joined(separator: "\n"))
    }

    func testPluralKeysExist() throws {
        let pattern = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])LP\("([A-Za-z0-9_.]+)""#)
        var known = Set<String>()
        for directory in ["App/Sources/Stead", "Sources/SteadCore"] {
            let folder = root.appendingPathComponent(directory)
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
            while let url = files?.nextObject() as? URL {
                guard url.pathExtension == "swift" else { continue }
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                for match in pattern.matches(in: text, range: range) {
                    guard let keyRange = Range(match.range(at: 1), in: text) else { continue }
                    known.insert(String(text[keyRange]))
                }
            }
        }
        XCTAssertFalse(known.isEmpty, "нет вызовов LP — проверка ничего не значит")
        for base in known {
            // Каждой форме нужен ключ: иначе английский покажет русскую форму.
            for form in ["one", "few", "many", "other"] {
                XCTAssertNotNil(catalog.entries["\(base).\(form)"], "нет формы \(base).\(form)")
            }
        }
    }
}
