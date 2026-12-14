// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// «Закройте приложение и откройте заново» — запрещённый текст (карточка
/// t_99225463): остановка движка обязана завершаться, а при неудаче приложение
/// повторяет попытку само.
final class DeadEndWordingTests: XCTestCase {
    private var catalog: StringsCatalog { StringsCatalog.bundled() }

    /// Формулировки тупика: ни одна строка каталога не имеет права просить
    /// переоткрыть приложение.
    private static let forbidden = [
        "закройте приложение",
        "закрыть и открыть",
        "закрытие приложения",
        "quit the app",
        "close the app",
        "closed and opened again",
        "launched again",
    ]

    func testNoCatalogStringAsksToCloseAndReopenTheApp() {
        var violations: [String] = []
        for key in catalog.keys {
            for language in catalog.languages {
                let text = catalog.text(key, language: language).lowercased()
                for phrase in Self.forbidden where text.contains(phrase) {
                    violations.append("\(key) [\(language)]: «\(text)»")
                }
            }
        }
        XCTAssertTrue(violations.isEmpty, violations.joined(separator: "\n"))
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
