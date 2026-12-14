// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Слова тупика: когда приложение просит «закрыть и открыть», оно обязано
/// сказать, почему по-другому нельзя.
///
/// Жалоба владельца (14.12): «кнопка перезапуска Docker не работает — предлагает
/// переоткрыть приложение». Тупик остаётся только там, где он настоящий: поток
/// QEMU жив и держит порты, или библиотеку движка не выгрузить. Но и там текст
/// обязан называть причину — иначе совет выглядит отговоркой.
final class DeadEndWordingTests: XCTestCase {
    private var catalog: StringsCatalog { StringsCatalog.bundled() }

    /// Признаки объяснения: чем именно тупик оправдан.
    private static let explanations = ["библиотек", "поток qemu", "порт"]

    func testCloseAppAdviceAlwaysExplainsWhy() {
        for key in catalog.keys {
            let ru = catalog.text(key, language: "ru").lowercased()
            let asks = ru.contains("закройте приложение") || ru.contains("закрыть и открыть")
            guard asks else { continue }
            XCTAssertTrue(
                Self.explanations.contains { ru.contains($0) },
                "\(key): просят закрыть приложение, не сказав почему — «\(ru)»"
            )
            let en = catalog.text(key, language: "en").lowercased()
            XCTAssertTrue(
                en.contains("library") || en.contains("qemu thread") || en.contains("ports"),
                "\(key): в английском тексте нет причины тупика — «\(en)»"
            )
        }
    }

    /// Отказ снять паузу — не тупик: движок жив, и «Перезапустить» начинает
    /// загрузку заново. Совет обязан вести туда, а не в переоткрытие.
    func testResumeFailureOffersRestart() {
        for language in catalog.languages {
            let text = catalog.text("error.docker.resume.failed", language: language)
            let lowered = text.lowercased()
            XCTAssertFalse(lowered.isEmpty, "нет перевода \(language)")
            XCTAssertFalse(
                lowered.contains("закройте приложение") || lowered.contains("close the app"),
                "\(language): снятие паузы лечится перезапуском, а не переоткрытием — «\(text)»"
            )
            XCTAssertTrue(
                lowered.contains("перезапуст") || lowered.contains("restart"),
                "\(language): совет должен называть действие — «\(text)»"
            )
        }
    }
}
