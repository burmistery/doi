// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Куда контейнеру подключаться в сети — и что из этого следует.
///
/// По умолчанию контейнер живёт в обычной сети docker: своего адреса у сервисов
/// нет, а имена между контейнерами не разрешаются (в стандартной bridge-сети DNS
/// отсутствует, IP меняется при пересоздании). Поэтому «увидеть соседа» можно
/// только осознанно: у группы есть переключатель «Разрешить контейнерам группы
/// видеть друг друга», и тогда участники подключаются к сети этой группы
/// (`stead-g1a2b3c4d`) со встроенным DNS по имени.
public struct ContainerNetworkPlan: Equatable, Sendable {
    public enum Mode: String, CaseIterable, Sendable {
        /// Сеть по умолчанию: своя у каждого контейнера, имён между ними нет.
        case standard
        /// Сеть среды: своего адреса нет, порты не публикуются.
        case host
        /// Стандартная bridge-сеть docker явно: то же, что по умолчанию.
        case bridge

        /// Название для формы: человеческими словами, без флагов.
        public var title: String {
            switch self {
            case .standard: return "Обычная сеть docker (по умолчанию)"
            case .host: return "Сеть Docker (host)"
            case .bridge: return "Стандартная сеть docker (bridge)"
            }
        }

        /// Что объясняем рядом с выбором. Для `host` — предупреждение о портах.
        public var help: String {
            switch self {
            case .standard:
                return "Своя сеть у каждого контейнера, как раньше. Чтобы контейнеры видели друг друга по имени, включите общую сеть у группы."
            case .host:
                return "Контейнер использует сеть самого Docker; порты не пробрасываются, доступ только внутри Docker. Опубликовать сервис на телефоне в этом режиме нельзя — порт-маппинг не работает."
            case .bridge:
                return "Сеть docker по умолчанию, заданная явно: между контейнерами только IP, имена не разрешаются. Порты на телефон пробрасываются."
            }
        }

        /// Публикуются ли порты на телефон: `host` этого не умеет.
        public var publishesPorts: Bool { self != .host }
    }

    public var mode: Mode
    /// Сеть, к которой подключаем. `nil` — режим по умолчанию: docker сам
    /// выберет сеть, и общих имён у контейнеров не будет.
    public var name: String?
    /// Имена, по которым контейнер видят участники сети группы.
    public var aliases: [String]

    /// Режим из сохранённого значения плюс сеть группы, если она включена.
    ///
    /// - Parameters:
    ///   - network: значение параметра «Сеть» (`host`, `bridge`, пусто — обычно).
    ///   - groupNetwork: сеть группы, если у группы включена общая сеть и
    ///     контейнер в ней состоит. Иначе `nil`.
    ///   - containerName: имя контейнера — оно же DNS-имя внутри сети.
    public init(network: String? = nil, groupNetwork: String? = nil, containerName: String? = nil) {
        let raw = (network ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Незнакомое значение (старые записи, чужие данные) — обычная сеть:
        // молча ломать запуск нечем, а `--network` с таким именем демон отверг бы.
        let mode = Mode(rawValue: raw) ?? .standard
        self.mode = mode

        switch mode {
        case .host, .bridge:
            // Явный режим главнее группы: сеть группы сюда не подмешиваем.
            self.name = mode.rawValue
            self.aliases = []
        case .standard:
            let group = (groupNetwork ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            self.name = group.isEmpty ? nil : group
            self.aliases = group.isEmpty ? [] : Self.aliases(for: containerName)
        }
    }

    /// Сеть своя у группы — имена между участниками разрешаются.
    public var resolvesNames: Bool {
        mode == .standard && name != nil
    }

    /// Адрес сервиса из другого контейнера: `http://<имя>:<порт>`.
    /// `nil` — в этом режиме такого адреса нет.
    public func address(port: Int) -> String? {
        guard resolvesNames, let alias = aliases.first else { return nil }
        return "http://\(alias):\(port)"
    }

    /// Алиас по имени контейнера: только если оно годится как DNS-имя.
    ///
    /// Имя контейнера в Stead — латиница, цифры и дефис, так что алиас обычно
    /// совпадает с ним. Приведением лечим имена, заведённые вручную: docker не
    /// примет алиас с подчёркиванием или кириллицей и ответил бы отказом на
    /// создание контейнера.
    public static func aliases(for containerName: String?) -> [String] {
        guard let raw = containerName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return []
        }
        let lowered = raw.lowercased()
        if isDNSLabel(lowered) { return [lowered] }

        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        var cleaned = lowered.map { allowed.contains($0) ? $0 : "-" }

        // Дефисы по краям недопустимы: docker считает такое имя невалидным.
        while let first = cleaned.first, first == "-" { cleaned.removeFirst() }
        while let last = cleaned.last, last == "-" { cleaned.removeLast() }
        guard !cleaned.isEmpty else { return [] }
        if cleaned.count > 63 { cleaned = Array(cleaned.prefix(63)) }
        while let last = cleaned.last, last == "-" { cleaned.removeLast() }
        let name = String(cleaned)
        return isDNSLabel(name) ? [name] : []
    }

    /// Годится ли строка как DNS-имя (метка хоста): буквы, цифры, дефис.
    public static func isDNSLabel(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 63 else { return false }
        guard !value.hasPrefix("-"), !value.hasSuffix("-") else { return false }
        return value.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
    }
}

/// Имя сети группы: одна сеть на группу, создаётся идемпотентно.
///
/// Имя собирается из id группы, а не из её названия: название человек меняет, а
/// сеть должна остаться той же — иначе после переименования участники
/// оказывались бы в разных сетях, а прежняя осталась бы сиротой.
public enum GroupNetworkName {
    public static let prefix = "stead-g"

    /// `group-1a2b3c4d` → `stead-g1a2b3c4d`.
    public static func name(groupID: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789")
        let tail = groupID
            .lowercased()
            .replacingOccurrences(of: "group-", with: "")
            .filter { allowed.contains($0) }
        let suffix = tail.isEmpty ? "group" : String(tail)
        return prefix + suffix
    }

    /// Сеть по имени группы, если у группы включена общая сеть.
    public static func name(for group: ServiceGroup) -> String? {
        guard group.sharesNetwork else { return nil }
        return name(groupID: group.id)
    }
}
