// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Кому принадлежит контейнер в госте.
///
/// Правило одно: контейнер достаётся не больше чем одному сервису. Совпадение
/// образа — самый слабый признак, поэтому оно идёт последним и только для
/// контейнеров прошлых сборок без метки: иначе два сервиса с одним образом
/// получали один контейнер, и карточки показывали одно имя и одно состояние.
public enum ContainerOwnership {
    public struct Resolution: Equatable, Sendable {
        /// containerID → serviceID.
        public var serviceByContainer: [String: String]
        /// serviceID → containerID.
        public var containerByService: [String: String]

        public init(
            serviceByContainer: [String: String] = [:],
            containerByService: [String: String] = [:]
        ) {
            self.serviceByContainer = serviceByContainer
            self.containerByService = containerByService
        }
    }

    /// Разбирает снимок контейнеров гостя и решает, чей каждый контейнер.
    ///
    /// Приоритет признаков: запись о запуске, метка `stead.service`, имя
    /// (`resolvedName` или историческое `stead-<id>`), образ. Признаки
    /// применяются сверху вниз ко всем сервисам: сильный признак одного сервиса
    /// важнее слабого признака другого.
    public static func resolve(
        services: [CatalogService],
        containers: [ContainerSummary],
        bindings: [String: String] = [:]
    ) -> Resolution {
        var serviceByContainer: [String: String] = [:]
        var containerByService: [String: String] = [:]
        let byID = Dictionary(containers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        func claim(_ container: ContainerSummary, _ service: CatalogService) {
            guard serviceByContainer[container.id] == nil,
                  containerByService[service.id] == nil else { return }
            serviceByContainer[container.id] = service.id
            containerByService[service.id] = container.id
        }

        // 1. Запись о запуске: приложение само связало сервис с контейнером.
        for service in services {
            guard let containerID = bindings[service.id], let container = byID[containerID] else { continue }
            claim(container, service)
        }

        // 2. Метка владельца: её ставит приложение при создании контейнера.
        for service in services where containerByService[service.id] == nil {
            if let container = containers.first(where: {
                serviceByContainer[$0.id] == nil && $0.labels["stead.service"] == service.id
            }) {
                claim(container, service)
            }
        }

        // 3. Имя: своё или выведенное из сервиса, плюс историческое `stead-<id>`.
        for service in services where containerByService[service.id] == nil {
            let names = [service.resolvedName, "stead-\(service.id)"]
            if let container = containers.first(where: {
                serviceByContainer[$0.id] == nil && names.contains($0.displayName)
            }) {
                claim(container, service)
            }
        }

        // 4. Образ — только для контейнеров без метки и только один раз:
        //    контейнер прошлых сборок находится, но второму сервису с тем же
        //    образом уже не достаётся. Сравнение по канонической ссылке:
        //    `codercom/code-server` в настройках и `codercom/code-server:latest`
        //    в docker — один образ (`t_322a4e89`).
        for service in services where containerByService[service.id] == nil {
            let images = Set([service.imageReference, service.image].map(ImageName.key))
            if let container = containers.first(where: {
                let label = $0.labels["stead.service"] ?? ""
                return serviceByContainer[$0.id] == nil && label.isEmpty
                    && images.contains(ImageName.key($0.image))
            }) {
                claim(container, service)
            }
        }

        return Resolution(serviceByContainer: serviceByContainer, containerByService: containerByService)
    }
}

/// Имена контейнеров: свободное имя из основы и поиск того, кто имя уже занял.
public enum ContainerName {
    /// Лимит docker на длину имени контейнера.
    public static let maxLength = 63

    /// Свободное имя из основы: `base`, затем `base-2`, `base-3` и так далее.
    ///
    /// Длинная основа обрезается под лимит docker, поэтому результат всегда
    /// проходит проверку имени в `ServiceDraft`.
    public static func unique(_ base: String, taken: Set<String>) -> String {
        let root = sanitized(base)
        if !taken.contains(root) { return root }
        var index = 2
        while true {
            let suffix = "-\(index)"
            let head = String(root.prefix(max(1, maxLength - suffix.count)))
            let candidate = head + suffix
            if !taken.contains(candidate) { return candidate }
            index += 1
        }
    }

