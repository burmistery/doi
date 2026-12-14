// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что нашлось по ссылке.
///
/// Отказ — такое же состояние, как «нашлось»: ярлык на домашнем экране живёт
/// дольше записи, и «контейнер удалён» должно быть словами, а не тишиной.
public enum ShortcutResolution: Equatable, Sendable {
    /// Сервис найден: его и запускаем.
    case container(CatalogService)
    /// Группа найдена: участники — в порядке группы, без удалённых сервисов.
    case group(ServiceGroup, members: [CatalogService])
    /// Запись с таким `id` не найдена (удалена или ссылка из другой копии).
    case missing(kind: ShortcutTargetKind, id: String)
    /// Группа есть, но запускать нечего: все участники удалены или группа пуста.
    case emptyGroup(ServiceGroup)

    /// Найденный сервис — один.
    public var service: CatalogService? {
        if case .container(let service) = self { return service }
        return nil
    }

    /// Найденная группа.
    public var group: ServiceGroup? {
        switch self {
        case .group(let group, _): return group
        case .emptyGroup(let group): return group
        default: return nil
        }
    }

    /// Что запускать: ноль, один сервис или все участники группы.
    public var services: [CatalogService] {
        switch self {
        case .container(let service): return [service]
        case .group(_, let members): return members
        case .missing, .emptyGroup: return []
        }
    }

    /// Причина, по которой запускать нечего. `nil` — запускать есть что.
    public var failure: LocalizedMessage? {
        switch self {
        case .container, .group: return nil
        case .missing(let kind, let id):
            // Идентификатор остаётся в сообщении: по нему видно, что ярлык
            // указывает на запись из другой копии приложения.
            return LocalizedMessage("shortcut.missing.message", .message(kind.missingTitle), .text(id))
        case .emptyGroup(let group):
            return LocalizedMessage("shortcut.group.empty", .text(group.name))
        }
    }
}

/// Разрешение ссылки: `id` → сервис или группа.
///
/// Отдельно от разбора: разбор не знает про каталог, а здесь решается, что id
/// значит **на этом устройстве**. Поэтому правила живут в ядре и проверяются
/// тестом, а не только глазами на телефоне.
public enum ShortcutResolver {
    /// Ищет цель ссылки в списках. `action` на результат не влияет: и «открыть»,
    /// и «запустить» требуют сначала найти запись.
    ///
    /// Участники группы фильтруются по живому списку сервисов: удалённый сервис
    /// остаётся в `memberIDs` (группу чистят отдельно), но запускать его нельзя —
    /// иначе отчёт «запущено 2 из 3» врал бы про воскрешение.
    public static func resolve(
        _ link: SteadDeepLink,
        services: [CatalogService],
        groups: [ServiceGroup]
    ) -> ShortcutResolution {
        switch link.kind {
        case .container:
            guard let service = services.first(where: { $0.id == link.id }) else {
                return .missing(kind: .container, id: link.id)
            }
            return .container(service)
        case .group:
            guard let group = groups.first(where: { $0.id == link.id }) else {
                return .missing(kind: .group, id: link.id)
            }
            let byID = Dictionary(uniqueKeysWithValues: services.map { ($0.id, $0) })
            let members = group.memberIDs.compactMap { byID[$0] }
            guard !members.isEmpty else { return .emptyGroup(group) }
            return .group(group, members: members)
        }
    }
}
