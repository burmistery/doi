// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Страж английского интерфейса.
///
/// Владелец сказал: «часть текста на русском, хотя выбран английский». Одна
/// такая строка — уже баг, а глазами её ловят только на устройстве. Поэтому
/// страж проверяет три вещи, каждая из которых закрывает свой класс утечки:
///
/// 1. у каждого ключа каталога есть перевод `en` (иначе раньше молча вставал
///    русский, теперь — плейсхолдер `[ключ]`);
/// 2. ни один текст, отрендеренный для `en` (с подстановками и формами
///    множественного числа), не содержит кириллицы;
/// 3. в исходниках приложения и ядра нет русских литералов мимо каталога —
///    сверка со снимком `Tests/SteadCoreTests/Localization/code-literals.txt`.
///
/// Самопроверка стража (`testArtificialLeakInCatalogIsCaught`) подкладывает
/// русскую строку в `en` и требует, чтобы проверка её поймала: страж, который
/// не падает на заведомой утечке, ничего не сторожит.
final class LocalizationLeakTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // SteadCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // корень пакета
    }

    private var catalog: StringsCatalog { StringsCatalog.bundled() }

    private var baselineURL: URL {
        root.appendingPathComponent("Tests/SteadCoreTests/Localization/code-literals.txt")
    }

    // MARK: - 1. У каждого ключа есть английский текст

    func testEveryKeyHasEnglish() {
        let missing = catalog.missing(in: "en")
        XCTAssertTrue(
            missing.isEmpty,
            "у \(missing.count) ключей нет перевода en — на английском экране будет плейсхолдер:\n"
                + missing.joined(separator: "\n")
        )
    }

    // MARK: - 2. В английском рендере нет кириллицы

    func testEnglishRenderingHasNoCyrillic() {
        let leaks = englishLeaks(in: catalog)
        XCTAssertTrue(
            leaks.isEmpty,
            "кириллица в английском тексте — \(leaks.count):\n" + leaks.joined(separator: "\n")
        )
    }

    /// Тот же путь, что и в предыдущем тесте, но на подложенной утечке:
    /// страж обязан упасть, иначе он сторожит пустоту.
    func testArtificialLeakInCatalogIsCaught() {
        var entries = catalog.entries
        // Три вида подложенной утечки: русский текст вместо перевода, перевод
        // с кириллицей внутри (полупереведённая строка) и русская форма
        // множественного числа.
        entries["tab.settings"] = ["ru": "Настройки", "en": "Настройки"]
        entries["artificial.mixed"] = ["ru": "Готово", "en": "Готово — done"]
        entries["artificial.plural.one"] = ["ru": "%d минута", "en": "%d минута"]
        entries["artificial.plural.other"] = ["ru": "%d минут", "en": "%d минут"]
        let doctored = StringsCatalog(languages: catalog.languages, entries: entries)

        let leaks = englishLeaks(in: doctored)
        XCTAssertFalse(leaks.isEmpty, "страж не поймал ни одной подложенной утечки")
        XCTAssertTrue(
            leaks.contains { $0.hasPrefix("tab.settings:") },
            "не поймана замена перевода: \(leaks)"
        )
        XCTAssertTrue(
            leaks.contains { $0.hasPrefix("artificial.mixed:") },
            "не поймана полупереведённая строка: \(leaks)"
        )
        XCTAssertTrue(
            leaks.contains { $0.hasPrefix("artificial.plural.one:") || $0.hasPrefix("artificial.plural[1]") },
            "не поймана русская форма множественного числа: \(leaks)"
        )
    }

    /// Локализованная строка не должна запоминаться в свойстве при создании
    /// модели: язык тогда мог быть ещё не выбран, и значение оставалось
    /// русским в английском журнале (так было с «Docker: не подготовлена»).
    func testNoStoredLocalizedStringProperty() throws {
        let pattern = try NSRegularExpression(
            pattern: #"(?m)^\s*(?:(?:private|public|internal|fileprivate)\s+)?var\s+\w+\s*:\s*String\s*=\s*L\("#
        )
        var found: [String] = []
        for directory in ["App/Sources/Stead", "Sources/SteadCore"] {
            let folder = root.appendingPathComponent(directory)
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
            while let url = files?.nextObject() as? URL {
                guard url.pathExtension == "swift" else { continue }
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                for match in pattern.matches(in: text, range: range) {
                    let line = (text as NSString).substring(with: match.range)
                    found.append("\(directory)/\(url.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertTrue(
            found.isEmpty,
            "строка каталога снята в свойство при создании модели — не переведётся при смене языка:\n"
                + found.joined(separator: "\n")
        )
    }

    func testMissingEnglishKeyIsNotRussian() {
        StringMisses.shared.reset()
        let partial = StringsCatalog(languages: ["ru", "en"], entries: ["only.ru": ["ru": "Только по-русски"]])
        let english = partial.text("only.ru", language: "en")
        XCTAssertEqual(english, StringsCatalog.placeholder("only.ru"))
        XCTAssertEqual(StringMisses.shared.keys(for: "en"), ["only.ru"])
        StringMisses.shared.reset()
    }

    // MARK: - 3. В исходниках нет русских литералов мимо каталога

    func testNoRussianLiteralsOutsideCatalog() throws {
        let current = try russianLiterals()
        XCTAssertFalse(current.isEmpty, "разбор исходников не нашёл ни одной строки — проверка ничего не значит")
        let known = try Set(
            String(contentsOf: baselineURL, encoding: .utf8)
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map(String.init)
        )
        let added = current.subtracting(known).sorted()
        let gone = known.subtracting(current).sorted()
        if !added.isEmpty {
            XCTFail(
                "новые русские литералы мимо каталога — вынесите их в strings.json:\n"
                    + added.joined(separator: "\n")
            )
        }
        if !gone.isEmpty {
            XCTFail(
                "строки вынесены или изменены — обновите снимок: ./scripts/l10n-audit.py --baseline\n"
                    + gone.joined(separator: "\n")
            )
        }
    }

    // MARK: - Проверки

    /// Все утечки каталога: для каждого ключа — текст для `en` с подстановками,
    /// плюс формы множественного числа на разных числах.
    private func englishLeaks(in catalog: StringsCatalog) -> [String] {
        var leaks: [String] = []
        for key in catalog.keys {
            let count = StringsCatalog.placeholders(in: catalog.text(key, language: "en")).count
            let rendered = catalog.format(key, language: "en", arguments: Array(repeating: "0", count: count))
            if Self.hasCyrillic(rendered) {
                leaks.append("\(key): \(rendered)")
            }
        }
        // Формы множественного числа: английскому достаточно one/other, но
        // русская форма в en ловится там же.
        let forms = ["one", "few", "many", "other"]
        var bases = Set<String>()
        for key in catalog.keys {
            for form in forms where key.hasSuffix("." + form) {
                bases.insert(String(key.dropLast(form.count + 1)))
            }
        }
        for base in bases.sorted() {
            for number in [0, 1, 2, 5, 21] {
                let rendered = StringsCatalog.substitute(
                    catalog.plural(base, count: number, language: "en"),
                    arguments: [number]
                )
                if Self.hasCyrillic(rendered) {
                    leaks.append("\(base)[\(number)]: \(rendered)")
                }
            }
        }
        return leaks
    }

    private static func hasCyrillic(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x0400...0x04FF).contains(Int(scalar.value)) || scalar == "ї" || scalar == "є" || scalar == "ґ"
        }
    }

    /// Пары `путь<TAB>текст` для каждого литерала с кириллицей в коде
    /// приложения и ядра — те же правила, что у `scripts/l10n-audit.py`.
    private func russianLiterals() throws -> Set<String> {
        var result = Set<String>()
        for directory in ["App/Sources/Stead", "Sources/SteadCore"] {
            let folder = root.appendingPathComponent(directory)
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
            while let url = files?.nextObject() as? URL {
                guard url.pathExtension == "swift" else { continue }
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
                for body in Self.literals(of: text) where Self.hasCyrillic(body) {
                    result.insert(relative + "\t" + Self.oneLine(body))
                }
            }
        }
        return result
    }

    /// Строковые литералы файла. Комментарии пропускаются: пояснение на
    /// русском — не текст интерфейса.
    private static func literals(of text: String) -> [String] {
        var result: [String] = []
        var index = text.startIndex
        while index < text.endIndex {
            if text[index...].hasPrefix("//") {
                guard let end = text[index...].firstIndex(of: "\n") else { break }
                index = end
                continue
            }
            if text[index...].hasPrefix("/*") {
                guard let end = text[index...].range(of: "*/") else { break }
                index = end.upperBound
                continue
            }
            if text[index...].hasPrefix("\"\"\"") {
                let after = text.index(index, offsetBy: 3)
                let end = text[after...].range(of: "\"\"\"")?.lowerBound ?? text.endIndex
                result.append(text[after..<end].trimmingCharacters(in: .whitespacesAndNewlines))
                index = end == text.endIndex ? end : text.index(end, offsetBy: 3)
                continue
            }
            if text[index] == "\"" {
                var cursor = text.index(after: index)
                var body = ""
                while cursor < text.endIndex {
                    let character = text[cursor]
                    if character == "\\" {
                        let next = text.index(after: cursor)
                        guard next < text.endIndex else { break }
                        body.append(character)
                        body.append(text[next])
                        cursor = text.index(after: next)
                        continue
                    }
                    if character == "\"" { break }
                    body.append(character)
                    cursor = text.index(after: cursor)
                }
                result.append(body.trimmingCharacters(in: .whitespacesAndNewlines))
                index = cursor < text.endIndex ? text.index(after: cursor) : text.endIndex
                continue
            }
            index = text.index(after: index)
        }
        return result
    }

    /// Одна строка снимка: переводы строк и табуляции экранированы — как в
    /// `scripts/l10n-audit.py`.
    private static func oneLine(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
    }
}
