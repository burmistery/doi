// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Страховка от возврата красной кнопки удаления на место «Запустить/Остановить».
///
/// Дефект был не в модели, а в виде: у контейнера без сервиса карточка брала
/// единственное доступное действие — удаление. Поэтому тестов два вида: правила
/// (`CardPrimaryRules`) — перебором всех состояний, и структурный — по тексту
/// вида: в области основного действия карточки не может быть корзины.
final class CardPrimaryActionTests: XCTestCase {

    // MARK: - Правила

    /// Полный перебор: состояние контейнера × состояние среды × «есть ли сервис».
    /// Ни одна комбинация не даёт ничего, кроме разрешённых действий.
    func testPrimaryIsAlwaysOneOfAllowedActions() {
        for isOrphan in [false, true] {
            for isRunning in [false, true] {
                for stopping in [false, true] {
                    for cancellingStart in [false, true] {
                        for block in allStartBlocks {
                            let primary = CardPrimaryRules.primary(
                                isOrphan: isOrphan,
                                isRunning: isRunning,
                                stopping: stopping,
                                cancellingStart: cancellingStart,
                                startBlock: block
                            )
                            XCTAssertTrue(
                                CardPrimaryKind.allowed.contains(primary.kind),
                                "состояние isOrphan=\(isOrphan) running=\(isRunning) "
                                    + "stopping=\(stopping) cancelling=\(cancellingStart) "
                                    + "block=\(block) дало \(primary.kind)"
                            )
                        }
                    }
                }
            }
        }
    }

    /// Удаления нет в наборе действий вовсе — ни именем, ни смыслом.
    func testRemovalIsNotACardAction() {
        let names = Set(CardPrimaryKind.allCases.map { $0.rawValue.lowercased() })
        XCTAssertEqual(names, ["start", "stop", "cancelstart", "stopping", "unavailable"])
        for word in ["delete", "remove", "trash", "удал"] {
            XCTAssertFalse(names.contains(where: { $0.contains(word) }), "в наборе появилось «\(word)»")
        }
        XCTAssertEqual(CardPrimaryKind.allowed, Set(CardPrimaryKind.allCases))
    }

    /// Контейнер без сервиса: недоступно, причина словами, удаление — в меню.
    func testOrphanContainerIsUnavailableNotRemoval() {
        for isRunning in [false, true] {
            let primary = CardPrimaryRules.primary(
                isOrphan: true,
                isRunning: isRunning,
                stopping: false,
                cancellingStart: false,
                startBlock: .allowed
            )
            XCTAssertEqual(primary.kind, .unavailable, "сирота running=\(isRunning) не должен запускаться/удаляться кнопкой")
            XCTAssertFalse(primary.isActive)
            XCTAssertEqual(primary.hint, "Контейнер без сервиса: удалить — из меню (долгое нажатие)")
        }
    }

    /// Работающий контейнер: «Остановить», и только она.
    func testRunningContainerStops() {
        let primary = CardPrimaryRules.primary(
            isOrphan: false,
            isRunning: true,
            stopping: false,
            cancellingStart: false,
            startBlock: .allowed
        )
        XCTAssertEqual(primary.kind, .stop)
        XCTAssertTrue(primary.isActive)
        XCTAssertNil(primary.hint)
    }

    /// Среда не готова: кнопка остаётся запуском/остановкой, но серая и с причиной.
    func testBlockedEnvironmentKeepsStartAndStopWithHint() {
        for block in allStartBlocks where !block.isAllowed {
            let start = CardPrimaryRules.primary(
                isOrphan: false, isRunning: false, stopping: false,
                cancellingStart: false, startBlock: block
            )
            XCTAssertEqual(start.kind, .start, "среда \(block)")
            XCTAssertFalse(start.isActive, "среда \(block): кнопка обязана быть серой")
            XCTAssertEqual(start.hint, block.hint, "среда \(block)")

            let stop = CardPrimaryRules.primary(
                isOrphan: false, isRunning: true, stopping: false,
                cancellingStart: false, startBlock: block
            )
            XCTAssertEqual(stop.kind, .stop, "среда \(block)")
            XCTAssertFalse(stop.isActive, "среда \(block): остановка серой, а не красной корзиной")
            XCTAssertEqual(stop.hint, block.hint, "среда \(block)")
        }
    }

