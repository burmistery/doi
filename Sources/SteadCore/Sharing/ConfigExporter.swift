// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Сборка файла настроек из сервиса.
///
/// Политика секретов живёт здесь, а не в экране: по умолчанию значения
/// переменных не выгружаются — в файле остаются ключи с пустыми значениями и
/// флаг `"secrets": "omit"`. Включить значения можно только явным аргументом,
/// и тогда файл помечается `"secrets": "include"`.
public enum ConfigExporter {
    /// Файл настроек сервиса.
    ///
    /// - Parameters:
    ///   - includeSecrets: выгружать ли значения переменных окружения.
    ///     `false` (по умолчанию) — только ключи с пустыми значениями.
    ///   - imageDigest: дайджест образа, если известен; закрепляет версию.
    ///   - appVersion: версия приложения — попадает в файл для отчёта.
    ///   - now: момент выгрузки (в тестах — фиксированный).
    public static func file(
        for service: CatalogService,
        imageDigest: String? = nil,
        includeSecrets: Bool = false,
        appVersion: String? = nil,
        now: Date = Date()
    ) -> ServiceConfigFile {
        return ServiceConfigFile(
            exportedAt: Self.timestamp(now),
            appVersion: appVersion,
            secrets: includeSecrets ? .include : .omit,
            service: recipe(for: service, includeSecrets: includeSecrets)
        )
    }

    /// Рецепт сервиса — та часть файла, которая одинакова у одиночного файла и у
    /// группы: участник группы уезжает ровно в том же виде.
    ///
    /// Группа не переносится: она живёт отдельным файлом и ссылается на
    /// идентификаторы сервисов этого устройства.
    public static func recipe(
        for service: CatalogService,
        imageDigest: String? = nil,
        includeSecrets: Bool = false
    ) -> ServiceConfigFile.Service {
        ServiceConfigFile.Service(
            displayName: service.resolvedDisplayName,
            image: service.image,
            imageDigest: imageDigest,
            registry: service.registry,
            ports: service.ports,
            volumes: service.volumes,
            environment: environmentKeys(of: service, includeSecrets: includeSecrets),
            memoryMB: service.memoryLimitMB,
            interactive: service.interactive,
            hardStop: service.hardStop,
            shell: service.shell,
            group: nil,
            options: service.options
        )
    }

    /// Готовый JSON файла: отформатированный, детерминированный по порядку ключей.
    public static func json(
        for service: CatalogService,
        imageDigest: String? = nil,
        includeSecrets: Bool = false,
        appVersion: String? = nil,
        now: Date = Date()
    ) throws -> Data {
        try file(
            for: service,
            imageDigest: imageDigest,
            includeSecrets: includeSecrets,
            appVersion: appVersion,
            now: now
        ).data()
    }

    /// Переменные окружения в том виде, в каком они попадут в файл.
    ///
    /// Ключи остаются всегда: принимающая сторона должна знать, что заполнить.
    /// Значения — только по явному согласию; иначе пустая строка.
    static func environmentKeys(of service: CatalogService, includeSecrets: Bool) -> [String: String] {
        var result: [String: String] = [:]
        for key in service.environment.keys.sorted() {
            result[key] = includeSecrets ? (service.environment[key] ?? "") : ""
        }
        return result
    }

    /// Форматтер создаётся на каждый вызов: статический `ISO8601DateFormatter` не
    /// `Sendable`, а держать его в замке ради одной строки экспорта — лишний код.
    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
