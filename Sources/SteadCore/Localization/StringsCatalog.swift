// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Каталог строк интерфейса: ключ → язык → текст.
///
/// Формат — обычный JSON, а не `.xcstrings` или `.strings` в `.lproj`, по трём
/// причинам:
///
/// 1. Дерево собирается `xtool` на Linux, где `.xcstrings` не обрабатывается
///    (это инструмент Xcode). JSON читается одинаково и в приложении, и в
///    тестах ядра на Linux.
/// 2. Ядро (`SteadCore`) само собирает часть текстов интерфейса — причины
///    отказа запуска, подписи журнала. Ему нужен каталог как обычный ресурс
///    пакета, а не как таблица, которую обрабатывает только сборка iOS.
/// 3. Тесты берут строки из того же файла, что и приложение: литерал в тесте
///    не может разойтись с текстом на экране.
///
/// Ключи — смысловые (`settings.language.system`), а не русский текст. Русский
/// текст лежит значением `ru` и переносится дословно: вынос строк не меняет
/// уже отшлифованные формулировки.
public struct StringsCatalog: Sendable, Equatable {
    /// Язык-источник: он же запасной. Если перевода нет, показываем русский.
    public static let sourceLanguage = "ru"

    /// Языки каталога в порядке объявления (`ru` всегда первый).
    public let languages: [String]
    /// Строки: ключ → код языка → текст.
    public let entries: [String: [String: String]]

    public init(languages: [String], entries: [String: [String: String]]) {
        self.languages = languages
        self.entries = entries
    }

    /// Пустой каталог: `text` вернёт сам ключ. Нужен, чтобы отсутствие файла
    /// строк не валило приложение — экран должен открыться, пусть и с ключами.
    public static let empty = StringsCatalog(languages: [sourceLanguage], entries: [:])

    public var keys: [String] { entries.keys.sorted() }

    // MARK: - Загрузка

    public enum LoadError: Error, CustomStringConvertible {
        case malformed(String)

        public var description: String {
            switch self {
            case .malformed(let why): return "каталог строк: \(why)"
            }
        }
    }

