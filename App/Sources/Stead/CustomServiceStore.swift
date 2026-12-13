// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import os
import SteadCore

/// Пользовательские сервисы на диске: `custom-services.json` рядом с гостевыми
/// образами.
///
/// Файл отдельный от каталога: каталог — поставляемые проверенные рецепты,
/// здесь — то, что человек добавил сам. Битый файл не должен ломать запуск
/// приложения, поэтому ошибка разбора даёт пустой список и запись в журнал.
enum CustomServiceStore {
    private static let log = Logger(subsystem: "dev.stead.app", category: "services")
    private static let fileName = "custom-services.json"

    static func fileURL() -> URL? {
        GuestImage.guestDirectory()?.appendingPathComponent(fileName)
    }

    static func load() -> [CatalogService] {
        guard let url = fileURL() else { return [] }
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            let data = try Data(contentsOf: url)
            let services = try JSONDecoder().decode([CatalogService].self, from: data)
            // Записи старого образца несут одно имя на всё: здесь оно
            // разделяется на пользовательское и docker-имя — иначе правка
            // первого ломала бы привязку контейнера.
            return services.filter { $0.origin == .custom }.map { $0.migrated() }
        } catch {
            log.error("не удалось прочитать \(fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    @discardableResult
    static func save(_ services: [CatalogService]) -> Bool {
        guard let url = fileURL() else { return false }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(services)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            log.error("не удалось записать \(fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
