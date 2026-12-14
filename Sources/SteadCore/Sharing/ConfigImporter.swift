// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что делать, если сервис с таким именем уже есть на этом устройстве.
///
/// Решает человек, а не код: «заменить» пересоздаёт контейнер и теряет данные
/// тома, поэтому это не выбор по умолчанию.
public enum ImportConflict: String, Sendable, CaseIterable {
    /// Сохранить оба: новый получает имя с номером.
    case rename
    /// Заменить существующий сервис (контейнер пересоздастся при запуске).
    case replace
    /// Пропустить файл: ничего не меняется.
    case skip
}

/// Результат импорта: что создано, что пропущено и что этой версией не понято.
///
/// Отчёт — часть продукта, а не отладка: человек видит по нему, какие переменные
/// надо заполнить, и что файл из будущей версии он прочитал не целиком.
public struct ImportReport: Equatable, Sendable {
    /// Созданный (или переименованный) сервис. `nil` — не импортирован.
    public var service: CatalogService?
    /// Импорт остановлен по решению человека (`skip`).
    public var skipped: Bool = false
    /// Переменные без значений: их надо заполнить, иначе сервис не заработает.
    public var missingEnvironment: [String] = []
    /// Поля файла, которых эта версия не знает: прочитаны как есть, но не применены.
    public var unknownFields: [String] = []
    /// Пометки: «значения переменных не пришли», «версия образа не закреплена».
    public var notes: [LocalizedMessage] = []
    /// Отказы: файл не наш, из будущего, битый.
    public var rejected: [LocalizedMessage] = []

    public init(
        service: CatalogService? = nil,
        skipped: Bool = false,
        missingEnvironment: [String] = [],
        unknownFields: [String] = [],
        notes: [LocalizedMessage] = [],
        rejected: [LocalizedMessage] = []
    ) {
        self.service = service
        self.skipped = skipped
        self.missingEnvironment = missingEnvironment
        self.unknownFields = unknownFields
        self.notes = notes
        self.rejected = rejected
    }

    /// Импорт удался: сервис есть.
    public var imported: Bool { service != nil && !skipped }

    /// Неудача до создания сервиса — показываем причину, состояние не тронуто.
    public var failed: Bool { service == nil && !skipped && !rejected.isEmpty }
}

/// Разбор файла настроек и превращение его в сервис.
///
/// Проверка идёт **до** создания: битый, чужой или «слишком новый» файл не
/// меняет состояние приложения и даёт причину словами. Создание сервиса идёт
/// существующим путём формы (`ServiceDraft.makeService`) — второй путь в модель
/// не заводится.
public enum ConfigImporter {
    /// Разбор файла: сначала `kind` и `schemaVersion`, потом остальное.
    ///
    /// Возвращает файл и список полей, которых эта версия не знает — их
    /// показывает отчёт, чтобы «прочиталось не всё» не было догадкой.
    public static func parse(_ data: Data) -> Result<Parsed, ServiceConfigError> {
        let root: [String: Any]
        do {
            let object = try JSONSerialization.jsonObject(with: data)
            guard let dictionary = object as? [String: Any] else {
                return .failure(.malformedJSON("корень не объект"))
            }
            root = dictionary
        } catch {
            return .failure(.malformedJSON("\(error)"))
        }

        // Чужой файл отличается от битого: у него нет нашей метки.
        let kind = root["kind"] as? String
        guard kind == ServiceConfigFile.kind else {
            return .failure(.notSteadFile(kind))
        }

        guard let version = root["schemaVersion"] as? Int else {
            return .failure(.missingField("schemaVersion"))
        }
        // Версия из будущего: файл не битый, он новее. Читать его вслепую —
        // потерять поля, о которых эта сборка не знает.
        guard version <= ServiceConfigFile.currentSchemaVersion else {
            return .failure(.futureSchema(version, ServiceConfigFile.currentSchemaVersion))
        }

        // Обязательные поля проверяются до декодирования: у «нет образа» и
        // «нет service» разные причины, и обе понятны человеку.
        guard let serviceJSON = root["service"] as? [String: Any] else {
            return .failure(.missingField("service"))
        }
        guard let image = (serviceJSON["image"] as? String)?.trimmingCharacters(in: .whitespaces),
              !image.isEmpty else {
            return .failure(.missingField("service.image"))
        }

        let file: ServiceConfigFile
        do {
            file = try JSONDecoder().decode(ServiceConfigFile.self, from: data)
        } catch {
            return .failure(.malformedJSON("\(error)"))
        }

        let unknown = (Set(root.keys).subtracting(ServiceConfigFile.knownKeys).sorted()
            + Set(serviceJSON.keys).subtracting(ServiceConfigFile.knownServiceKeys)
            .sorted().map { "service.\($0)" })
        return .success(Parsed(file: file, unknownFields: unknown))
    }

    /// Разобранный файл и то, что в нём не понято.
    public struct Parsed: Equatable, Sendable {
        public let file: ServiceConfigFile
        public let unknownFields: [String]
    }

    /// Сервис из файла: тот же путь, что у формы «свой сервис».
    ///
    /// `id` и `dockerName` выдаёт вызывающий: идентификаторы этого устройства, а
    /// не из файла. `taken` — docker-имена, которые уже заняты.
    public static func service(
        from file: ServiceConfigFile,
        id: String,
        taken: Set<String> = [],
        dockerName: String? = nil
    ) -> Result<CatalogService, ServiceConfigError> {
        let recipe = file.service
        let draft = ServiceDraft(
            image: recipe.image,
            title: recipe.displayName,
            registry: recipe.registry ?? "",
            ports: recipe.ports,
            volumes: recipe.volumes,
            environment: recipe.environment.map { "\($0.key)=\($0.value)" },
            memoryMB: recipe.memoryMB,
            displayName: recipe.displayName,
            interactive: recipe.interactive,
            hardStop: recipe.hardStop,
            shell: recipe.shell ?? "",
            options: recipe.options
        )
        do {
            return .success(try draft.makeService(id: id, dockerName: dockerName, taken: taken))
        } catch let error as any LocalizedMessageError {
            // Ошибка формы уже говорит словами, что не так с полем.
            return .failure(.invalid(error.message))
        } catch {
            return .failure(.malformedJSON("\(error)"))
        }
    }

    /// Отчёт по готовому сервису: что заполнить и о чём предупредить.
    public static func report(
        for file: ServiceConfigFile,
        service: CatalogService,
        unknownFields: [String],
        skipped: Bool = false
    ) -> ImportReport {
        var report = ImportReport(service: skipped ? nil : service, skipped: skipped)
        report.unknownFields = unknownFields
        // Значения не пришли — сервис создан, но переменные называются поимённо:
        // иначе «работает, но не так» выглядит поломкой.
        if file.secrets == .omit {
            report.missingEnvironment = file.service.environment
                .filter { $0.value.isEmpty }
                .keys
                .sorted()
            if !report.missingEnvironment.isEmpty {
                report.notes.append(.text("config.note.secrets.omitted"))
            }
        }
        if file.service.imageDigest == nil {
            report.notes.append(.text("config.note.no.digest"))
        }
        if file.service.group != nil {
            report.notes.append(.text("config.note.no.group"))
        }
        return report
    }
}
