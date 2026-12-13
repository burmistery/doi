// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Отметки «этот контейнер удалил пользователь».
///
/// Удаление и опрос гостя идут параллельно: `docker ps`, отправленный до
/// удаления, приходит после него и возвращает карточку — вместе с её портом.
/// Человек видит «порт занят» у контейнера, которого уже нет (`t_b2002cb4`).
///
/// Отметка живёт, пока демон не подтвердит отсутствие: снимок без этого id —
/// и есть подтверждение, тогда отметка снимается сама. Кэш списка применяется
/// через то же правило, поэтому удалённый контейнер не возвращается и после
/// перезапуска приложения.
public struct ContainerRemovals: Equatable, Sendable {
    public private(set) var ids: Set<String>

    public init(ids: Set<String> = []) {
        self.ids = ids
    }

    public init(_ ids: [String]) {
        self.ids = Set(ids)
    }

    public mutating func mark(_ id: String) {
        guard !id.isEmpty else { return }
        ids.insert(id)
    }

    /// Удаление не удалось — контейнер жив: отметку снимаем, карточка вернётся.
    public mutating func unmark(_ id: String) {
        ids.remove(id)
    }

    public func contains(_ id: String) -> Bool { ids.contains(id) }

    /// Снимок гостя без удалённых контейнеров.
    ///
    /// Снимает отметку, когда снимок её больше не содержит: демон подтвердил,
    /// что контейнера нет, и держать отметку незачем.
    public mutating func filter(_ fetched: [ContainerSummary]) -> [ContainerSummary] {
        guard !ids.isEmpty else { return fetched }
        let visible = fetched.filter { !ids.contains($0.id) }
        // Отметку снимаем только для тех, кого в снимке уже нет: снимок без id —
        // это и есть подтверждение демона, что контейнера больше нет.
        ids.formIntersection(Set(fetched.map(\.id)))
        return visible
    }

    /// Кэш списка на диске: тот же закон, что и для снимка с демона.
    public func filter(cached: [ContainerSummary]) -> [ContainerSummary] {
        guard !ids.isEmpty else { return cached }
        return cached.filter { !ids.contains($0.id) }
    }
}
