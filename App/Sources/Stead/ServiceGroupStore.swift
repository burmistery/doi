// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import os
import SteadCore

/// Группы контейнеров на диске: `service-groups.json` рядом с пользовательскими
/// сервисами.
///
/// Файл отдельный от `custom-services.json`: у сервиса и группы разные
/// жизненные циклы (удаление сервиса не удаляет группу). Битый файл не должен
/// мешать запуску приложения, поэтому ошибка разбора даёт пустой список и запись
/// в журнал — как у `CustomServiceStore`.
enum ServiceGroupStore {
    private static let log = Logger(subsystem: "dev.stead.app", category: "groups")
    private static let fileName = "service-groups.json"

    static func fileURL() -> URL? {
        GuestImage.guestDirectory()?.appendingPathComponent(fileName)
    }

    static func load() -> [ServiceGroup] {
        guard let url = fileURL() else { return [] }
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode([ServiceGroup].self, from: data)
        } catch {
            log.error("не удалось прочитать \(fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    @discardableResult
    static func save(_ groups: [ServiceGroup]) -> Bool {
        guard let url = fileURL() else { return false }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(groups)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            log.error("не удалось записать \(fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
