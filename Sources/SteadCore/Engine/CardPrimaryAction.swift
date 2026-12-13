// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Какое действие стоит в **основной области** карточки контейнера.
///
/// Правило появилось после вопроса владельца: «почему иногда появляется красная
/// кнопка с удалением на месте кнопки запуска/остановки?». Красная корзина
/// появлялась у контейнера без записи сервиса («работает без сервиса»): играть
/// ей было нечем, и интерфейс подставлял единственное доступное действие —
/// удаление. Но удаление — не действие карточки, а действие списка: оно живёт в
/// контекстном меню по долгому нажатию и в режиме «Выбрать несколько»
/// (`t_ef6fc241`).
///
/// Поэтому набор здесь закрыт и проверяется тестом: `start`, `stop`,
/// `cancelStart`, `stopping`, `unavailable`. Удаления в нём нет ни в одном
/// состоянии — ни при `starting`, ни при `running`, ни при `stopping`, ни у
/// упавшего, ни у осиротевшего контейнера, ни при недоступной среде.
public enum CardPrimaryKind: String, CaseIterable, Equatable, Sendable {
    /// «Запустить»: контейнер остановлен, среда готова.
    case start
    /// «Остановить»: контейнер работает.
    case stop
    /// Идёт запуск — кнопка отменяет его, а не показывает удаление.
    case cancelStart
    /// Идёт остановка — кнопка добивает контейнер (SIGKILL).
    case stopping
    /// Действия нет: причина словами. Так выглядит контейнер без сервиса —
    /// запускать его нечем, а удаление в основной области не появляется.
    case unavailable

    /// Всё, что карточка имеет право показать крупной кнопкой.
    ///
    /// Список явный, а не «все case»: тест на primary-действие читает именно
    /// его, и новое действие обязано быть добавлено здесь осознанно.
    public static let allowed: Set<CardPrimaryKind> = [
        .start, .stop, .cancelStart, .stopping, .unavailable,
    ]
}

/// Одно действие карточки с причиной, если оно сейчас недоступно.
public struct CardPrimaryAction: Equatable, Sendable {
    public let kind: CardPrimaryKind
    /// Почему кнопка серая — короткой фразой. `nil` — кнопка активна.
    public let hint: String?
    /// Можно ли нажать сейчас. Серая кнопка не мёртвая: тап называет причину.
    public let isActive: Bool

    public init(kind: CardPrimaryKind, hint: String?, isActive: Bool) {
        self.kind = kind
        self.hint = hint
        self.isActive = isActive
    }
}

/// Правила выбора основного действия: только состояние контейнера и среды.
///
/// Отдельно от вида — чтобы «удаления здесь нет» проверялось тестом на хосте, а
/// не глазами по скриншоту.
public enum CardPrimaryRules {
    /// - Parameters:
    ///   - isOrphan: контейнер без записи сервиса (`service == nil`).
    ///   - isRunning: контейнер работает прямо сейчас.
    ///   - stopping: остановка уже начата.
    ///   - cancellingStart: идёт запуск, который можно отменить.
    ///   - startBlock: готова ли среда (``StartBlock``).
    public static func primary(
        isOrphan: Bool,
        isRunning: Bool,
        stopping: Bool,
        cancellingStart: Bool,
        startBlock: StartBlock
    ) -> CardPrimaryAction {
        // Контейнер без сервиса: запускать его нечем, а красная корзина на месте
        // «Запустить» — ровно тот дефект, ради которого написаны эти правила.
        // Удаление — в меню по долгому нажатию и в «Выбрать несколько».
        if isOrphan {
            return CardPrimaryAction(
                kind: .unavailable,
                hint: "Контейнер без сервиса: удалить — из меню (долгое нажатие)",
                isActive: false
            )
        }
        // Отмена запуска доступна всегда: это уже начатая работа, её надо уметь
        // прервать, даже пока среда поднимается.
        if cancellingStart {
            return CardPrimaryAction(kind: .cancelStart, hint: nil, isActive: true)
        }
        // Остановка идёт: кнопка остаётся в процессе («ещё раз — добить»), а не
        // превращается в удаление.
        if stopping {
            return CardPrimaryAction(kind: .stopping, hint: "ещё раз — добить", isActive: true)
        }
        if isRunning {
            return CardPrimaryAction(
                kind: .stop,
                hint: startBlock.hint,
                isActive: startBlock.isAllowed
            )
        }
        return CardPrimaryAction(
            kind: .start,
            hint: startBlock.hint,
            isActive: startBlock.isAllowed
        )
    }
}
