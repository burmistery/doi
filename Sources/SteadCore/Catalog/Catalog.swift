// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// A service the app ships and vouches for.
///
/// The catalog is not a store: every entry is a checked recipe (image, ports,
/// volumes, memory) that the app can start in one tap. Entries without
/// `linux/arm64` never make it here — the loader rejects them.
public struct CatalogService: Codable, Equatable, Sendable, Identifiable {
    public enum Category: String, Codable, Sendable, CaseIterable {
        case diagnostics
        case files
        case data
        case web
        case app
    }

    /// Откуда сервис: из поставляемого каталога или добавлен пользователем.
    public enum Origin: String, Codable, Sendable {
        case catalog
        case custom
    }

    public var id: String
    public var title: String
    public var summary: String
    public var image: String
    public var category: Category
    public var ports: [String]
    public var volumes: [String]
    public var environment: [String: String]
    public var memoryLimitMB: Int
    public var architectures: [String]
    public var origin: Origin
    /// Реестр-префикс: если задан, образ собирается как `<registry>/<image>`.
    public var registry: String?
    /// Имя, которое видит пользователь: карточка, шторка, журнал.
    ///
    /// Это **единственное** имя, которое правится: переименование не трогает
    /// docker, поэтому применяется мгновенно и работает при выключенном
    /// движке. Пусто — показываем название сервиса.
    public var displayName: String?
    /// Имя контейнера в docker: `<основа>-<4 знака id>`, выдаётся один раз.
    ///
    /// Не меняется никогда: к нему привязаны контейнер, тома и ссылки. Список
    /// на iPhone хранит соответствие «пользовательское имя → docker-имя», и это
    /// единственный источник правды для обоих.
    public var dockerName: String?
    /// Поле старых записей: когда-то имя было одно — и в docker, и на экране.
    ///
    /// Новый код его не пишет и не читает для показа: при загрузке
    /// `custom-services.json` запись переезжает в `displayName` + `dockerName`
    /// (``migrated()``), и поле остаётся пустым. Здесь оно только чтобы старый
    /// файл читался без потерь.
    public var containerName: String?
    /// Контейнер с оболочкой: для него имеет смысл окно терминала.
    public var interactive: Bool
    /// Останавливать сразу SIGKILL: быстрее, но без шанса сохранить состояние.
    public var hardStop: Bool
    /// Оболочка для терминала: в Alpine обычно нет bash, есть busybox sh.
    public var shell: String?
    /// Параметры `docker run` сверх обычной формы: DNS, права, лимиты.
    ///
    /// Опционально и дописано в конец: старые записи `custom-services.json` без
    /// этого ключа читаются как `nil`, и список сервисов не теряется.
    public var options: ContainerOptions?

    /// Оболочка терминала: по умолчанию `/bin/sh`.
    public var resolvedShell: String {
        guard let shell else { return "/bin/sh" }
        let trimmed = shell.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "/bin/sh" : trimmed
    }

