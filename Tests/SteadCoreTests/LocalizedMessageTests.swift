// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Сообщение ядра: ключ и аргументы, текст появляется только с каталогом.
///
/// Тесты держат ключи и аргументы, а не формулировки: правка перевода в
/// каталоге не должна ронять тест ядра.
final class LocalizedMessageTests: XCTestCase {
    private var catalog: StringsCatalog { StringsCatalog.bundled() }

    func testTextComesFromCatalog() {
        let message = LocalizedMessage("boot.failure.image.missing")
        let ru = message.text(using: catalog, language: "ru")
        let en = message.text(using: catalog, language: "en")
        XCTAssertNotEqual(ru, "boot.failure.image.missing", "ключ не подменяет текст")
        XCTAssertNotEqual(ru, en, "перевод отличается от оригинала")
        XCTAssertEqual(ru, catalog.text("boot.failure.image.missing", language: "ru"))
    }

    func testNumbersAreSubstituted() {
        let message = LocalizedMessage(
            "boot.failure.no.space",
            .number(120),
            .number(2_800)
        )
        for language in catalog.languages {
            let text = message.text(using: catalog, language: language)
            XCTAssertTrue(text.contains("120"), "свободное место: \(text)")
            XCTAssertTrue(text.contains("2800"), "нужное место: \(text)")
        }
    }

    func testNestedMessageIsRenderedBeforeSubstitution() {
        let inner = LocalizedMessage("boot.failure.image.corrupt")
        let outer = LocalizedMessage("boot.failure.message", .message(inner), .text("совет"))
        let text = outer.text(using: catalog, language: "ru")
        XCTAssertFalse(text.contains("%@"), "подстановки не остаются в тексте: \(text)")
        XCTAssertTrue(text.contains(inner.text(using: catalog, language: "ru")))
    }

    func testPluralPicksFormByLanguage() {
        let message = LocalizedMessage.plural("boot.duration.minutes", count: 3)
        let ru = message.text(using: catalog, language: "ru")
        let en = message.text(using: catalog, language: "en")
        XCTAssertEqual(
            ru,
            StringsCatalog.substitute(catalog.text("boot.duration.minutes.few", language: "ru"), arguments: [3])
        )
        XCTAssertEqual(
            en,
            StringsCatalog.substitute(catalog.text("boot.duration.minutes.other", language: "en"), arguments: [3])
        )
        XCTAssertTrue(ru.contains("3"), "число подставлено: \(ru)")
    }

    func testPlaceholdersAreValuesNotText() {
        let message = LocalizedMessage(
            "start.failure.reason.port.holder",
            .number(5230),
            .text("web")
        )
        XCTAssertEqual(message.placeholders, ["5230", "web"])
        XCTAssertEqual(message.logText, "start.failure.reason.port.holder(5230, web)")
        XCTAssertEqual(LocalizedMessage("boot.failure.unknown").logText, "boot.failure.unknown")
    }

    func testMissingKeyShowsItself() {
        let message = LocalizedMessage("нет.такого.ключа", .number(1))
        XCTAssertEqual(message.text(using: catalog, language: "ru"), "нет.такого.ключа")
        XCTAssertEqual(message.text(using: .empty, language: "ru"), "нет.такого.ключа")
    }

    func testPluralCountIsFirstPlaceholder() {
        let message = LocalizedMessage.plural("boot.duration.minutes", count: 2)
        XCTAssertEqual(message.placeholders, ["2"])
        XCTAssertEqual(message.messageKeys, ["boot.duration.minutes"])
    }
}

private extension LocalizedMessage {
    /// Ключи сообщения и всех вложенных: чтобы тест видел весь набор.
    var messageKeys: [String] {
        var keys = [key]
        for value in values {
            if case .message(let nested) = value { keys.append(contentsOf: nested.messageKeys) }
        }
        return keys
    }
}