    /// Разобрать JSON каталога.
    public static func decode(_ data: Data) throws -> StringsCatalog {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw LoadError.malformed("не JSON: \(error)")
        }
        guard let object = root as? [String: Any] else {
            throw LoadError.malformed("корень не объект")
        }
        guard let rawLanguages = object["languages"] as? [String], !rawLanguages.isEmpty else {
            throw LoadError.malformed("нет списка языков")
        }
        guard let rawStrings = object["strings"] as? [String: Any] else {
            throw LoadError.malformed("нет раздела strings")
        }
        var entries: [String: [String: String]] = [:]
        for (key, value) in rawStrings {
            guard let translations = value as? [String: Any] else {
                throw LoadError.malformed("строка «\(key)» не объект язык→текст")
            }
            var byLanguage: [String: String] = [:]
            for (language, text) in translations {
                guard let text = text as? String else {
                    throw LoadError.malformed("строка «\(key)» / «\(language)» не текст")
                }
                byLanguage[language] = text
            }
            entries[key] = byLanguage
        }
        // Язык-источник обязан быть в списке: на него опирается запасной путь.
        var languages = rawLanguages
        if !languages.contains(sourceLanguage) {
            languages.insert(sourceLanguage, at: 0)
        }
        return StringsCatalog(languages: languages, entries: entries)
    }

    /// Загрузить каталог из файла.
    public static func load(from url: URL) throws -> StringsCatalog {
        try decode(try Data(contentsOf: url))
    }

    /// Каталог, который лежит в бандле пакета. Ошибка не бросается наружу:
    /// отсутствие строк — не повод не показать интерфейс.
    public static func bundled() -> StringsCatalog {
        guard let url = Bundle.module.url(
            forResource: "strings",
            withExtension: "json",
            subdirectory: "Localization"
        ) else { return .empty }
        return (try? load(from: url)) ?? .empty
    }

    // MARK: - Чтение

    /// Перевод именно для этого языка. `nil` — строки нет.
    public func translation(_ key: String, language: String) -> String? {
        entries[key]?[language]
    }

    /// Текст для языка с честным запасным путём: язык → язык-источник → ключ.
    ///
    /// Ключ в ответе виден только там, где перевод забыли: это заметно на
    /// экране и в тесте, а пустая строка на месте кнопки — нет.
    ///
    /// Русский текст вместо перевода не отдаётся никогда: если языка в каталоге
    /// нет (`settings.title` без `en`), на английском экране появился бы русский
    /// заголовок — это и есть утечка, которую видит владелец, а не «мягкая
    /// деградация». Вместо него — видимый плейсхолдер `[ключ]` и запись в
    /// ``StringMisses``: такую строку видно на экране, в журнале и в страж-тесте.
    public func text(_ key: String, language: String) -> String {
        if let text = entries[key]?[language], !text.isEmpty { return text }
        if language == Self.sourceLanguage {
            if let text = entries[key]?[Self.sourceLanguage], !text.isEmpty { return text }
            return key
        }
        // Перевод отсутствует: подменять его языком-источником нельзя.
        StringMisses.shared.record(key, language: language)
        return Self.placeholder(key)
    }

    /// Видимый плейсхолдер вместо отсутствующего перевода.
    ///
    /// Скобки — не украшение: строка `[settings.title]` на экране сразу говорит
    /// «ключа нет», а голый ключ можно принять за название.
    public static func placeholder(_ key: String) -> String {
        "[\(key)]"
    }

    /// Текст с подстановкой: `strings.format("images.downloaded", language: l, 3, 5)`.
    ///
    /// Подстановки — позиционные (`%@`, `%d`), как в `Localizable.strings`:
    /// только так переводчик может переставить их местами. Подстановку делаем
    /// сами, а не через `String(format:)`: libc-формат на Linux и на iOS
    /// расходится в мелочах, а нам нужно одно поведение и в тестах, и в
    /// приложении.
    public func format(_ key: String, language: String, _ arguments: CVarArg...) -> String {
        format(key, language: language, arguments: arguments.map { $0 as Any })
    }

    /// То же, но аргументы уже собраны в массив: так строка собирается из кода,
    /// который не может развернуть вариадик (хранилище строк приложения).
    public func format(_ key: String, language: String, arguments: [Any]) -> String {
        Self.substitute(text(key, language: language), arguments: arguments)
    }

    /// Подставить аргументы в шаблон: `%@` и `%s` — как есть, `%d`/`%i` —
    /// число, `%%` — знак процента. Номер перед знаком (`%2$@`) выбирает
    /// аргумент по счёту — это нужно переводу, где порядок другой.
    public static func substitute(_ template: String, arguments: [Any]) -> String {
        guard !arguments.isEmpty else { return template }
        var result = ""
        var implicit = 0
        var index = template.startIndex
        while index < template.endIndex {
            let character = template[index]
            guard character == "%" else {
                result.append(character)
                index = template.index(after: index)
                continue
            }
            var cursor = template.index(after: index)
            guard cursor < template.endIndex else {
                result.append(character)
                break
            }
            if template[cursor] == "%" {
                result.append("%")
                index = template.index(after: cursor)
                continue
            }
            var number = ""
            while cursor < template.endIndex, template[cursor].isNumber {
                number.append(template[cursor])
                cursor = template.index(after: cursor)
            }
            var position: Int?
            if !number.isEmpty, cursor < template.endIndex, template[cursor] == "$" {
                position = Int(number)
                cursor = template.index(after: cursor)
            }
            guard cursor < template.endIndex, "@dDuUxXoOfFeEgGcCsSpaA".contains(template[cursor]) else {
                // Не подстановка (например, `%` в тексте) — оставляем как есть.
                result.append("%")
                index = template.index(after: index)
                continue
            }
            implicit += 1
            let slot = position ?? implicit
            if slot >= 1, slot <= arguments.count {
                result.append(describe(arguments[slot - 1]))
            }
            index = template.index(after: cursor)
        }
        return result
    }

    /// Значение аргумента словами: `Int` без хвоста `.0`, строка как есть.
    private static func describe(_ value: Any) -> String {
        switch value {
        case let value as String: return value
        case let value as Int: return String(value)
        case let value as Double:
            return value.rounded() == value ? String(Int(value)) : String(value)
        case let value as Bool: return value ? "1" : "0"
        default: return String(describing: value)
        }
    }

    /// Строки, для которых нет перевода на язык.
    public func missing(in language: String) -> [String] {
        entries
            .filter { ($0.value[language] ?? "").isEmpty }
            .keys
            .sorted()
    }

    /// Номера позиционных подстановок в строке: `("Привет, %@ — %d")` → `[1, 2]`.
    ///
    /// Публично, потому что на этом стоит тест соответствия перевода оригиналу:
    /// если в английском потерялся `%d`, экран покажет «3» вместо числа.
    public static func placeholders(in text: String) -> [Int] {
        var result: [Int] = []
        var implicit = 0
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index] == "%" else {
                index = text.index(after: index)
                continue
            }
            var cursor = text.index(after: index)
            guard cursor < text.endIndex else { break }
            if text[cursor] == "%" {  // «%%» — это литеральный процент
                index = text.index(after: cursor)
                continue
            }
            var number = ""
            while cursor < text.endIndex, text[cursor].isNumber {
                number.append(text[cursor])
                cursor = text.index(after: cursor)
            }
            var position: Int?
            if !number.isEmpty, cursor < text.endIndex, text[cursor] == "$" {
                position = Int(number)
                cursor = text.index(after: cursor)
            }
            if cursor < text.endIndex, "@dDuUxXoOfFeEgGcCsSpaA".contains(text[cursor]) {
                implicit += 1
                let slot = position ?? implicit
                if !result.contains(slot) { result.append(slot) }
                cursor = text.index(after: cursor)
            }
            index = cursor
        }
        return result.sorted()
    }
}