    /// Имя на экране: `displayName`, а если он пуст — имя контейнера в docker.
    ///
    /// Пустое имя — не ошибка: подпись тогда совпадает с фактическим именем
    /// контейнера (`memos-e6de`), и человек видит, о каком контейнере речь.
    /// Своё имя человек правит свободно, docker-имя приложение выдаёт само.
    public var resolvedDisplayName: String {
        if let displayName {
            let trimmed = displayName.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        // Пусто (или стёрли введённое) — показываем фактическое имя контейнера.
        return resolvedName
    }

    /// Имя контейнера в docker.
    ///
    /// Выданное один раз (`dockerName`), у старых записей — общее имя, иначе
    /// `<название>-<4 знака id>`: читаемо и не сталкивается с другим сервисом
    /// того же образа. Префикса `stead-` больше нет: искать «свои» контейнеры
    /// помогают метки, а не имя.
    public var resolvedName: String {
        if let dockerName {
            let trimmed = dockerName.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        if let containerName {
            let trimmed = containerName.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        return ContainerName.dockerName(base: title, id: id, taken: [])
    }

    /// Строка для журнала и диагностики: пользовательское имя, а docker-имя —
    /// в скобках, чтобы его можно было сопоставить с `docker ps`.
    public var logLabel: String {
        resolvedDisplayName == resolvedName
            ? resolvedDisplayName
            : "\(resolvedDisplayName) [\(resolvedName)]"
    }

    /// Переводит запись старого образца в два поля: пользовательское имя и
    /// docker-имя.
    ///
    /// Одно поле раньше было обоими сразу, поэтому старое значение становится
    /// docker-именем: контейнер в docker уже носит это имя, и менять его
    /// нельзя — иначе приложение потеряет свой контейнер. `displayName`
    /// остаётся пустым — пустое имя показывает docker-имя, а не дублирует его
    /// в файле.
    public func migrated() -> CatalogService {
        guard displayName == nil || dockerName == nil else { return self }
        var copy = self
        let legacy = containerName?.trimmingCharacters(in: .whitespaces)
        let shared = (legacy?.isEmpty == false) ? legacy : nil
        if copy.dockerName == nil { copy.dockerName = shared ?? resolvedName }
        copy.containerName = nil
        return copy
    }

    /// Новое пользовательское имя. Меняет только `displayName`; docker-имя
    /// остаётся прежним — иначе контейнер, тома и ссылки «потерялись» бы.
    ///
    /// Формат свободный: это подпись на экране, а не имя в docker, поэтому
    /// кириллица, пробелы и эмодзи допустимы. Пустая строка — не ошибка: тогда
    /// на экране показывается имя контейнера в docker. Слишком длинное имя —
    /// отказ, иначе строка не влезет в карточку.
    public func renamed(to name: String) throws -> CatalogService {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { try Self.validateDisplayName(trimmed) }
        var copy = self
        copy.displayName = trimmed.isEmpty ? nil : trimmed
        return copy
    }

    /// Предел имени на экране: подпись карточки, а не имя docker.
    ///
    /// 64 символа — продуктовый предел (счётчик у поля): в карточке и списке
    /// имя всё равно идёт одной строкой. Имя контейнера в docker ограничено
    /// своими правилами (`ContainerName.maxLength`), но его выдаёт приложение.
    public static let maxDisplayNameLength = 64

    /// Пользовательское имя: любое печатное, до `maxDisplayNameLength`.
    ///
    /// Правил docker здесь нет: «только латиница, без пробелов» относится к
    /// `dockerName`, который человек не правит. Кириллица, пробелы, эмодзи,
    /// скобки и точки разрешены — это подпись на экране.
    /// Ограничение на символы осталось одно — невидимые: имя попадает в журнал
    /// и в подписи, и перевод строки там ломал бы строку.
    public static func validateDisplayName(_ raw: String) throws {
        guard raw.count <= maxDisplayNameLength else {
            throw ServiceDraftError.displayNameTooLong(raw.count)
        }
        guard !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ServiceDraftError.displayNameNotPrintable
        }
    }

    /// Итоговая ссылка на образ с учётом реестра.
    public var imageReference: String {
        guard let registry, !registry.trimmingCharacters(in: .whitespaces).isEmpty else {
            return image
        }
        return "\(registry.trimmingCharacters(in: .whitespaces))/\(image)"
    }

    /// Каноническая ссылка на образ (`docker.io/library/nginx:latest`) — ключ
    /// всех сравнений: «скачан ли образ», поиск в хранилище, проверка в docker.
    ///
    /// Хранимое поле (`image` + `registry`) остаётся как ввёл человек, поэтому
    /// экспорт/импорт настроек ничего не теряет и не меняет формата: сравнения
    /// идут через эту ссылку (`t_322a4e89`).
    public var imageCanonical: String { ImageName.key(imageReference) }

    /// Ссылка на образ в одном написании для экрана (`codercom/code-server:latest`).
    public var imageDisplay: String { ImageName.display(of: imageReference) }

    public init(
        id: String,
        title: String,
        summary: String,
        image: String,
        category: Category,
        ports: [String],
        volumes: [String] = [],
        environment: [String: String] = [:],
        memoryLimitMB: Int,
        architectures: [String] = ["linux/arm64"],
        origin: Origin = .catalog,
        registry: String? = nil,
        displayName: String? = nil,
        dockerName: String? = nil,
        containerName: String? = nil,
        interactive: Bool = false,
        hardStop: Bool = false,
        shell: String? = nil,
        options: ContainerOptions? = nil
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.image = image
        self.category = category
        self.ports = ports
        self.volumes = volumes
        self.environment = environment
        self.memoryLimitMB = memoryLimitMB
        self.architectures = architectures
        self.origin = origin
        self.registry = registry
        self.displayName = displayName
        self.dockerName = dockerName
        self.containerName = containerName
        self.interactive = interactive
        self.hardStop = hardStop
        self.shell = shell
        self.options = options
    }
}

public struct Catalog: Equatable, Sendable {
    public var services: [CatalogService]

    public init(services: [CatalogService]) {
        self.services = services
    }

    public static func load(from url: URL) throws -> Catalog {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try load(yaml: text)
    }

    public static func load(yaml: String) throws -> Catalog {
        let root = try MiniYAML.parse(yaml)
        guard case .object(let top) = root, case .array(let rawServices)? = top["services"] else {
            throw CatalogError.malformed
        }

        var services: [CatalogService] = []
        for node in rawServices {
            guard
                case .object(let raw) = node,
                let id = raw["id"]?.stringValue,
                let title = raw["title"]?.stringValue,
                let image = raw["image"]?.stringValue,
                let categoryRaw = raw["category"]?.stringValue,
                let category = CatalogService.Category(rawValue: categoryRaw),
                let memory = raw["memory_limit_mb"]?.intValue
            else { throw CatalogError.missingField }

            services.append(
                CatalogService(
                    id: id,
                    title: title,
                    summary: raw["summary"]?.stringValue ?? "",
                    image: image,
                    category: category,
                    ports: raw["ports"].flatMap(Self.strings) ?? [],
                    volumes: raw["volumes"].flatMap(Self.strings) ?? [],
                    environment: raw["environment"]?.stringDictionary ?? [:],
                    memoryLimitMB: memory,
                    architectures: raw["architectures"].flatMap(Self.strings) ?? ["linux/arm64"]
                )
            )
        }
        let catalog = Catalog(services: services)
        try catalog.validate()
        return catalog
    }

    private static func strings(_ node: YAMLValue) -> [String]? {
        guard case .array(let items) = node else { return nil }
        return items.compactMap(\.stringValue)
    }

    public func validate() throws {
        var seenIDs = Set<String>()
        var seenPorts = Set<Int>()
        for service in services {
            guard seenIDs.insert(service.id).inserted else {
                throw CatalogError.duplicateID(service.id)
            }
            guard service.architectures.contains("linux/arm64") else {
                throw CatalogError.noARM64(service.id)
            }
            guard service.memoryLimitMB > 0 else {
                throw CatalogError.badMemory(service.id)
            }
            for raw in service.ports {
                guard let mapping = try? PortMapping.parse(raw) else {
                    throw CatalogError.badPort(service.id, raw)
                }
                guard seenPorts.insert(mapping.hostPort).inserted else {
                    throw CatalogError.duplicateHostPort(service.id, mapping.hostPort)
                }
            }
        }
    }

    /// Services whose memory limits fit into the guest budget.
    public func fitting(in budget: SectionBudget) -> [CatalogService] {
        var used = 0
        var result: [CatalogService] = []
        for service in services.sorted(by: { $0.memoryLimitMB < $1.memoryLimitMB }) {
            if used + service.memoryLimitMB <= budget.availableForContainersMB {
                used += service.memoryLimitMB
                result.append(service)
            }
        }
        return result
    }
}

public enum CatalogError: Error, Equatable, CustomStringConvertible, LocalizedMessageError {
    case malformed
    case missingField
    case duplicateID(String)
    case noARM64(String)
    case badMemory(String)
    case badPort(String, String)
    case duplicateHostPort(String, Int)

    /// Текст для человека: ключ и аргументы, слова выбирает приложение.
    ///
    /// Сообщения каталога видит тот, кто правит `catalog.yaml`, — поэтому они
    /// называют поле и идентификатор сервиса, а не «ошибка загрузки».
    public var message: LocalizedMessage {
        switch self {
        case .malformed: return .text("catalog.error.malformed")
        case .missingField: return .text("catalog.error.missing.field")
        case .duplicateID(let id): return LocalizedMessage("catalog.error.duplicate.id", .text(id))
        case .noARM64(let id): return LocalizedMessage("catalog.error.no.arm64", .text(id))
        case .badMemory(let id): return LocalizedMessage("catalog.error.memory", .text(id))
        case .badPort(let id, let raw):
            return LocalizedMessage("catalog.error.port", .text(id), .text(raw))
        case .duplicateHostPort(let id, let port):
            return LocalizedMessage("catalog.error.port.taken", .text(id), .number(port))
        }
    }

    /// Машинная запись для журнала и отладки.
    public var description: String { message.logText }
}

public extension Catalog {
    /// The catalog that ships inside the app bundle.
    static func bundled() throws -> Catalog {
        guard let url = Bundle.module.url(forResource: "catalog", withExtension: "yaml") else {
            throw CatalogError.malformed
        }
        return try load(from: url)
    }
}