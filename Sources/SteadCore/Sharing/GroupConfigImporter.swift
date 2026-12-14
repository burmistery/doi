// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Итог импорта группы: что создано, что переименовано и чего не хватает.
///
/// Отчёт — часть продукта: человек видит, какие группы появились, какие имена
/// пришлось поменять и какие переменные остались без значений. Молчаливое
/// «импортировано» заставляло бы искать разницу глазами.
public struct GroupImportReport: Equatable, Sendable {
    /// Созданная группа (`nil` — не создавали).
    public var group: ServiceGroup?
    /// Сервисы-участники, которые были созданы.
    public var services: [CatalogService] = []
    /// Исходное имя группы, если её пришлось переименовать (конфликт имён).
    public var renamedFrom: String?
    /// Участники, которых не удалось создать: имя из файла.
    public var skippedMembers: [String] = []
    /// Переменные без значений: их надо заполнить, иначе участник не заработает.
    public var missingEnvironment: [String] = []
    /// Поля файла, которых эта версия не знает.
    public var unknownFields: [String] = []
    /// Пометки: «значения переменных не пришли», «тома общие — заведите один раз».
    public var notes: [LocalizedMessage] = []
    /// Отказы: файл не наш, из будущего, битый.
    public var rejected: [LocalizedMessage] = []

    public init(
        group: ServiceGroup? = nil,
        services: [CatalogService] = [],
        renamedFrom: String? = nil,
        skippedMembers: [String] = [],
        missingEnvironment: [String] = [],
        unknownFields: [String] = [],
        notes: [LocalizedMessage] = [],
        rejected: [LocalizedMessage] = []
    ) {
        self.group = group
        self.services = services
        self.renamedFrom = renamedFrom
        self.skippedMembers = skippedMembers
        self.missingEnvironment = missingEnvironment
        self.unknownFields = unknownFields
        self.notes = notes
        self.rejected = rejected
    }

    /// Импорт удался: группа есть.
    public var imported: Bool { group != nil }

    /// Неудача до создания — показываем причину, состояние не тронуто.
    public var failed: Bool { group == nil && !rejected.isEmpty }
}

/// Разбор файла группы и правила имён при импорте.
///
/// Проверка идёт **до** создания: чужой или «слишком новый» файл не меняет
/// состояние. Создание сервисов — существующим путём (`ConfigImporter.service`
/// → `ServiceDraft.makeService`): второго способа попасть в модель нет.
public enum GroupConfigImporter {
    /// Разобранный файл и то, что в нём не понято.
    public struct Parsed: Equatable, Sendable {
        public let file: GroupConfigFile
        public let unknownFields: [String]

        public init(file: GroupConfigFile, unknownFields: [String]) {
            self.file = file
            self.unknownFields = unknownFields
        }
    }

    /// Разбор файла: сначала `kind` и `schemaVersion`, потом остальное.
    public static func parse(_ data: Data) -> Result<Parsed, ServiceConfigError> {
        let root: [String: Any]
        do {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .failure(.malformedJSON("корень не объект"))
            }
            root = object
        } catch {
            return .failure(.malformedJSON("\(error)"))
        }