    /// Сервис, который уже носит это имя контейнера. `nil` — имя свободно.
    ///
    /// `ignoringID` — сервис, который правится сейчас: своё имя не конфликт.
    public static func conflictingService(
        for name: String,
        among services: [CatalogService],
        ignoringID: String? = nil
    ) -> CatalogService? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return services.first { $0.id != ignoringID && $0.resolvedName == trimmed }
    }

    /// Основа docker-имени: пользовательское имя, если из него выходит хоть
    /// что-то читаемое, иначе название сервиса.
    ///
    /// Нужно из-за свободных имён: «Заметки» не даёт ни одного допустимого
    /// символа, и `container-3f1a` в `docker ps` ничего не говорил бы.
    public static func baseName(preferred: String, fallback: String) -> String {
        let fromPreferred = sanitized(preferred)
        if fromPreferred != "container" { return fromPreferred }
        return sanitized(fallback)
    }

    /// Внутреннее имя контейнера в docker: `<основа>-<4 знака id>`, выдаётся
    /// один раз.
    ///
    /// Четыре знака — правило проекта (`ShortID`); при совпадении токен
    /// расширяется до пяти, шести и так далее, а не начинается с шести и не
    /// превращается в `-2` на первом же споре. Числовой резерв остаётся только
    /// для случая «занят весь токен».
    ///
    /// Имя неизменяемо: пользователь правит только `displayName`, поэтому
    /// контейнер, тома и ссылки в docker остаются на месте.
    public static func dockerName(base: String, id: String, taken: Set<String>) -> String {
        let root = sanitized(base)
        let tail = ShortID.tail(of: id)
        for length in ShortID.lengths(for: id) {
            let candidate = fitted(root: root, tail: "-" + String(tail.prefix(length)))
            if !taken.contains(candidate) { return candidate }
        }
        // Занят весь токен: нумеруем после него, как и у клонов.
        let full = String(tail.prefix(min(ShortID.maxLength, tail.count)))
        var index = 2
        while true {
            let candidate = fitted(root: root, tail: "-\(full)-\(index)")
            if !taken.contains(candidate) { return candidate }
            index += 1
        }
    }

    /// Предупреждение о совпадении пользовательского имени.
    ///
    /// Не ошибка: два контейнера могут называться одинаково — docker-имена у них
    /// разные, и запуск одного больше не сносит другой. Но человеку об этом
    /// говорят, иначе список выглядит поломанным.
    public static func duplicateWarning(
        for name: String,
        among services: [CatalogService],
        ignoringID: String? = nil
    ) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let owner = services.first(where: {
            $0.id != ignoringID
                && $0.resolvedDisplayName.caseInsensitiveCompare(trimmed) == .orderedSame
        }) else { return nil }
        return "такое имя уже есть у «\(owner.resolvedDisplayName)» — это не ошибка: docker-имена разные"
    }

    /// Имя под лимит docker: основа режется, хвост с токеном неприкосновенен.
    private static func fitted(root: String, tail: String) -> String {
        let budget = maxLength - tail.count
        guard budget >= 1 else { return "c" + tail }
        if root.count <= budget { return root + tail }
        var head = String(root.prefix(budget))
        while head.hasSuffix("-") || head.hasSuffix("_") || head.hasSuffix(".") {
            head.removeLast()
        }
        return (head.isEmpty ? "c" : head) + tail
    }

    /// Основа имени по правилам docker: строчные латинские буквы, цифры, `-`,
    /// `_`, `.`; пустая основа превращается в `container`.
    ///
    /// Начинаться имя контейнера обязано с буквы или цифры, поэтому ведущие
    /// `-`, `_`, `.` отбрасываются: свободное имя вида `.скрытая` или
    /// `-копия` иначе дало бы недопустимое docker-имя (`._1-a3f1`).
    ///
    /// Общая с генератором имён клонов (`CloneName`): допустимые символы
    /// обязаны совпадать в обоих местах.
    static func sanitized(_ base: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789_.-")
        let leading = Set("abcdefghijklmnopqrstuvwxyz0123456789")
        let filtered = base
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .filter { allowed.contains($0) }
            .drop(while: { !leading.contains($0) })
        guard !filtered.isEmpty else { return "container" }
        return String(filtered.prefix(maxLength))
    }
}