    /// Идёт запуск — кнопка отменяет его.
    func testStartingContainerCancelsStart() {
        let primary = CardPrimaryRules.primary(
            isOrphan: false, isRunning: false, stopping: false,
            cancellingStart: true, startBlock: .starting
        )
        XCTAssertEqual(primary.kind, .cancelStart)
        XCTAssertTrue(primary.isActive, "отмена запуска доступна всегда")
    }

    /// Идёт остановка — кнопка остаётся в процессе, а не превращается в удаление.
    func testStoppingContainerKeepsInProcessAction() {
        let primary = CardPrimaryRules.primary(
            isOrphan: false, isRunning: true, stopping: true,
            cancellingStart: false, startBlock: .allowed
        )
        XCTAssertEqual(primary.kind, .stopping)
        XCTAssertEqual(primary.hint, "ещё раз — добить")
    }

    // MARK: - Вид: в области основного действия нет корзины

    /// Текст вида между маркерами — это и есть основная область карточки.
    ///
    /// Проверка структурная, а не визуальная: `ServiceCardView` рисует там одну
    /// кнопку, и корзина, попавшая в этот регион, — падение теста, а не «вроде
    /// выглядит нормально» на скриншоте.
    func testCardPrimaryRegionHasNoDeletion() throws {
        let source = try cardViewSource()
        let region = try primaryRegion(in: source)
        for forbidden in ["trash", "onDelete", "onRemove", "Удалить", "destructive"] {
            XCTAssertFalse(
                region.lowercased().contains(forbidden.lowercased()),
                "в основной области карточки появилось «\(forbidden)»"
            )
        }
        XCTAssertTrue(region.contains("primaryActionButton"), "кнопка обязана считаться правилами, а не собираться на месте")
        let cardStart = try XCTUnwrap(source.range(of: "struct ServiceCardView: View"))
        let card = String(source[cardStart.lowerBound...])
        XCTAssertTrue(
            card.contains("CardPrimaryRules.primary("),
            "основное действие обязано считаться правилами ``CardPrimaryRules``"
        )
    }

    /// Удаление из карточки осталось — но только в меню по долгому нажатию.
    func testDeletionStaysInContextMenu() throws {
        let source = try cardViewSource()
        let menu = try region(in: source, from: Self.menuStart, to: Self.menuEnd)
        XCTAssertTrue(menu.contains("onDelete()"), "пункт «Удалить» обязан остаться в контекстном меню")
        XCTAssertTrue(menu.contains("Label(\"Удалить\", systemImage: \"trash\")"))
        // И этот пункт — единственное место карточки, где вообще упомянуто удаление.
        let cardStart = try XCTUnwrap(source.range(of: "struct ServiceCardView: View"))
        let card = String(source[cardStart.lowerBound...])
        XCTAssertEqual(
            card.components(separatedBy: "onDelete()").count - 1, 1,
            "удаление в карточке обязано вызываться из одного места — контекстного меню"
        )
    }

    // MARK: - Вспомогательное

    private var allStartBlocks: [StartBlock] {
        [.allowed, .starting, .paused, .failed, .idle]
    }

    private func cardViewSource() throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SteadCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // корень пакета
        let path = root.appendingPathComponent("App/Sources/Stead/Views.swift")
        return try String(contentsOf: path, encoding: .utf8)
    }

    private func primaryRegion(in source: String) throws -> String {
        try region(in: source, from: Self.primaryStart, to: Self.primaryEnd)
    }

    private func region(in source: String, from start: String, to end: String) throws -> String {
        let startRange = try XCTUnwrap(source.range(of: start), "в виде нет маркера «\(start)»")
        let rest = source[startRange.upperBound...]
        let endRange = try XCTUnwrap(rest.range(of: end), "маркер «\(start)» не закрыт")
        return String(rest[..<endRange.lowerBound])
    }

    /// Маркеры живут в `ServiceCardView`: ими обозначена ровно та строка
    /// карточки, где стоит основное действие.
    static let primaryStart = "// #card-primary-action"
    static let primaryEnd = "// #end-card-primary-action"
    /// А эти — единственное место, где карточка вызывает удаление.
    static let menuStart = "// #card-context-menu"
    static let menuEnd = "// #end-card-context-menu"
}
