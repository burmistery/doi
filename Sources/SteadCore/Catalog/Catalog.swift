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
    /// Имя контейнера, если пользователь его задал. nil — имя по умолчанию.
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
    /// Запускать контейнер сразу после сохранения. `nil` в старых записях —
    /// значит «да»: так ведёт себя ``startsAfterCreate``.
    public var startAfterCreate: Bool?

    /// Запускать ли контейнер сразу после создания.
    public var startsAfterCreate: Bool { startAfterCreate ?? true }

    /// Оболочка терминала: по умолчанию `/bin/sh`.
    public var resolvedShell: String {
        guard let shell else { return "/bin/sh" }
        let trimmed = shell.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "/bin/sh" : trimmed
    }

    /// Имя контейнера в docker.
    ///
    /// Пользовательское, если задано. Иначе — из названия и короткого хвоста id
    /// (`nginx-d2addb`): читаемо и не сталкивается с другим сервисом того же
    /// образа. Префикса `stead-` больше нет: искать «свои» контейнеры теперь
    /// помогают метки, а не имя.
    public var resolvedName: String {
        if let containerName {
            let trimmed = containerName.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        let base = title.lowercased().filter { allowed.contains($0) }
        let suffix = String(id.suffix(6)).lowercased()
        let head = base.isEmpty ? "service" : base
        return "\(head)-\(suffix)"
    }

    /// Итоговая ссылка на образ с учётом реестра.
    public var imageReference: String {
        guard let registry, !registry.trimmingCharacters(in: .whitespaces).isEmpty else {
            return image
        }
        return "\(registry.trimmingCharacters(in: .whitespaces))/\(image)"
    }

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
        containerName: String? = nil,
        interactive: Bool = false,
        hardStop: Bool = false,
        shell: String? = nil,
        options: ContainerOptions? = nil,
        startAfterCreate: Bool? = nil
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
        self.containerName = containerName
        self.interactive = interactive
        self.hardStop = hardStop
        self.shell = shell
        self.options = options
        self.startAfterCreate = startAfterCreate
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

public enum CatalogError: Error, Equatable, CustomStringConvertible {
    case malformed
    case missingField
    case duplicateID(String)
    case noARM64(String)
    case badMemory(String)
    case badPort(String, String)
    case duplicateHostPort(String, Int)

    public var description: String {
        switch self {
        case .malformed: return "каталог повреждён"
        case .missingField: return "в записи каталога не хватает обязательного поля"
        case .duplicateID(let id): return "повторяющийся идентификатор контейнера: \(id)"
        case .noARM64(let id): return "у контейнера \(id) нет сборки linux/arm64"
        case .badMemory(let id): return "у контейнера \(id) некорректный лимит памяти"
        case .badPort(let id, let raw): return "у контейнера \(id) некорректный порт: \(raw)"
        case .duplicateHostPort(let id, let port): return "контейнер \(id) повторно занимает порт \(port)"
        }
    }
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