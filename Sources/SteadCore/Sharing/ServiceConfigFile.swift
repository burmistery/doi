// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Файл настроек сервиса: то, что уезжает на другое устройство и приезжает
/// обратно.
///
/// Это **не** экспорт данных: образ, тома и содержимое данных не переносятся —
/// только рецепт запуска (ADR 0009/0010). Поэтому файл читаем глазами и годится
/// для пересылки в мессенджере, если в нём нет значений переменных.
///
/// Формат: плоский JSON с `kind` и `schemaVersion`. `kind` отделяет наш файл от
/// любого другого JSON: чужой файл получает «это не настройки Stead», а не
/// список недостающих полей. `schemaVersion` — чтобы файл из будущей версии
/// отвергался с номером версии, а не падал на незнакомом поле.
public struct ServiceConfigFile: Codable, Equatable, Sendable {
    /// Метка нашего файла: по ней импорт отличает свой JSON от чужого.
    public static let kind = "stead.service"
    /// Версия схемы, которую понимает эта сборка.
    public static let currentSchemaVersion = 1

    /// Что сделано со значениями переменных окружения.
    public enum Secrets: String, Codable, Sendable {
        /// Значения не выгружены: в файле только ключи с пустыми значениями.
        case omit
        /// Значения выгружены — файл нельзя пересылать в мессенджерах.
        case include
    }

    /// Рецепт сервиса без идентификаторов устройства: их выдаёт принимающая
    /// сторона, иначе два устройства получили бы один и тот же `id`.
    public struct Service: Codable, Equatable, Sendable {
        public var displayName: String
        public var image: String
        /// Дайджест образа, если он был известен: закрепляет версию. `nil` —
        /// версия не закреплена, импорт берёт тег.
        public var imageDigest: String?
        public var registry: String?
        public var ports: [String]
        public var volumes: [String]
        /// Ключи переменных всегда; значения — только при `secrets: include`.
        public var environment: [String: String]
        public var memoryMB: Int
        public var interactive: Bool
        public var hardStop: Bool
        public var shell: String?
        public var group: String?
        public var options: ContainerOptions?

        public init(
            displayName: String,
            image: String,
            imageDigest: String? = nil,
            registry: String? = nil,
            ports: [String] = [],
            volumes: [String] = [],
            environment: [String: String] = [:],
            memoryMB: Int = 256,
            interactive: Bool = false,
            hardStop: Bool = false,
            shell: String? = nil,
            group: String? = nil,
            options: ContainerOptions? = nil
        ) {
            self.displayName = displayName
            self.image = image
            self.imageDigest = imageDigest
            self.registry = registry
            self.ports = ports
            self.volumes = volumes
            self.environment = environment
            self.memoryMB = memoryMB
            self.interactive = interactive
            self.hardStop = hardStop
            self.shell = shell
            self.group = group
            self.options = options
        }
    }

    public var kind: String
    public var schemaVersion: Int
    /// Момент выгрузки (ISO 8601). Необязательный: файл без даты импортируется.
    public var exportedAt: String?
    /// Версия приложения, сделавшего файл: в отчёте видно, откуда он.
    public var appVersion: String?
    public var secrets: Secrets
    public var service: Service

    public init(
        kind: String = ServiceConfigFile.kind,
        schemaVersion: Int = ServiceConfigFile.currentSchemaVersion,
        exportedAt: String? = nil,
        appVersion: String? = nil,
        secrets: Secrets = .omit,
        service: Service
    ) {
        self.kind = kind
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.appVersion = appVersion
        self.secrets = secrets
        self.service = service
    }

    /// Поля верхнего уровня, которые понимает эта версия. Всё остальное при
    /// импорте попадает в отчёт как «не понято этой версией», а не теряется
    /// молча.
    public static let knownKeys: Set<String> = [
        "kind", "schemaVersion", "exportedAt", "appVersion", "secrets", "service",
    ]

    /// Поля рецепта, которые понимает эта версия.
    public static let knownServiceKeys: Set<String> = [
        "displayName", "image", "imageDigest", "registry", "ports", "volumes",
        "environment", "memoryMB", "interactive", "hardStop", "shell", "group", "options",
    ]

    // MARK: - Кодирование

    /// Человекочитаемый JSON: отступы, ключи по алфавиту — файл читают глазами и
    /// сравнивают в диффе.
    public func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Имя файла для выгрузки: `stead-<имя>.json`, только безопасные символы.
    public var suggestedFileName: String {
        let base = service.displayName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "-")
            .lowercased()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_.")
        let safe = String(base.unicodeScalars.filter { allowed.contains($0) })
        return "stead-\(safe.isEmpty ? "service" : safe).json"
    }
}

/// Отказ разбора файла настроек: что именно не так.
///
/// Каждая причина — отдельный случай, потому что человеку важно разное: «это не
/// наш файл», «файл из будущего» и «в нём нет образа» лечатся по-разному.
public enum ServiceConfigError: Error, Equatable, CustomStringConvertible, LocalizedMessageError {
    /// Не JSON вовсе.
    case malformedJSON(String)
    /// JSON, но не наш файл: нет или другая метка `kind`.
    case notSteadFile(String?)
    /// Схема новее, чем понимает эта сборка: номер в файле, номер здесь.
    case futureSchema(Int, Int)
    /// Обязательное поле отсутствует или пустое.
    case missingField(String)
    /// Порт не разбирается (значение из файла).
    case badPort(String)
    /// Рецепт не прошёл проверку формы: причина уже словами.
    case invalid(LocalizedMessage)

    public var message: LocalizedMessage {
        switch self {
        case .malformedJSON:
            return .text("config.error.malformed")
        case .notSteadFile:
            return .text("config.error.not.stead")
        case .futureSchema(let file, let supported):
            return LocalizedMessage(
                "config.error.future.schema",
                .number(file),
                .number(supported)
            )
        case .missingField(let field):
            return LocalizedMessage("config.error.missing.field", .text(field))
        case .badPort(let raw):
            return LocalizedMessage("config.error.bad.port", .text(raw))
        case .invalid(let reason):
            return LocalizedMessage("core.text.as.is", .message(reason))
        }
    }

    public var description: String { message.logText }
}