        // Чужой файл: нет нашей метки. Файл сервиса сюда тоже попадает — он не
        // группа, и сказать об этом надо отдельно от «битый JSON».
        let kind = root["kind"] as? String
        guard kind == GroupConfigFile.kind else {
            return .failure(.notSteadFile(kind))
        }
        guard let version = root["schemaVersion"] as? Int else {
            return .failure(.missingField("schemaVersion"))
        }
        guard version <= GroupConfigFile.currentSchemaVersion else {
            return .failure(.futureSchema(version, GroupConfigFile.currentSchemaVersion))
        }
        guard let groupJSON = root["group"] as? [String: Any] else {
            return .failure(.missingField("group"))
        }
        let name = (groupJSON["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else {
            return .failure(.missingField("group.name"))
        }
        guard let members = groupJSON["members"] as? [Any], !members.isEmpty else {
            return .failure(.missingField("group.members"))
        }
        // Участник без образа — это не группа, которую можно запустить.
        for (index, member) in members.enumerated() {
            let dictionary = member as? [String: Any]
            let image = (dictionary?["image"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !image.isEmpty else {
                return .failure(.missingField("group.members[\(index)].image"))
            }
        }

        let file: GroupConfigFile
        do {
            file = try JSONDecoder().decode(GroupConfigFile.self, from: data)
        } catch {
            return .failure(.malformedJSON("\(error)"))
        }

        let unknown = (Set(root.keys).subtracting(GroupConfigFile.knownKeys).sorted()
            + Set(groupJSON.keys).subtracting(GroupConfigFile.knownGroupKeys)
            .sorted().map { "group.\($0)" })
        return .success(Parsed(file: file, unknownFields: unknown))
    }

    /// Свободное имя группы: `<имя>`, `<имя> 2`, `<имя> 3` — занятые пропускаются.
    ///
    /// Переименовывать, а не заменять: замена стёрла бы группу этого устройства,
    /// а «импорт чужого файла» не повод терять своё. Замену человек выбирает явно.
    public static func freeName(for raw: String, existing: [ServiceGroup]) -> String {
        let stem = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = stem.isEmpty ? "Группа" : stem
        let taken = Set(existing.map { $0.name.lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var number = 2
        while true {
            let candidate = "\(base) \(number)"
            if !taken.contains(candidate.lowercased()) { return candidate }
            number += 1
        }
    }

    /// Имя группы по решению о конфликте.
    ///
    /// `rename` — новое имя, `replace` — старое (существующая группа уйдёт),
    /// `skip` — `nil`: импорт не начинается.
    public static func groupName(
        for raw: String,
        existing: [ServiceGroup],
        conflict: ImportConflict
    ) -> String? {
        let desired = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let taken = existing.contains { $0.name.compare(desired, options: .caseInsensitive) == .orderedSame }
        guard taken else { return desired }
        switch conflict {
        case .rename: return freeName(for: desired, existing: existing)
        case .replace: return desired
        case .skip: return nil
        }
    }

    /// Свободные имена участников: конфликты внутри файла и с уже существующими
    /// сервисами лечатся номером, чтобы импорт не падал на второй попытке.
    public static func memberNames(
        for file: GroupConfigFile,
        taken: Set<String>
    ) -> [String] {
        var used = Set(taken.map { $0.lowercased() })
        return file.group.members.map { member in
            let stem = member.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = stem.isEmpty ? member.image : stem
            var candidate = base
            var number = 2
            while used.contains(candidate.lowercased()) {
                candidate = "\(base) \(number)"
                number += 1
            }
            used.insert(candidate.lowercased())
            return candidate
        }
    }

    /// Отчёт по созданной группе: что заполнить и о чём предупредить.
    public static func report(
        for parsed: Parsed,
        group: ServiceGroup,
        services: [CatalogService],
        skippedMembers: [String] = [],
        renamedFrom: String? = nil
    ) -> GroupImportReport {
        var report = GroupImportReport(group: group)
        report.services = services
        report.skippedMembers = skippedMembers
        report.renamedFrom = renamedFrom
        report.unknownFields = parsed.unknownFields

        let file = parsed.file
        if file.secrets == .omit {
            // Значения не пришли: имена переменных по участникам, иначе
            // «работает, но не так» выглядит поломкой.
            var missing: [String] = []
            for member in file.group.members {
                missing.append(contentsOf: member.environment.filter { $0.value.isEmpty }.keys)
            }
            report.missingEnvironment = Array(Set(missing)).sorted()
            if !report.missingEnvironment.isEmpty {
                report.notes.append(.text("config.note.secrets.omitted"))
            }
        }
        if !file.group.sharedVolumes.isEmpty {
            report.notes.append(
                LocalizedMessage(
                    "group.import.note.shared.volumes",
                    .text(file.group.sharedVolumes.joined(separator: ", "))
                )
            )
        }
        if !file.group.sharesNetwork {
            report.notes.append(.text("group.import.note.no.network"))
        }
        if !skippedMembers.isEmpty {
            report.notes.append(
                LocalizedMessage(
                    "group.import.note.skipped",
                    .text(skippedMembers.joined(separator: ", "))
                )
            )
        }
        return report
    }
}