/// Выбранный язык интерфейса.
public enum AppLanguage: String, CaseIterable, Sendable, Identifiable {
    /// «Как в системе»: язык берётся из списка предпочтений iOS.
    case system
    case ru
    case en

    public var id: String { rawValue }

    /// Код языка для каталога. `nil` — решает система.
    public var code: String? { self == .system ? nil : rawValue }

    /// Ключ строки с названием языка в переключателе.
    public var titleKey: String { "language.\(rawValue)" }
}

/// Правило выбора языка: явный выбор сильнее системного, системный — сильнее
/// языка-источника.
public enum LanguageResolver {
    /// `systemLanguages` — в порядке предпочтения (`Locale.preferredLanguages`),
    /// допускаются региональные формы (`en-US`, `de-AT`).
    public static func resolve(
        preference: AppLanguage,
        systemLanguages: [String],
        available: [String],
        base: String = StringsCatalog.sourceLanguage
    ) -> String {
        if let code = preference.code {
            return available.contains(code) ? code : base
        }
        return system(systemLanguages, available: available, base: base)
    }

    /// Первый системный язык, который есть в каталоге. Иначе — язык-источник.
    public static func system(
        _ systemLanguages: [String],
        available: [String],
        base: String = StringsCatalog.sourceLanguage
    ) -> String {
        for raw in systemLanguages {
            let code = raw.split(separator: "-").first.map(String.init)?.lowercased() ?? ""
            if !code.isEmpty, available.contains(code) { return code }
        }
        return base
    }
}

/// Склонение по числу для языка каталога.
///
/// Русский: `one` (1), `few` (2–4), `many` (0, 5–20). Английский и прочие:
/// `one` (1) и `other`. Строки лежат под ключами `<base>.one/.few/.many/.other`;
/// чего нет — берётся `<base>`, чего нет и там — сам ключ.
public enum LocalizedPlural {
    public static func form(language: String, count: Int) -> String {
        switch language {
        case "ru":
            let tens = abs(count) % 100
            if (11...14).contains(tens) { return "many" }
            switch tens % 10 {
            case 1: return "one"
            case 2...4: return "few"
            default: return "many"
            }
        default:
            return abs(count) == 1 ? "one" : "other"
        }
    }
}

public extension StringsCatalog {
    /// Форма множественного числа для `count` на языке `language`.
    ///
    /// Ключи пишутся как `<base>.one`, `<base>.few`, `<base>.many`, `<base>.other`;
    /// подстановка числа делается вызывающим (`format`), потому что порядок
    /// «3 контейнера» и «3 containers» в переводе может отличаться.
    func plural(_ base: String, count: Int, language: String) -> String {
        let form = LocalizedPlural.form(language: language, count: count)
        let key = "\(base).\(form)"
        if entries[key] != nil { return text(key, language: language) }
        // Английскому достаточно one/other, русскому many: если конкретной
        // формы нет, пробуем остальные прежде, чем сдаться.
        for fallback in ["many", "other", "one", "few"] {
            let key = "\(base).\(fallback)"
            if entries[key] != nil { return text(key, language: language) }
        }
        return text(base, language: language)
    }
}
