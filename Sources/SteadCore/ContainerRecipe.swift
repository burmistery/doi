// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation
import CodecKit

public enum RecipeFormat: String, Sendable {
    /// Читаемый JSON-текст рецепта.
    case standard
    /// Компактный текст: `stead1:` + base64url(zlib(JSON)).
    case compact
}

public enum RecipeParseError: Error, Equatable, CustomStringConvertible, Sendable {
    case empty
    case invalidPrefix
    case invalidBase64
    case compressionFailed(String)
    case invalidJSON(String, offset: Int?)
    case unsupportedVersion(Int)
    case invalidField(String, String)

    public var description: String {
        switch self {
        case .empty:
            return "текст рецепта пуст"
        case .invalidPrefix:
            return "неизвестный формат рецепта: ожидается JSON или stead1:…"
        case .invalidBase64:
            return "рецепт повреждён: base64url не разбирается"
        case .compressionFailed(let message):
            return "рецепт повреждён: zlib — \(message)"
        case .invalidJSON(let message, let offset):
            if let offset {
                return "рецепт не является JSON (позиция \(offset)): \(message)"
            }
            return "рецепт не является JSON: \(message)"
        case .unsupportedVersion(let version):
            return "рецепт версии \(version) не поддерживается (нужна версия \(ContainerRecipe.currentVersion))"
        case .invalidField(let field, let message):
            return "поле «\(field)»: \(message)"
        }
    }
}

/// Контейнер в текстовом рецепте. Один и тот же тип используется и для
/// одиночного контейнера, и для участника группы.
public struct RecipeContainer: Codable, Equatable, Sendable {
    public var name: String
    public var image: String
    public var command: [String]
    public var arguments: [String]
    public var environment: [String]
    public var ports: [PortMapping]
    public var mounts: [ContainerMount]
    public var lanAccess: Bool
    public var restartPolicy: ContainerRestartPolicy
    public var memoryLimitMB: Int?
    public var nanoCpus: Int64?
    public var user: String
    public var privileged: Bool
    public var labels: [String: String]
    public var logConfig: ContainerLogConfig
    public var shmSizeBytes: Int64?
    public var entrypoint: [String]?
    public var hostname: String?
    public var workingDir: String?
    public var extraHosts: [String]
    public var dns: [String]
    public var dnsSearch: [String]
    public var dnsOptions: [String]
    public var capAdd: [String]
    public var capDrop: [String]
    public var devices: [ContainerDevice]
    public var readonlyRootfs: Bool
    public var pidsLimit: Int?
    public var ulimits: [ContainerUlimit]
    public var memorySwapMB: Int?
    public var cpuShares: Int?
    public var stopSignal: String?
    public var stopTimeout: Int?
    public var healthcheck: ContainerHealthcheck?
    public var initProcess: Bool
    public var exposedPorts: [PortMapping]
    public var tty: Bool
    public var ipcMode: String?
    public var pidMode: String?
    public var networkMode: String?

