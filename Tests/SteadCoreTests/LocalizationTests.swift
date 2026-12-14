// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Каталог строк и выбор языка.
///
/// Тесты не держат русских литералов: ожидаемые тексты берутся из того же
/// каталога, что и приложение. Иначе тест остаётся зелёным, когда экран уже
/// говорит другое.
final class LocalizationTests: XCTestCase {
    private var catalog: StringsCatalog { StringsCatalog.bundled() }

    func testBundledCatalogLoads() {
        let strings = catalog
        XCTAssertNotEqual(strings, StringsCatalog.empty)
        XCTAssertEqual(strings.languages.first, StringsCatalog.sourceLanguage)
        XCTAssertTrue(strings.languages.contains("ru"))
        XCTAssertTrue(strings.languages.contains("en"))
        XCTAssertFalse(strings.keys.isEmpty)
    }

    func testNoEmptyTranslations() {
        for key in catalog.keys {
            for language in catalog.languages {
                let text = catalog.translation(key, language: language) ?? ""
                XCTAssertFalse(text.isEmpty, "пустой перевод: \(key) / \(language)")
            }
        }
    }

    func testCatalogLanguagesAreSelectable() {
        for language in catalog.languages {
            XCTAssertNotNil(AppLanguage(rawValue: language), "язык \(language) не в переключателе")
        }
    }

    func testEveryLanguageHasTitle() {
        for option in AppLanguage.allCases {
            for language in catalog.languages {
                let title = catalog.translation(option.titleKey, language: language)
                XCTAssertEqual(title?.isEmpty, false, "нет названия \(option.rawValue) на \(language)")
            }
        }
    }

    func testPlaceholdersMatchBetweenLanguages() {
        let source = StringsCatalog.sourceLanguage
        for key in catalog.keys {
            let original = StringsCatalog.placeholders(in: catalog.text(key, language: source))
            for language in catalog.languages where language != source {
                let translated = StringsCatalog.placeholders(in: catalog.text(key, language: language))
                XCTAssertEqual(
                    original,
                    translated,
                    "подстановки расходятся: \(key) / \(language): \(original) ≠ \(translated)"
                )
            }
        }
    }

    /// Отсутствующий перевод не подменяется языком-источником.
    ///
    /// Раньше здесь ожидался русский текст — именно так на английском экране
    /// появлялся русский заголовок. Теперь на месте перевода — видимый
    /// плейсхолдер, а промах записан.
    func testMissingTranslationIsPlaceholderNotSource() {
        let partial = StringsCatalog(
            languages: ["ru", "en"],
            entries: ["only.ru": ["ru": "Только по-русски"]]
        )
        StringMisses.shared.reset()
        let english = partial.text("only.ru", language: "en")
        XCTAssertFalse(english.contains("Только"), "на английский экран попал русский текст: \(english)")
        XCTAssertEqual(english, StringsCatalog.placeholder("only.ru"))
        XCTAssertEqual(StringMisses.shared.keys(for: "en"), ["only.ru"])
        // Источник на своём языке отдаётся как есть — это не промах.
        XCTAssertEqual(partial.text("only.ru", language: "ru"), "Только по-русски")
    }

    func testUnknownKeyIsVisible() {
        XCTAssertEqual(catalog.text("no.such.key", language: "ru"), "no.such.key")
    }

    func testLanguageResolution() {
        let available = ["ru", "en"]
        XCTAssertEqual(
            LanguageResolver.resolve(preference: .en, systemLanguages: ["ru-RU"], available: available),
            "en"
        )
        XCTAssertEqual(
            LanguageResolver.resolve(preference: .system, systemLanguages: ["en-GB"], available: available),
            "en"
        )
        XCTAssertEqual(
            LanguageResolver.resolve(preference: .system, systemLanguages: ["ru-RU"], available: available),
            "ru"
        )
        // Языка системы нет в каталоге — говорим на языке-источнике.
        XCTAssertEqual(
            LanguageResolver.resolve(preference: .system, systemLanguages: ["de-DE"], available: available),
            "ru"
        )
        // Первый поддерживаемый в списке предпочтений побеждает.
        XCTAssertEqual(
            LanguageResolver.resolve(
                preference: .system,
                systemLanguages: ["de-DE", "en-US", "ru-RU"],
                available: available
            ),
            "en"
        )
        // Пустой список предпочтений (бывает в тестах и при необычной сборке).
        XCTAssertEqual(
            LanguageResolver.resolve(preference: .system, systemLanguages: [], available: available),
            "ru"
        )
    }

