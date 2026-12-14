// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Действие и выделение — по id контейнера, а не по месту в списке.
///
/// Сценарий владельца: зажал `excalidraw` (блок прямо над `memos`), выбрал
/// «Настройки» — открылись настройки `memos`. Список перерисовывается раз в
/// 15 секунд, карточки переезжают, и действие, помнящее позицию, попадает в
/// соседа. Здесь проверяется обратное: нажатие помнит id и достаёт ту же
/// карточку, даже если список успел перестроиться, а исчезнувшая карточка не
/// подменяется соседом.
final class CardSelectionTests: XCTestCase {
    private struct Card: Equatable {
        let id: String
        let name: String
    }

    /// Пять контейнеров с одинаковым именем — как `excalidraw`/`memos` у
    /// владельца, где имя ничего не различает и решает только id.
    private var fiveCards: [Card] {
        ["c1", "c2", "c3", "c4", "c5"].map { Card(id: $0, name: "block") }
    }

    private func resolve(_ id: String, in cards: [Card]) -> Card? {
        CardSelection.resolve(id, in: cards, id: { $0.id })
    }

    // MARK: - Меню и свайпы

    func testActionHitsPressedCardAfterMiddleRemoval() {
        var cards = fiveCards
        let pressed = "c4"
        cards.removeAll { $0.id == "c2" }

        XCTAssertEqual(resolve(pressed, in: cards)?.id, pressed)
    }

    func testActionHitsPressedCardAfterResort() {
        let cards = fiveCards
        let pressed = "c5"
        // Пересортировка: работающие наверх, порядок внутри — другой.
        let resorted = [cards[3], cards[0], cards[4], cards[2], cards[1]]

        XCTAssertEqual(resolve(pressed, in: resorted)?.id, pressed)
        // Позиция как ключ здесь уже не работает: у `c5` было 4, стало 2.
        XCTAssertEqual(resorted.firstIndex { $0.id == pressed }, 2)
    }

    func testActionIsSkippedWhenPressedCardDisappeared() {
        var cards = fiveCards
        let pressed = "c3"
        cards.removeAll { $0.id == pressed }

        XCTAssertNil(resolve(pressed, in: cards), "исчезнувшая карточка не заменяется соседом")
    }

    func testActionDoesNotFallBackToPosition() {
        var cards = fiveCards
        // Позиция, которую запомнили бы по старому коду.
        let pressedIndex = 3
        let pressed = cards[pressedIndex].id  // c4
        cards.removeFirst()

        // По индексу нажали бы в c5 — в соседа. По id — в c4.
        XCTAssertEqual(cards[pressedIndex].id, "c5")
        XCTAssertEqual(resolve(pressed, in: cards)?.id, "c4")
    }

    func testResolvePrefersIDOverEqualName() {
        // Имена совпадают (у пользователя это бывает после переименования):
        // различить карточки может только id.
        let cards = [
            Card(id: "excalidraw-a3f1", name: "block"),
            Card(id: "memos-b7c2", name: "block")
        ]

        XCTAssertEqual(resolve("memos-b7c2", in: cards)?.id, "memos-b7c2")
        XCTAssertEqual(resolve("excalidraw-a3f1", in: cards)?.id, "excalidraw-a3f1")
    }

    // MARK: - Мультивыбор

    func testSelectionFollowsIDsWhenListChanges() {
        var cards = fiveCards
        let selection: Set<String> = ["c4"]

        cards.removeAll { $0.id == "c1" }

        XCTAssertEqual(
            CardSelection.selected(selection, from: cards, id: { $0.id }).map { $0.id },
            ["c4"],
            "отметка осталась на том же контейнере, а не на занявшем его место"
        )
    }

    func testSelectionAfterRemovingSelectedCardIsEmpty() {
        var cards = fiveCards
        let selection: Set<String> = ["c3"]
        cards.removeAll { $0.id == "c3" }

        XCTAssertTrue(CardSelection.selected(selection, from: cards, id: { $0.id }).isEmpty)
    }

    func testSelectionKeepsListOrder() {
        let selection: Set<String> = ["c5", "c1"]

        XCTAssertEqual(
            CardSelection.selected(selection, from: fiveCards, id: { $0.id }).map { $0.id },
            ["c1", "c5"]
        )
    }
}