    public init(
        name: String,
        image: String,
        command: [String] = [],
        arguments: [String] = [],
        environment: [String] = [],
        ports: [PortMapping] = [],
        mounts: [ContainerMount] = [],
        lanAccess: Bool = false,
        restartPolicy: ContainerRestartPolicy = ContainerRestartPolicy(),
        memoryLimitMB: Int? = nil,
        nanoCpus: Int64? = nil,
        user: String = "",
        privileged: Bool = false,
        labels: [String: String] = [:],
        logConfig: ContainerLogConfig = ContainerLogConfig(),
        shmSizeBytes: Int64? = nil,
        entrypoint: [String]? = nil,
        hostname: String? = nil,
        workingDir: String? = nil,
        extraHosts: [String] = [],
        dns: [String] = [],
        dnsSearch: [String] = [],
        dnsOptions: [String] = [],
        capAdd: [String] = [],
        capDrop: [String] = [],
        devices: [ContainerDevice] = [],
        readonlyRootfs: Bool = false,
        pidsLimit: Int? = nil,
        ulimits: [ContainerUlimit] = [],
        memorySwapMB: Int? = nil,
        cpuShares: Int? = nil,
        stopSignal: String? = nil,
        stopTimeout: Int? = nil,
        healthcheck: ContainerHealthcheck? = nil,
        initProcess: Bool = false,
        exposedPorts: [PortMapping] = [],
        tty: Bool = false,
        ipcMode: String? = nil,
        pidMode: String? = nil,
        networkMode: String? = nil
    ) {
        self.name = name
        self.image = image
        self.command = command
        self.arguments = arguments
        self.environment = environment
        self.ports = ports
        self.mounts = mounts
        self.lanAccess = lanAccess
        self.restartPolicy = restartPolicy
        self.memoryLimitMB = memoryLimitMB
        self.nanoCpus = nanoCpus
        self.user = user
        self.privileged = privileged
        self.labels = labels
        self.logConfig = logConfig
        self.shmSizeBytes = shmSizeBytes
        self.entrypoint = entrypoint
        self.hostname = hostname
        self.workingDir = workingDir
        self.extraHosts = extraHosts
        self.dns = dns
        self.dnsSearch = dnsSearch
        self.dnsOptions = dnsOptions
        self.capAdd = capAdd
        self.capDrop = capDrop
        self.devices = devices
        self.readonlyRootfs = readonlyRootfs
        self.pidsLimit = pidsLimit
        self.ulimits = ulimits
        self.memorySwapMB = memorySwapMB
        self.cpuShares = cpuShares
        self.stopSignal = stopSignal
        self.stopTimeout = stopTimeout
        self.healthcheck = healthcheck
        self.initProcess = initProcess
        self.exposedPorts = exposedPorts
        self.tty = tty
        self.ipcMode = ipcMode
        self.pidMode = pidMode
        self.networkMode = networkMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        image = try c.decode(String.self, forKey: .image)
        command = try c.decode([String].self, forKey: .command)
        arguments = try c.decode([String].self, forKey: .arguments)
        environment = try c.decode([String].self, forKey: .environment)
        ports = try c.decode([PortMapping].self, forKey: .ports)
        mounts = try c.decode([ContainerMount].self, forKey: .mounts)
        lanAccess = try c.decode(Bool.self, forKey: .lanAccess)
        restartPolicy = try c.decode(ContainerRestartPolicy.self, forKey: .restartPolicy)
        memoryLimitMB = try c.decodeIfPresent(Int.self, forKey: .memoryLimitMB)
        nanoCpus = try c.decodeIfPresent(Int64.self, forKey: .nanoCpus)
        user = try c.decode(String.self, forKey: .user)
        privileged = try c.decode(Bool.self, forKey: .privileged)
        labels = try c.decode([String: String].self, forKey: .labels)
        logConfig = try c.decode(ContainerLogConfig.self, forKey: .logConfig)
        shmSizeBytes = try c.decodeIfPresent(Int64.self, forKey: .shmSizeBytes)
        entrypoint = try c.decodeIfPresent([String].self, forKey: .entrypoint)
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname)
        workingDir = try c.decodeIfPresent(String.self, forKey: .workingDir)
        extraHosts = try c.decodeIfPresent([String].self, forKey: .extraHosts) ?? []
        dns = try c.decodeIfPresent([String].self, forKey: .dns) ?? []
        dnsSearch = try c.decodeIfPresent([String].self, forKey: .dnsSearch) ?? []
        dnsOptions = try c.decodeIfPresent([String].self, forKey: .dnsOptions) ?? []
        capAdd = try c.decodeIfPresent([String].self, forKey: .capAdd) ?? []
        capDrop = try c.decodeIfPresent([String].self, forKey: .capDrop) ?? []
        devices = try c.decodeIfPresent([ContainerDevice].self, forKey: .devices) ?? []
        readonlyRootfs = try c.decodeIfPresent(Bool.self, forKey: .readonlyRootfs) ?? false
        pidsLimit = try c.decodeIfPresent(Int.self, forKey: .pidsLimit)
        ulimits = try c.decodeIfPresent([ContainerUlimit].self, forKey: .ulimits) ?? []
        memorySwapMB = try c.decodeIfPresent(Int.self, forKey: .memorySwapMB)
        cpuShares = try c.decodeIfPresent(Int.self, forKey: .cpuShares)
        stopSignal = try c.decodeIfPresent(String.self, forKey: .stopSignal)
        stopTimeout = try c.decodeIfPresent(Int.self, forKey: .stopTimeout)
        healthcheck = try c.decodeIfPresent(ContainerHealthcheck.self, forKey: .healthcheck)
        initProcess = try c.decodeIfPresent(Bool.self, forKey: .initProcess) ?? false
        exposedPorts = try c.decodeIfPresent([PortMapping].self, forKey: .exposedPorts) ?? []
        tty = try c.decodeIfPresent(Bool.self, forKey: .tty) ?? false
        ipcMode = try c.decodeIfPresent(String.self, forKey: .ipcMode)
        pidMode = try c.decodeIfPresent(String.self, forKey: .pidMode)
        networkMode = try c.decodeIfPresent(String.self, forKey: .networkMode)
    }

    private enum CodingKeys: String, CodingKey {
        case name, image, command, arguments, environment, ports, mounts
        case lanAccess, restartPolicy, memoryLimitMB, nanoCpus
        case user, privileged, labels, logConfig, shmSizeBytes
        case entrypoint, hostname, workingDir, extraHosts, dns, dnsSearch, dnsOptions
        case capAdd, capDrop, devices, readonlyRootfs, pidsLimit, ulimits
        case memorySwapMB, cpuShares, stopSignal, stopTimeout, healthcheck
        case initProcess, exposedPorts, tty, ipcMode, pidMode, networkMode
    }

    public init(container: LocalContainer, includeSecrets: Bool = false) {
        name = container.name
        image = container.imageReference
        command = container.command
        arguments = container.arguments
        if includeSecrets {
            environment = container.environment
        } else {
            environment = container.environment.filter { entry in
                guard let key = ContainerRecipe.environmentKey(entry) else { return true }
                return !ContainerRecipe.isSecretEnvironmentKey(key)
            }
        }
        ports = container.ports
        mounts = container.mounts
        lanAccess = container.lanAccess
        restartPolicy = container.restartPolicy
        memoryLimitMB = container.memoryLimitMB
        nanoCpus = container.nanoCpus
        user = container.user
        privileged = container.privileged
        labels = container.labels
        logConfig = container.logConfig
        shmSizeBytes = container.shmSizeBytes
        entrypoint = container.entrypoint
        hostname = container.hostname
        workingDir = container.workingDir
        extraHosts = container.extraHosts
        dns = container.dns
        dnsSearch = container.dnsSearch
        dnsOptions = container.dnsOptions
        capAdd = container.capAdd
        capDrop = container.capDrop
        devices = container.devices
        readonlyRootfs = container.readonlyRootfs
        pidsLimit = container.pidsLimit
        ulimits = container.ulimits
        memorySwapMB = container.memorySwapMB
        cpuShares = container.cpuShares
        stopSignal = container.stopSignal
        stopTimeout = container.stopTimeout
        healthcheck = container.healthcheck
        initProcess = container.initProcess
        exposedPorts = container.exposedPorts
        tty = container.tty
        ipcMode = container.ipcMode
        pidMode = container.pidMode
        networkMode = container.networkMode
    }

    /// Восстановить локальный контейнер из рецепта (новый id, состояние
    /// `pending`: Docker создаст его при следующей синхронизации).
    public func makeLocalContainer(group: String?, createdAt: Date = Date()) -> LocalContainer {
        LocalContainer(
            id: UUID().uuidString,
            name: name,
            imageReference: image,
            command: command,
            arguments: arguments,
            environment: environment,
            shmSizeBytes: shmSizeBytes,
            dockerID: nil,
            state: .pending,
            error: nil,
            createdAt: createdAt,
            mounts: mounts,
            ports: ports,
            lanAccess: lanAccess,
            restartPolicy: restartPolicy,
            memoryLimitMB: memoryLimitMB,
            nanoCpus: nanoCpus,
            user: user,
            privileged: privileged,
            labels: labels,
            groupID: group,
            logConfig: logConfig,
            entrypoint: entrypoint,
            hostname: hostname,
            workingDir: workingDir,
            extraHosts: extraHosts,
            dns: dns,
            dnsSearch: dnsSearch,
            dnsOptions: dnsOptions,
            capAdd: capAdd,
            capDrop: capDrop,
            devices: devices,
            readonlyRootfs: readonlyRootfs,
            pidsLimit: pidsLimit,
            ulimits: ulimits,
            memorySwapMB: memorySwapMB,
            cpuShares: cpuShares,
            stopSignal: stopSignal,
            stopTimeout: stopTimeout,
            healthcheck: healthcheck,
            initProcess: initProcess,
            exposedPorts: exposedPorts,
            tty: tty,
            ipcMode: ipcMode,
            pidMode: pidMode,
            networkMode: networkMode
        )
    }
}