    func testExplicitUnknownLanguageFallsBackToSource() {
        let resolved = LanguageResolver.resolve(preference: .en, systemLanguages: ["en-US"], available: ["ru"])
        XCTAssertEqual(resolved, StringsCatalog.sourceLanguage)
    }

    func testPluralForms() {
        let ru = StringsCatalog.sourceLanguage
        XCTAssertEqual(LocalizedPlural.form(language: ru, count: 1), "one")
        XCTAssertEqual(LocalizedPlural.form(language: ru, count: 2), "few")
        XCTAssertEqual(LocalizedPlural.form(language: ru, count: 5), "many")
        XCTAssertEqual(LocalizedPlural.form(language: ru, count: 11), "many")
        XCTAssertEqual(LocalizedPlural.form(language: ru, count: 21), "one")
        XCTAssertEqual(LocalizedPlural.form(language: "en", count: 1), "one")
        XCTAssertEqual(LocalizedPlural.form(language: "en", count: 0), "other")
        XCTAssertEqual(LocalizedPlural.form(language: "en", count: 7), "other")
    }

    func testPluralText() {
        let base = "resources.cores"
        XCTAssertNotNil(catalog.entries["\(base).one"])
        XCTAssertNotNil(catalog.entries["\(base).other"])

        let ru = StringsCatalog.sourceLanguage
        let ruOne = catalog.plural(base, count: 1, language: ru)
        let ruFew = catalog.plural(base, count: 3, language: ru)
        let enOne = catalog.plural(base, count: 1, language: "en")
        let enMany = catalog.plural(base, count: 3, language: "en")

        // Формы разные — иначе склонение не работает вовсе.
        XCTAssertNotEqual(ruOne, ruFew)
        XCTAssertNotEqual(enOne, enMany)
        // Каждая форма — шаблон с числом, а не готовое число.
        for template in [ruOne, ruFew, enOne, enMany] {
            XCTAssertEqual(StringsCatalog.placeholders(in: template).count, 1, "нет подстановки: \(template)")
        }
        XCTAssertTrue(catalog.format("\(base).one", language: "en", 1).contains("1"))
    }

    func testFormatSubstitutes() {
        let text = catalog.format("resources.memory.value", language: "ru", 2048)
        XCTAssertTrue(text.contains("2048"))
        XCTAssertFalse(text.contains("%d"))
    }

    func testFormatWithoutPlaceholders() {
        let key = "tab.settings"
        let expected = catalog.text(key, language: "ru")
        XCTAssertEqual(catalog.format(key, language: "ru"), expected)
    }

    func testPlaceholderParsing() {
        XCTAssertEqual(StringsCatalog.placeholders(in: "без чисел"), [])
        XCTAssertEqual(StringsCatalog.placeholders(in: "100 %% и всё"), [])
        XCTAssertEqual(StringsCatalog.placeholders(in: "%d контейнера"), [1])
        XCTAssertEqual(StringsCatalog.placeholders(in: "%2$@ из %1$d"), [1, 2])
        XCTAssertEqual(StringsCatalog.placeholders(in: "%@ → %@"), [1, 2])
    }

    func testMalformedCatalogIsReported() {
        XCTAssertThrowsError(try StringsCatalog.decode(Data("{}".utf8))) { error in
            guard let error = error as? StringsCatalog.LoadError else {
                return XCTFail("ожидали LoadError, получили \(error)")
            }
            XCTAssertTrue(error.description.contains("языков"))
        }
    }
}
