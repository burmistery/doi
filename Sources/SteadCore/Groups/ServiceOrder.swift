// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Пользовательский порядок карточек контейнеров.
///
/// Живёт отдельно от групп и сервисов: порядок — это про то, как список
/// выглядит, а не про то, что в нём есть. `manual` — тот самый признак «сортировка
/// выключена»: пока он включён, список идёт по `ids`, а не по имени и не по
/// состоянию. Сброс сортировки — это `manual = false` и пустой `ids`; так
/// состояние «свой порядок» видно в файле и его не надо выводить из догадок.
public struct ServiceOrder: Codable, Equatable, Sendable {
    /// Идентификаторы карточек в пользовательском порядке.
    public var ids: [String]
    /// Сортировка отключена: список живёт в пользовательском порядке.
    public var manual: Bool

    public init(ids: [String] = [], manual: Bool = false) {
        self.ids = ids
        self.manual = manual
    }

    /// Заводское состояние: сортировка включена, ручного порядка нет.
    public static let automatic = ServiceOrder()
}

/// Правила порядка: чистые функции над массивами идентификаторов.
///
/// Держим их в ядре, а не во вьюхах: `List.onMove` отдаёт `IndexSet`, и правило
/// «что стало после перетаскивания» должно быть проверено тестом на Linux, а не
/// глазами на телефоне. `Array.move(fromOffsets:toOffset:)` живёт в SwiftUI,
/// поэтому семантика повторена здесь — та же, что у штатного перетаскивания:
/// `destination` считается по исходному массиву.
public enum ServiceOrderRules {
    /// Расставляет `ids` по сохранённому порядку: известные идут как записано,
    /// новые — в конец и в том порядке, в каком пришли.
    ///
    /// Новый контейнер поэтому встаёт в конец и не ломает ручной порядок, а
    /// удалённый из `ids` просто не находится и ничего не сдвигает.
    public static func arranging(_ ids: [String], by saved: [String]) -> [String] {
        guard !saved.isEmpty else { return ids }
        var position: [String: Int] = [:]
        for (offset, id) in saved.enumerated() where position[id] == nil {
            position[id] = offset
        }
        var known: [(rank: Int, index: Int, id: String)] = []
        var fresh: [String] = []
        for (index, id) in ids.enumerated() {
            if let rank = position[id] {
                known.append((rank, index, id))
            } else {
                fresh.append(id)
            }
        }
        let sorted = known.sorted { lhs, rhs in
            lhs.rank == rhs.rank ? lhs.index < rhs.index : lhs.rank < rhs.rank
        }
        return sorted.map(\.id) + fresh
    }

    /// Результат перетаскивания в `List`: та же семантика, что у
    /// `Array.move(fromOffsets:toOffset:)`, но без SwiftUI.
    ///
    /// `destination` приходит в координатах исходного массива, поэтому после
    /// удаления переносимых элементов его надо уменьшить на число удалённых
    /// выше него. Без этой поправки перетаскивание вниз съезжало на позицию.
    public static func moved(_ ids: [String], fromOffsets source: IndexSet, toOffset destination: Int) -> [String] {
        guard !ids.isEmpty, !source.isEmpty else { return ids }
        let valid = source.filter { $0 >= 0 && $0 < ids.count }
        guard !valid.isEmpty else { return ids }
        let moving = valid.map { ids[$0] }
        var result = ids
        for index in valid.sorted(by: >) {
            result.remove(at: index)
        }
        let removedBefore = valid.filter { $0 < destination }.count
        let insertAt = max(0, min(result.count, destination - removedBefore))
        result.insert(contentsOf: moving, at: insertAt)
        return result
    }

    /// Сдвиг одной карточки на `steps` позиций: пункты «Переместить вверх/вниз»
    /// в меню карточки. За край список не уходит — на границе это не ошибка,
    /// а просто «уже выше некуда».
    public static func moved(_ ids: [String], id: String, by steps: Int) -> [String] {
        guard steps != 0, let index = ids.firstIndex(of: id) else { return ids }
        let target = max(0, min(ids.count - 1, index + steps))
        guard target != index else { return ids }
        var result = ids
        let moving = result.remove(at: index)
        result.insert(moving, at: target)
        return result
    }

    /// Позиция карточки в порядке. `nil` — карточки в порядке нет (новая).
    public static func index(of id: String, in ids: [String]) -> Int? {
        ids.firstIndex(of: id)
    }
}
