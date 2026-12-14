// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Файл группы: имя, порядок участников и рецепты контейнеров.
///
/// Схема — та же, что у файла сервиса (`kind` + `schemaVersion`, участники в виде
/// `ServiceConfigFile.Service`), а не отдельный формат: иначе у переноса было бы
/// два набора правил, и они разошлись бы на первой же правке. Отличается только
/// метка `kind`: по ней импорт понимает, что приехала группа, а не один сервис.
///
/// Что в файл не попадает: идентификаторы (`id`, docker-имена) — их выдаёт
/// принимающая сторона; образы и содержимое томов — это не настройки (ADR
/// 0009/0010). Значения переменных окружения по умолчанию не выгружаются.
public struct GroupConfigFile: Codable, Equatable, Sendable {
    /// Метка файла группы.
    public static let kind = "stead.group"
    /// Версия схемы, которую понимает эта сборка.
    public static let currentSchemaVersion = 1

    /// Сама группа: имя, цвет, общая сеть, участники и общие тома.
    public struct Group: Codable, Equatable, Sendable {
        public var name: String
        public var color: GroupColor
        /// Общая сеть группы: участники видят друг друга по имени.
        public var sharesNetwork: Bool
        /// Участники **в порядке группы**: порядок запуска и порядок карточек на
        /// другом устройстве должны совпасть, иначе «запустилось первое» значит
        /// разное на двух телефонах.
        public var members: [ServiceConfigFile.Service]
        /// Тома, которые используют двое и больше участников: на новом месте их
        /// надо завести один раз, а не по копии на участника.
        public var sharedVolumes: [String]

        public init(
            name: String,
            color: GroupColor,
            sharesNetwork: Bool = false,
            members: [ServiceConfigFile.Service],
            sharedVolumes: [String] = []
        ) {
            self.name = name
            self.color = color
            self.sharesNetwork = sharesNetwork
            self.members = members
            self.sharedVolumes = sharedVolumes
        }
    }

    public var kind: String
    public var schemaVersion: Int
    public var exportedAt: String?
    public var appVersion: String?
    public var secrets: ServiceConfigFile.Secrets
    public var group: Group

    public init(
        kind: String = GroupConfigFile.kind,
        schemaVersion: Int = GroupConfigFile.currentSchemaVersion,
        exportedAt: String? = nil,
        appVersion: String? = nil,
        secrets: ServiceConfigFile.Secrets = .omit,
        group: Group
    ) {
        self.kind = kind
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.appVersion = appVersion
        self.secrets = secrets
        self.group = group
    }

    /// Поля верхнего уровня, которые понимает эта версия.
    public static let knownKeys: Set<String> = [
        "kind", "schemaVersion", "exportedAt", "appVersion", "secrets", "group",
    ]

    /// Поля группы, которые понимает эта версия.
    public static let knownGroupKeys: Set<String> = [
        "name", "color", "sharesNetwork", "members", "sharedVolumes",
    ]

    /// Человекочитаемый JSON: отступы, ключи по алфавиту — файл читают глазами.
    public func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Имя файла: `stead-group-<имя>.json`.
    public var suggestedFileName: String {
        let base = group.name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "-")
            .lowercased()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_.")
        let safe = String(base.unicodeScalars.filter { allowed.contains($0) })
        return "stead-group-\(safe.isEmpty ? "group" : safe).json"
    }
}

/// Сборка файла группы из живой группы и её сервисов.
public enum GroupConfigExporter {
    /// - Parameters:
    ///   - group: группа как она есть на этом устройстве.
    ///   - services: все сервисы: участники берутся из них по `memberIDs`.
    ///   - includeSecrets: выгружать ли значения переменных окружения.
    public static func file(
        for group: ServiceGroup,
        services: [CatalogService],
        includeSecrets: Bool = false,
        appVersion: String? = nil,
        now: Date = Date()
    ) -> GroupConfigFile {
        let byID = Dictionary(uniqueKeysWithValues: services.map { ($0.id, $0) })
        // Порядок — из группы: `memberIDs` и есть порядок, в котором человек
        // собирал стек.
        let members = group.memberIDs.compactMap { byID[$0] }
        let recipes = members.map {
            ConfigExporter.recipe(for: $0, includeSecrets: includeSecrets)
        }
        return GroupConfigFile(
            exportedAt: timestamp(now),
            appVersion: appVersion,
            secrets: includeSecrets ? .include : .omit,
            group: .init(
                name: group.name,
                color: group.color,
                sharesNetwork: group.sharesNetwork,
                members: recipes,
                sharedVolumes: sharedVolumes(of: recipes)
            )
        )
    }

    /// Тома, которые делят хотя бы двое участников.
    ///
    /// Считаем по имени тома (`имя:куда` → `имя`), а не по пути на телефоне:
    /// пути на другом устройстве другие, а имя — то, что человек узнаёт.
    static func sharedVolumes(of members: [ServiceConfigFile.Service]) -> [String] {
        var count: [String: Int] = [:]
        for member in members {
            for volume in Set(member.volumes.map { $0.split(separator: ":").first.map(String.init) ?? $0 }) {
                guard !volume.isEmpty else { continue }
                count[volume, default: 0] += 1
            }
        }
        return count.filter { $0.value > 1 }.keys.sorted()
    }

    /// Форматтер на каждый вызов: статический `ISO8601DateFormatter` не `Sendable`.
    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