/// Текстовый рецепт контейнера или группы контейнеров: переносит параметры
/// между устройствами, не раскрывая секреты окружения по умолчанию.
public struct ContainerRecipe: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let compactPrefix = "stead1:"

    public var version: Int
    /// Имя группы/сети, если рецепт описывает группу.
    public var group: String?
    public var containers: [RecipeContainer]

    public init(version: Int = ContainerRecipe.currentVersion, group: String? = nil, containers: [RecipeContainer]) {
        self.version = version
        self.group = group
        self.containers = containers
    }

    /// Рецепт одного контейнера.
    public init(container: LocalContainer, includeSecrets: Bool = false) {
        self.version = Self.currentVersion
        self.group = container.groupID
        self.containers = [RecipeContainer(container: container, includeSecrets: includeSecrets)]
    }

    /// Рецепт группы со всеми её контейнерами.
    public init(group: LocalGroup, containers: [LocalContainer], includeSecrets: Bool = false) {
        self.version = Self.currentVersion
        self.group = group.name
        self.containers = containers.map {
            RecipeContainer(container: $0, includeSecrets: includeSecrets)
        }
    }

    // MARK: Секреты окружения

    /// Ключ из строки `KEY=VALUE`; `nil`, если строка без `=`.
    public static func environmentKey(_ entry: String) -> String? {
        guard let eq = entry.firstIndex(of: "=") else { return nil }
        return String(entry[..<eq])
    }

    /// Считается ли переменная секретом по имени (значение такого ключа
    /// вырезается из рецепта, если явно не попросили обратное).
    public static func isSecretEnvironmentKey(_ rawKey: String) -> Bool {
        let key = rawKey.uppercased()
        let markers = [
            "PASSWORD", "PASSWD", "PASS", "SECRET", "TOKEN", "API_KEY", "APIKEY",
            "PRIVATE_KEY", "PRIVATEKEY", "CREDENTIAL", "ACCESS_KEY", "ACCESSKEY",
            "AUTH", "SESSION_KEY", "ENCRYPTION_KEY", "SIGNING_KEY", "SSH_KEY",
        ]
        if markers.contains(where: { key.contains($0) }) {
            return true
        }
        // `*_KEY` и `KEY` в конце имени тоже секрет (например STRIPE_KEY).
        return key.hasSuffix("_KEY") || key == "KEY"
    }

    // MARK: Кодирование и разбор

    /// Стандартное (JSON) или компактное (`stead1:` + base64url/zlib) кодирование.
    public func encode(to format: RecipeFormat = .standard, includeSecrets: Bool = false) throws -> String {
        let payload = includeSecrets ? self : filteredSecrets()
        let data = try JSONEncoder.recipe.encode(payload)
        switch format {
        case .standard:
            return String(decoding: data, as: UTF8.self)
        case .compact:
            return try Self.compactEncode(data)
        }
    }

    /// Компактный рецепт: `stead1:` + base64url без выравнивания.
    public func encodeCompact(includeSecrets: Bool = false) throws -> String {
        try encode(to: .compact, includeSecrets: includeSecrets)
    }

    private func filteredSecrets() -> ContainerRecipe {
        var copy = self
        copy.containers = copy.containers.map { container in
            var item = container
            item.environment = item.environment.filter { entry in
                guard let key = Self.environmentKey(entry) else { return true }
                return !Self.isSecretEnvironmentKey(key)
            }
            return item
        }
        return copy
    }

    public static func parse(from text: String) throws -> ContainerRecipe {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RecipeParseError.empty }
        let data: Data
        if trimmed.hasPrefix(compactPrefix) {
            let body = String(trimmed.dropFirst(compactPrefix.count))
            data = try compactDecode(body)
        } else if trimmed.hasPrefix("{") {
            guard let raw = trimmed.data(using: .utf8) else {
                throw RecipeParseError.invalidJSON("не UTF-8", offset: nil)
            }
            data = raw
        } else if trimmed.hasPrefix("stead") && trimmed.contains(":") {
            throw RecipeParseError.invalidPrefix
        } else {
            guard let raw = trimmed.data(using: .utf8) else {
                throw RecipeParseError.invalidJSON("не UTF-8", offset: nil)
            }
            data = raw
        }
        let recipe: ContainerRecipe
        do {
            recipe = try JSONDecoder().decode(ContainerRecipe.self, from: data)
        } catch let error as DecodingError {
            throw RecipeParseError.invalidJSON(Self.describeDecodingError(error), offset: Self.decodingOffset(error))
        } catch {
            throw RecipeParseError.invalidJSON(error.localizedDescription, offset: nil)
        }
        guard recipe.version == currentVersion else {
            throw RecipeParseError.unsupportedVersion(recipe.version)
        }
        guard !recipe.containers.isEmpty else {
            throw RecipeParseError.invalidField("containers", "рецепт без контейнеров")
        }
        for (index, container) in recipe.containers.enumerated() {
            if container.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw RecipeParseError.invalidField("containers[\(index)].name", "пустое имя контейнера")
            }
            if container.image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw RecipeParseError.invalidField("containers[\(index)].image", "не указан образ")
            }
            if container.ports.contains(where: { $0.containerPort <= 0 || $0.containerPort > 65535 }) {
                throw RecipeParseError.invalidField("containers[\(index)].ports", "недопустимый порт контейнера")
            }
            if container.ports.contains(where: { ($0.hostPort ?? 0) < 0 || ($0.hostPort ?? 0) > 65535 }) {
                throw RecipeParseError.invalidField("containers[\(index)].ports", "недопустимый порт хоста")
            }
        }
        if recipe.containers.count > 1, recipe.group == nil || recipe.group?.isEmpty == true {
            throw RecipeParseError.invalidField("group", "для нескольких контейнеров нужна группа")
        }
        return recipe
    }

    public static func parse(data: Data) throws -> ContainerRecipe {
        guard let text = String(data: data, encoding: .utf8) else {
            throw RecipeParseError.invalidJSON("не UTF-8", offset: nil)
        }
        return try parse(from: text)
    }

    /// Локальные контейнеры для импорта (и, если есть группа, локальная группа).
    public func makeLocalContainers(createdAt: Date = Date()) -> (group: LocalGroup?, containers: [LocalContainer]) {
        let localGroup: LocalGroup?
        if let group, !group.isEmpty {
            localGroup = LocalGroup(name: group, createdAt: createdAt)
        } else {
            localGroup = nil
        }
        let locals = containers.map { item in
            item.makeLocalContainer(group: localGroup?.name, createdAt: createdAt)
        }
        return (localGroup, locals)
    }

    // MARK: Compact (zlib через CodecKit)

    private static func compactEncode(_ data: Data) throws -> String {
        let tempDir = FileManager.default.temporaryDirectory
        let rawURL = tempDir.appendingPathComponent("stead-recipe-\(UUID().uuidString).json")
        let zlibURL = tempDir.appendingPathComponent("stead-recipe-\(UUID().uuidString).zlib")
        defer {
            try? FileManager.default.removeItem(at: rawURL)
            try? FileManager.default.removeItem(at: zlibURL)
        }
        do {
            try data.write(to: rawURL)
            let deflater = try ZlibDeflater(url: zlibURL)
            try deflater.write(data)
            try deflater.finish()
            let compressed = try Data(contentsOf: zlibURL)
            return compactPrefix + base64URLEncode(compressed)
        } catch {
            throw RecipeParseError.compressionFailed(String(describing: error))
        }
    }

    private static func compactDecode(_ body: String) throws -> Data {
        guard let compressed = base64URLDecode(body) else {
            throw RecipeParseError.invalidBase64
        }
        let tempDir = FileManager.default.temporaryDirectory
        let zlibURL = tempDir.appendingPathComponent("stead-recipe-\(UUID().uuidString).zlib")
        let rawURL = tempDir.appendingPathComponent("stead-recipe-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: zlibURL)
            try? FileManager.default.removeItem(at: rawURL)
        }
        do {
            try compressed.write(to: zlibURL)
            let reader = try ZlibReader(url: zlibURL)
            var output = Data()
            while !reader.streamEnded {
                let piece = try reader.read(upTo: 64 * 1024)
                if piece.isEmpty, !reader.streamEnded {
                    throw RecipeParseError.compressionFailed("поток оборван")
                }
                output.append(piece)
                if output.count > 16 * 1024 * 1024 {
                    throw RecipeParseError.compressionFailed("рецепт слишком большой")
                }
            }
            try reader.expectEnd()
            return output
        } catch let error as RecipeParseError {
            throw error
        } catch {
            throw RecipeParseError.compressionFailed(String(describing: error))
        }
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ text: String) -> Data? {
        var base64 = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }

    private static func describeDecodingError(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, let context):
            return "нет поля \(key.stringValue) (\(context.debugDescription))"
        case .typeMismatch(let type, let context):
            return "неверный тип \(type) (\(context.debugDescription))"
        case .valueNotFound(let type, let context):
            return "нет значения \(type) (\(context.debugDescription))"
        case .dataCorrupted(let context):
            return context.debugDescription
        @unknown default:
            return String(describing: error)
        }
    }

    private static func decodingOffset(_ error: DecodingError) -> Int? {
        let context: DecodingError.Context?
        switch error {
        case .keyNotFound(_, let ctx): context = ctx
        case .typeMismatch(_, let ctx): context = ctx
        case .valueNotFound(_, let ctx): context = ctx
        case .dataCorrupted(let ctx): context = ctx
        @unknown default: context = nil
        }
        guard let context else { return nil }
        return context.codingPath.last?.intValue
    }
}

extension JSONEncoder {
    fileprivate static var recipe: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}
