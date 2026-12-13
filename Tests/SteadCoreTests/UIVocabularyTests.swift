// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest

/// Страж словаря интерфейса (ADR 0006): в пользовательских строках нет
/// внутреннего жаргона.
///
/// Пользовательская строка — строковый литерал, в котором есть кириллица.
/// Латинские литералы — это имена файлов (`qemu.log`), ключи Docker и
/// машинные коды (`BOOT-EXIT`): человек их видит только в «Подробностях»,
/// и запрет касается текста, а не кодов. Интерполяции `\(…)` из проверки
/// исключены: там имена переменных, а не слова для человека.
final class UIVocabularyTests: XCTestCase {
    /// Слово и шаблон его словоформ. Список — из ADR 0006 и карточки.
    /// `(?i)` обязателен: в интерфейсе слово часто стоит в начале фразы
    /// («Сервис не запущен»), и страж без него пропускал бы такие строки.
    private static let banned: [(word: String, pattern: String)] = [
        ("сервис", #"(?i)(?<![\p{L}])(?:сервис(?:а|у|ом|е|ы|ов|ам|ами|ах)?)(?![\p{L}])"#),
        ("среда", #"(?i)(?<![\p{L}])(?:сред(?:а|ы|е|у|ой|ам|ами|ах))(?![\p{L}])"#),
        ("том", #"(?i)(?<![\p{L}])(?:том(?:а|у|ом|е|ы|ов|ам|ами|ах)?)(?![\p{L}])"#),
        ("снимок", #"(?i)(?<![\p{L}])(?:сним(?:ок|ка|ку|ком|ке|ки|ков|кам|ками|ках))(?![\p{L}])"#),
        ("qemu", #"(?i)(?<![\p{L}])qemu(?![\p{L}])"#),
        ("abort", #"(?i)(?<![\p{L}])abort(?![\p{L}])"#),
        ("snapshot", #"(?i)(?<![\p{L}])snapshot(?![\p{L}])"#),
        ("restore", #"(?i)(?<![\p{L}])restore(?![\p{L}])"#),
        ("boot", #"(?i)(?<![\p{L}])boot(?![\p{L}])"#)
    ]

    func testNoBannedWordsInUserFacingStrings() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        var files = 0
        var violations: [String] = []
        for directory in ["App/Sources/Stead", "Sources/SteadCore"] {
            let base = root.appendingPathComponent(directory)
            let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)
            while let url = enumerator?.nextObject() as? URL {
                guard url.pathExtension == "swift" else { continue }
                files += 1
                let source = try String(contentsOf: url, encoding: .utf8)
                for (line, text) in Self.literals(in: source) where Self.hasCyrillic(text) {
                    for (word, pattern) in Self.banned
                    where text.range(of: pattern, options: .regularExpression) != nil {
                        violations.append("\(url.lastPathComponent):\(line): «\(word)» в «\(text)»")
                    }
                }
            }
        }
        XCTAssertGreaterThan(files, 20, "исходники не найдены — страж не должен молчать")
        XCTAssertTrue(
            violations.isEmpty,
            "в интерфейсе остался внутренний жаргон (ADR 0006):\n" + violations.joined(separator: "\n")
        )
    }

    /// Сам страж обязан падать на запрещённом слове и не трогать комментарии
    /// и правильные слова. Без этого тест выше мог бы «зеленеть» пустотой.
    func testGuardCatchesBannedWord() {
        XCTAssertFalse(Self.violations(in: #"Text("Среда загружается")"#).isEmpty)
        XCTAssertFalse(Self.violations(in: #"Text("Добавить сервис")"#).isEmpty)
        XCTAssertFalse(Self.violations(in: #"Text("Создать том")"#).isEmpty)
        XCTAssertFalse(Self.violations(in: #"Text("код engine abort")"#).isEmpty)
        // Заглавная буква в начале фразы — самый частый случай в UI.
        XCTAssertFalse(Self.violations(in: #"Text("Сервис не запущен")"#).isEmpty)
        XCTAssertFalse(Self.violations(in: #"Text("Снимок готов")"#).isEmpty)
        XCTAssertTrue(Self.violations(in: "// среда и сервис в комментарии").isEmpty)
        XCTAssertTrue(Self.violations(in: #"Text("Docker загружается")"#).isEmpty)
        XCTAssertTrue(Self.violations(in: #"Text("Папка с данными пуста")"#).isEmpty)
        XCTAssertTrue(Self.violations(in: #"Text("Образ не скачан")"#).isEmpty)
    }

    // MARK: - Разбор исходников

    private static func violations(in source: String) -> [String] {
        var found: [String] = []
        for (line, text) in literals(in: source) where hasCyrillic(text) {
            for (word, pattern) in banned
            where text.range(of: pattern, options: .regularExpression) != nil {
                found.append("\(line): «\(word)» в «\(text)»")
            }
        }
        return found
    }

    private static func hasCyrillic(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
    }

    /// Строковые литералы файла: (строка, текст без интерполяций). Комментарии
    /// пропускаются; многострочные `"""` поддержаны.
    private static func literals(in source: String) -> [(Int, String)] {
        let chars = Array(source)
        var index = 0
        var line = 1
        var result: [(Int, String)] = []

        func skipInterpolation() {
            guard index < chars.count, chars[index] == "\\",
                  index + 1 < chars.count, chars[index + 1] == "(" else { return }
            index += 2
            var depth = 1
            while index < chars.count, depth > 0 {
                if chars[index] == "(" { depth += 1 }
                if chars[index] == ")" { depth -= 1 }
                if chars[index] == "\n" { line += 1 }
                index += 1
            }
        }

        while index < chars.count {
            let char = chars[index]
            if char == "\n" {
                line += 1
                index += 1
                continue
            }
            if char == "/", index + 1 < chars.count, chars[index + 1] == "/" {
                while index < chars.count, chars[index] != "\n" { index += 1 }
                continue
            }
            if char == "/", index + 1 < chars.count, chars[index + 1] == "*" {
                index += 2
                while index + 1 < chars.count, !(chars[index] == "*" && chars[index + 1] == "/") {
                    if chars[index] == "\n" { line += 1 }
                    index += 1
                }
                index = min(index + 2, chars.count)
                continue
            }
            guard char == "\"" else {
                index += 1
                continue
            }

            let startLine = line
            let multiline = index + 2 < chars.count && chars[index + 1] == "\"" && chars[index + 2] == "\""
            index += multiline ? 3 : 1
            var text = ""
            while index < chars.count {
                if multiline, index + 2 < chars.count,
                   chars[index] == "\"", chars[index + 1] == "\"", chars[index + 2] == "\"" {
                    index += 3
                    break
                }
                if !multiline, chars[index] == "\"" {
                    index += 1
                    break
                }
                if chars[index] == "\\", index + 1 < chars.count, chars[index + 1] == "(" {
                    skipInterpolation()
                    continue
                }
                if chars[index] == "\\", index + 1 < chars.count {
                    text.append(chars[index])
                    text.append(chars[index + 1])
                    index += 2
                    continue
                }
                if chars[index] == "\n" { line += 1 }
                text.append(chars[index])
                index += 1
            }
            result.append((startLine, text))
        }
        return result
    }
}
