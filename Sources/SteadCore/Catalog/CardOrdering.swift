// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Порядок карточек на главном экране: работающие сверху, внутри — по имени,
/// при равных именах — по id.
///
/// Зачем отдельное правило. Владелец зажал `excalidraw` и выбрал «Настройки» —
/// открылись настройки соседнего `memos`. Причина не в меню, а в порядке:
/// сравнение было «работает? → имя», и у карточек с одинаковым именем
/// (или с равным сравнением) порядок оказывался произвольным — `sorted` не
/// обещает устойчивости. Список перерисовывается каждые 15 секунд, строки
/// переезжают под открытым меню, и пункт, нажатый на одной строке, достаётся
/// другой.
///
/// Правило: порядок — чистая функция от (работает, имя, id). Третье поле
/// (id) делает сравнение полным, поэтому одинаковых элементов не бывает и
/// строки между перерисовками не меняются местами.
public enum CardOrdering {
    /// Сортирует карточки: работающие первыми, затем по имени, затем по id.
    ///
    /// Сравнение полное: при равных имени и состоянии решает id, и порядок
    /// больше не зависит от внутреннего алгоритма `sorted`.
    public static func sorted<Item>(
        _ items: [Item],
        running: (Item) -> Bool,
        name: (Item) -> String,
        id: (Item) -> String
    ) -> [Item] {
        items.sorted { lhs, rhs in
            let lhsRunning = running(lhs)
            let rhsRunning = running(rhs)
            if lhsRunning != rhsRunning { return lhsRunning }
            let lhsName = name(lhs)
            let rhsName = name(rhs)
            let order = lhsName.localizedCaseInsensitiveCompare(rhsName)
            if order != .orderedSame { return order == .orderedAscending }
            // Равные имена (или «одинаковое сравнение»): решает id, а не случай.
            return id(lhs) < id(rhs)
        }
    }

    /// Оставляет по одной карточке на id.
    ///
    /// Дубль id ломает список в SwiftUI: две строки делят одну identity, и
    /// нажатие на одной достаётся другой — тот же «нажал один, открылся
    /// другой». Дубль возможен, если контейнер попал в снимок дважды или у
    /// контейнера без сервиса id совпал с чьим-то ещё: показываем первый.
    public static func unique<Item>(_ items: [Item], id: (Item) -> String) -> [Item] {
        var seen = Set<String>()
        var result: [Item] = []
        for item in items where seen.insert(id(item)).inserted {
            result.append(item)
        }
        return result
    }
}
