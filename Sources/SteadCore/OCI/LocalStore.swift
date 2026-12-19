import Foundation
import OCIKit
import DockerAPIKit
import CodecKit

/// Состояние контейнера, созданного в приложении. Создание не зависит от
/// Docker: запись живёт на iPhone, а в Docker контейнер попадает при первой
/// возможности (после запуска или разморозки ВМ).
public enum LocalContainerState: String, Codable, Sendable {
    case pending
    /// Создан в Docker, но ещё ни разу не запускался.
    case created
    case running
    case exited
    case failed
}

/// Монтирование тома в контейнер: каталог тома на `data.img`
/// (`/var/lib/stead/volumes/<volumeName>`) попадает в `containerPath`.
public struct ContainerMount: Codable, Equatable, Hashable, Sendable {
    public var volumeName: String
    public var containerPath: String
    public var readOnly: Bool

    public init(volumeName: String, containerPath: String, readOnly: Bool = false) {
        self.volumeName = volumeName
        self.containerPath = containerPath
        self.readOnly = readOnly
    }
}

/// Публикация порта контейнера на телефоне. `hostPort == nil` — порт только
/// объявлен внутри контейнера, без проброса на телефон.
public struct PortMapping: Codable, Equatable, Hashable, Sendable {
    public var hostPort: Int?
    public var containerPort: Int
    public var `protocol`: String

    public init(hostPort: Int? = nil, containerPort: Int, protocol: String = "tcp") {
        self.hostPort = hostPort
        self.containerPort = containerPort
        self.protocol = `protocol`.lowercased()
    }

    private enum CodingKeys: String, CodingKey {
        case hostPort, containerPort, `protocol`
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hostPort = try container.decodeIfPresent(Int.self, forKey: .hostPort)
        containerPort = try container.decode(Int.self, forKey: .containerPort)
        `protocol` = try container.decode(String.self, forKey: .protocol).lowercased()
    }
}

/// Группа контейнеров (сеть Docker): контейнеры одной группы видят друг
/// друга по именам и изолированы от других групп. `name` совпадает с
/// `LocalContainer.groupID` и именем сети в агенте/Docker.
public struct LocalGroup: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var createdAt: Date
    /// Доступ контейнеров группы из локальной сети. Приоритетнее
    /// индивидуального `lanAccess` участника: пока включён, порты всех
    /// участников слушают `0.0.0.0`; когда выключен, возвращается
    /// индивидуальное значение контейнера.
    public var lanAccess: Bool

    public var id: String { name }

    public init(name: String, createdAt: Date = Date(), lanAccess: Bool = false) {
        self.name = name
        self.createdAt = createdAt
        self.lanAccess = lanAccess
    }

    private enum CodingKeys: String, CodingKey {
        case name, createdAt, lanAccess
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        lanAccess = try container.decodeIfPresent(Bool.self, forKey: .lanAccess) ?? false
    }
}

/// Итоговый доступ контейнера из локальной сети: групповой переключатель
/// приоритетнее индивидуального.
public enum ContainerNetworkAccess {
    public static func effective(individual: Bool, group: LocalGroup?) -> Bool {
        individual || (group?.lanAccess ?? false)
    }
}

/// Политика перезапуска контейнера (как в Docker, но с явным `mode`).
public enum ContainerRestartMode: String, Codable, CaseIterable, Sendable {
    case no
    case onFailure = "on-failure"
    case always
    case unlessStopped = "unless-stopped"
}

public struct ContainerRestartPolicy: Codable, Equatable, Sendable {
    public var mode: ContainerRestartMode
    public var maxRetries: Int

    public init(mode: ContainerRestartMode = .no, maxRetries: Int = 0) {
        self.mode = mode
        self.maxRetries = max(0, maxRetries)
    }

    private enum CodingKeys: String, CodingKey {
        case mode, maxRetries
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decode(ContainerRestartMode.self, forKey: .mode)
        maxRetries = max(0, try container.decode(Int.self, forKey: .maxRetries))
    }
}

/// Настройки журнала контейнера (драйвер и ротация). Сама ротация — в агенте.
public struct ContainerLogConfig: Codable, Equatable, Sendable {
    public var driver: String
    public var maxSize: String?
    public var maxFile: Int?

    public init(driver: String = "json-file", maxSize: String? = nil, maxFile: Int? = nil) {
        self.driver = driver
        self.maxSize = maxSize
        self.maxFile = maxFile
    }

    private enum CodingKeys: String, CodingKey {
        case driver, maxSize, maxFile
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        driver = try container.decode(String.self, forKey: .driver)
        maxSize = try container.decodeIfPresent(String.self, forKey: .maxSize)
        maxFile = try container.decodeIfPresent(Int.self, forKey: .maxFile)
    }
}

/// Контейнер, которым владеет приложение. Даже когда Docker выключен, запись
/// о контейнере хранится на iPhone и видна в списке; `dockerID` появляется
/// после импорта образа и создания контейнера в Docker.
public struct LocalContainer: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var imageReference: String
    public var command: [String]
    /// Дополнительные аргументы командной строки контейнера; в Docker уходят
    /// вместе с `command` в `Cmd` (если `command` пуст — только аргументы,
    /// они дополняют ENTRYPOINT образа).
    public var arguments: [String]
    public var environment: [String]
    /// Размер tmpfs `/dev/shm` в байтах; `nil` — умолчание Docker (64 МБ).
    public var shmSizeBytes: Int64?
    public var dockerID: String?
    public var state: LocalContainerState
    public var error: String?
    public var createdAt: Date
    /// Тома, смонтированные в контейнер. В Docker уходят `HostConfig.Mounts`.
    public var mounts: [ContainerMount]
    /// Опубликованные порты контейнера (несколько на контейнер).
    public var ports: [PortMapping]
    /// Доступ к опубликованным портам из локальной сети (`0.0.0.0`);
    /// `false` — только с этого iPhone (`127.0.0.1`).
    public var lanAccess: Bool
    /// Политика перезапуска при сбое/остановке.
    public var restartPolicy: ContainerRestartPolicy
    /// Лимит памяти контейнера в мегабайтах; `nil` — без лимита.
    public var memoryLimitMB: Int?
    /// Лимит CPU в nanoCPUs (1 CPU = 1_000_000_000); `nil` — без лимита.
    public var nanoCpus: Int64?
    /// Пользователь контейнера (`User` в OCI spec); пустая строка — из образа.
    public var user: String
    /// Привилегированный контейнер.
    public var privileged: Bool
    /// Пользовательские метки контейнера.
    public var labels: [String: String]
    /// Группа/сеть контейнера (заполняется в блоке сетей).
    public var groupID: String?
    /// Настройки журнала (драйвер, ротация).
    public var logConfig: ContainerLogConfig
    /// Команда запуска (ENTRYPOINT); `nil` — из образа.
    public var entrypoint: [String]?
    /// Имя хоста контейнера; `nil` — по имени контейнера.
    public var hostname: String?
    /// Рабочий каталог процесса; `nil` — из образа.
    public var workingDir: String?
    /// Дополнительные записи `/etc/hosts` (`имя:адрес`).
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
    /// Лимит swap в МБ (`-1` — без ограничения; только вместе с лимитом памяти).
    public var memorySwapMB: Int?
    public var cpuShares: Int?
    public var stopSignal: String?
    public var stopTimeout: Int?
    public var healthcheck: ContainerHealthcheck?
    /// Запускать процесс-инициализатор PID1 (как `docker run --init`).
    public var initProcess: Bool
    /// Порты, открытые для сети контейнера без публикации на телефоне
    /// (`--expose`); `hostPort` не задаётся.
    public var exposedPorts: [PortMapping]
    /// Интерактивный режим/TTY (`docker run -t`): Tty и OpenStdin в Docker API.
    public var tty: Bool
    /// Режимы пространств имён (`--ipc`, `--pid`, `--network`). На iOS
    /// допустимы только private/default/bridge и сеть своей группы; host
    /// отклоняется валидацией.
    public var ipcMode: String?
    public var pidMode: String?
    public var networkMode: String?

    public init(
        id: String = UUID().uuidString,
        name: String,
        imageReference: String,
        command: [String] = [],
        arguments: [String] = [],
        environment: [String] = [],
        shmSizeBytes: Int64? = nil,
        dockerID: String? = nil,
        state: LocalContainerState = .pending,
        error: String? = nil,
        createdAt: Date = Date(),
        mounts: [ContainerMount] = [],
        ports: [PortMapping] = [],
        lanAccess: Bool = false,
        restartPolicy: ContainerRestartPolicy = ContainerRestartPolicy(),
        memoryLimitMB: Int? = nil,
        nanoCpus: Int64? = nil,
        user: String = "",
        privileged: Bool = false,
        labels: [String: String] = [:],
        groupID: String? = nil,
        logConfig: ContainerLogConfig = ContainerLogConfig(),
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
        self.id = id
        self.name = name
        self.imageReference = imageReference
        self.command = command
        self.arguments = arguments
        self.environment = environment
        self.shmSizeBytes = shmSizeBytes
        self.dockerID = dockerID
        self.state = state
        self.error = error
        self.createdAt = createdAt
        self.mounts = mounts
        self.ports = ports
        self.lanAccess = lanAccess
        self.restartPolicy = restartPolicy
        self.memoryLimitMB = memoryLimitMB
        self.nanoCpus = nanoCpus
        self.user = user
        self.privileged = privileged
        self.labels = labels
        self.groupID = groupID
        self.logConfig = logConfig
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

    public var displayName: String {
        name.isEmpty ? String(id.prefix(12)) : name
    }

    /// Итоговая команда для Docker `Cmd`: команда и кастомные аргументы.
    public var fullCommand: [String] {
        command + arguments
    }

    public var isPending: Bool {
        state == .pending || state == .failed
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, imageReference, command, arguments, environment, shmSizeBytes
        case dockerID, state, error, createdAt
        case mounts, ports, lanAccess, restartPolicy, memoryLimitMB, nanoCpus
        case user, privileged, labels, groupID, logConfig
        case entrypoint, hostname, workingDir, extraHosts, dns, dnsSearch, dnsOptions
        case capAdd, capDrop, devices, readonlyRootfs, pidsLimit, ulimits
        case memorySwapMB, cpuShares, stopSignal, stopTimeout, healthcheck
        case initProcess, exposedPorts, tty, ipcMode, pidMode, networkMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        imageReference = try container.decode(String.self, forKey: .imageReference)
        command = try container.decode([String].self, forKey: .command)
        arguments = try container.decode([String].self, forKey: .arguments)
        environment = try container.decode([String].self, forKey: .environment)
        shmSizeBytes = try container.decodeIfPresent(Int64.self, forKey: .shmSizeBytes)
        dockerID = try container.decodeIfPresent(String.self, forKey: .dockerID)
        state = try container.decode(LocalContainerState.self, forKey: .state)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        mounts = try container.decode([ContainerMount].self, forKey: .mounts)
        ports = try container.decode([PortMapping].self, forKey: .ports)
        lanAccess = try container.decode(Bool.self, forKey: .lanAccess)
        restartPolicy = try container.decode(ContainerRestartPolicy.self, forKey: .restartPolicy)
        memoryLimitMB = try container.decodeIfPresent(Int.self, forKey: .memoryLimitMB)
        nanoCpus = try container.decodeIfPresent(Int64.self, forKey: .nanoCpus)
        user = try container.decode(String.self, forKey: .user)
        privileged = try container.decode(Bool.self, forKey: .privileged)
        labels = try container.decode([String: String].self, forKey: .labels)
        groupID = try container.decodeIfPresent(String.self, forKey: .groupID)
        logConfig = try container.decode(ContainerLogConfig.self, forKey: .logConfig)
        entrypoint = try container.decodeIfPresent([String].self, forKey: .entrypoint)
        hostname = try container.decodeIfPresent(String.self, forKey: .hostname)
        workingDir = try container.decodeIfPresent(String.self, forKey: .workingDir)
        extraHosts = try container.decodeIfPresent([String].self, forKey: .extraHosts) ?? []
        dns = try container.decodeIfPresent([String].self, forKey: .dns) ?? []
        dnsSearch = try container.decodeIfPresent([String].self, forKey: .dnsSearch) ?? []
        dnsOptions = try container.decodeIfPresent([String].self, forKey: .dnsOptions) ?? []
        capAdd = try container.decodeIfPresent([String].self, forKey: .capAdd) ?? []
        capDrop = try container.decodeIfPresent([String].self, forKey: .capDrop) ?? []
        devices = try container.decodeIfPresent([ContainerDevice].self, forKey: .devices) ?? []
        readonlyRootfs = try container.decodeIfPresent(Bool.self, forKey: .readonlyRootfs) ?? false
        pidsLimit = try container.decodeIfPresent(Int.self, forKey: .pidsLimit)
        ulimits = try container.decodeIfPresent([ContainerUlimit].self, forKey: .ulimits) ?? []
        memorySwapMB = try container.decodeIfPresent(Int.self, forKey: .memorySwapMB)
        cpuShares = try container.decodeIfPresent(Int.self, forKey: .cpuShares)
        stopSignal = try container.decodeIfPresent(String.self, forKey: .stopSignal)
        stopTimeout = try container.decodeIfPresent(Int.self, forKey: .stopTimeout)
        healthcheck = try container.decodeIfPresent(ContainerHealthcheck.self, forKey: .healthcheck)
        initProcess = try container.decodeIfPresent(Bool.self, forKey: .initProcess) ?? false
        exposedPorts = try container.decodeIfPresent([PortMapping].self, forKey: .exposedPorts) ?? []
        tty = try container.decodeIfPresent(Bool.self, forKey: .tty) ?? false
        ipcMode = try container.decodeIfPresent(String.self, forKey: .ipcMode)
        pidMode = try container.decodeIfPresent(String.self, forKey: .pidMode)
        networkMode = try container.decodeIfPresent(String.self, forKey: .networkMode)
    }
}

/// Проверка портов и конфликтов между контейнерами.
public enum ContainerPortRules {
    public static let allowedProtocols: Set<String> = ["tcp"]

    /// Проверить порты одного контейнера: диапазоны, протокол, служебные
    /// порты и дубли внутри контейнера. `nil` — всё верно.
    public static func validationError(
        ports: [PortMapping],
        reservedPorts: Set<Int> = [],
        reservedDescription: String? = nil
    ) -> String? {
        var seen = Set<String>()
        for mapping in ports {
            guard (1...65535).contains(mapping.containerPort) else {
                return "порт контейнера должен быть от 1 до 65535"
            }
            let proto = mapping.protocol.lowercased()
            guard allowedProtocols.contains(proto) else {
                return "протокол порта \(mapping.protocol) пока не поддерживается (только tcp)"
            }
            guard let hostPort = mapping.hostPort else { continue }
            guard (1024...65535).contains(hostPort) else {
                return "порт телефона должен быть от 1024 до 65535"
            }
            if reservedPorts.contains(hostPort) {
                if let reservedDescription, !reservedDescription.isEmpty {
                    return "порт \(hostPort) занят служебными портами Docker (\(reservedDescription))"
                }
                return "порт \(hostPort) занят служебным портом"
            }
            let key = "\(hostPort)/\(proto)"
            if !seen.insert(key).inserted {
                return "порт \(hostPort)/\(proto) указан дважды"
            }
        }
        return nil
    }

    /// Контейнеры, с которыми у `ports` совпадает опубликованный порт (не
    /// учитывая `excludingID`). Возвращает описания конфликтов.
    public static func conflicts(
        ports: [PortMapping],
        against containers: [(id: String, name: String, ports: [PortMapping])],
        excludingID: String? = nil
    ) -> [String] {
        var messages: [String] = []
        let wanted = ports.compactMap { mapping -> (key: String, port: Int)? in
            guard let hostPort = mapping.hostPort else { return nil }
            return ("\(hostPort)/\(mapping.protocol.lowercased())", hostPort)
        }
        for other in containers where other.id != excludingID {
            for mapping in other.ports {
                guard let hostPort = mapping.hostPort else { continue }
                let key = "\(hostPort)/\(mapping.protocol.lowercased())"
                if let match = wanted.first(where: { $0.key == key }) {
                    messages.append("порт \(match.port) уже занят контейнером «\(other.name.isEmpty ? String(other.id.prefix(12)) : other.name)»")
                }
            }
        }
        return messages
    }

    /// Занятые опубликованные порты по Docker-контейнерам: `(hostPort, proto)`.
    public static func occupiedHostPorts(
        containers: [DockerContainer],
        excludingID: String? = nil
    ) -> [(port: Int, name: String)] {
        var result: [(port: Int, name: String)] = []
        for container in containers where container.isRunning && container.id != excludingID {
            for port in container.publicPorts {
                result.append((port, container.displayName))
            }
        }
        return result
    }

    /// Понятная ошибка занятости порта для запуска контейнера.
    public static func startConflict(
        ports: [PortMapping],
        occupied: [(port: Int, name: String)]
    ) -> String? {
        for mapping in ports {
            guard let hostPort = mapping.hostPort else { continue }
            if let clash = occupied.first(where: { $0.port == hostPort && $0.name != "" }) {
                return "порт \(hostPort) уже занят контейнером «\(clash.name)»"
            }
        }
        return nil
    }
}

/// Переменные окружения контейнера из многострочного поля в приложении:
/// одна строка — одна пара `KEY=value`. Значение может содержать пробелы и
/// знаки `=`, имя — буквы, цифры и `_`, первая буква или `_`.
public enum ContainerEnvironment {
    public struct ParseError: Error, Equatable, CustomStringConvertible {
        public let line: Int
        public let reason: String

        public var description: String {
            "переменные окружения, строка \(line): \(reason)"
        }
    }

    public static func parse(_ text: String) throws -> [String] {
        var result: [String] = []
        for (offset, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            guard let eq = line.firstIndex(of: "=") else {
                throw ParseError(line: offset + 1, reason: "ожидали KEY=value")
            }
            let key = String(line[..<eq])
            let value = String(line[line.index(after: eq)...])
            guard isValidKey(key) else {
                throw ParseError(line: offset + 1, reason: "недопустимое имя «\(key)»")
            }
            result.append("\(key)=\(value)")
        }
        return result
    }

    private static func isValidKey(_ key: String) -> Bool {
        guard let first = key.first, first.isLetter || first == "_" else { return false }
        return key.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
}

/// Разбор строки команды/аргументов контейнера: пробелы делят на слова,
/// одинарные и двойные кавычки сохраняют пробелы, обратный слэш экранирует
/// следующий символ (вне одинарных кавычек).
public enum ContainerCommandLine {
    public struct ParseError: Error, Equatable, CustomStringConvertible {
        public let reason: String

        public var description: String {
            "аргументы команды: \(reason)"
        }
    }

    public static func parse(_ text: String) throws -> [String] {
        var tokens: [String] = []
        var current = ""
        var tokenStarted = false
        var quote: Character?
        var escaped = false
        for character in text {
            if escaped {
                current.append(character)
                tokenStarted = true
                escaped = false
                continue
            }
            if let activeQuote = quote {
                if character == "\\" && activeQuote == "\"" {
                    escaped = true
                } else if character == activeQuote {
                    quote = nil
                } else {
                    current.append(character)
                }
                tokenStarted = true
                continue
            }
            if character == "\"" || character == "'" {
                quote = character
                tokenStarted = true
            } else if character == "\\" {
                escaped = true
                tokenStarted = true
            } else if character.isWhitespace {
                if tokenStarted {
                    tokens.append(current)
                    current = ""
                    tokenStarted = false
                }
            } else {
                current.append(character)
                tokenStarted = true
            }
        }
        if escaped {
            throw ParseError(reason: "висячий обратный слэш")
        }
        if quote != nil {
            throw ParseError(reason: "незакрытая кавычка")
        }
        if tokenStarted {
            tokens.append(current)
        }
        return tokens
    }
}

/// Удаления, которые не дошли до Docker, пока он был выключен. Выполняются
/// при первом подключении к Docker и только после успеха снимаются.
public struct PendingRename: Codable, Equatable, Sendable {
    public var containerID: String
    public var name: String

    public init(containerID: String, name: String) {
        self.containerID = containerID
        self.name = name
    }
}

public struct PendingDeletes: Codable, Equatable, Sendable {
    public var containerIDs: [String]
    public var imageReferences: [String]
    /// Контейнеры, при удалении которых нужно убрать и тома (`v=1`).
    public var removeVolumes: [String]
    /// Отложенные переименования контейнеров, созданных при выключенной ВМ.
    public var renames: [PendingRename]

    public init(
        containerIDs: [String] = [],
        imageReferences: [String] = [],
        removeVolumes: [String] = [],
        renames: [PendingRename] = []
    ) {
        self.containerIDs = containerIDs
        self.imageReferences = imageReferences
        self.removeVolumes = removeVolumes
        self.renames = renames
    }

    public var isEmpty: Bool {
        containerIDs.isEmpty && imageReferences.isEmpty && renames.isEmpty
    }

    private enum CodingKeys: String, CodingKey {
        case containerIDs, imageReferences, removeVolumes, renames
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        containerIDs = try container.decodeIfPresent([String].self, forKey: .containerIDs) ?? []
        imageReferences = try container.decodeIfPresent([String].self, forKey: .imageReferences) ?? []
        removeVolumes = try container.decodeIfPresent([String].self, forKey: .removeVolumes) ?? []
        renames = try container.decodeIfPresent([PendingRename].self, forKey: .renames) ?? []
    }
}

public enum LocalStoreError: Error, Equatable, CustomStringConvertible {
    case io(String)

    public var description: String {
        switch self {
        case .io(let reason):
            return "хранилище iPhone: \(reason)"
        }
    }
}

/// Данные на самом iPhone: OCI-расклад образов и список контейнеров.
///
/// Живёт в `Application Support/Stead/Store`, отдельно от дисков гостя:
/// скачивание образов и создание контейнеров работают при выключенной ВМ и
/// выключенном Docker, а в Docker всё попадает при его появлении.
public struct LocalStore: Sendable {
    public let root: URL
    public let layout: ImageLayout

    public init(root: URL) {
        self.root = root
        self.layout = ImageLayout(root: root.appendingPathComponent("oci", isDirectory: true))
    }

    public var containersURL: URL { root.appendingPathComponent("containers.json") }
    public var groupsURL: URL { root.appendingPathComponent("groups.json") }
    public var pendingURL: URL { root.appendingPathComponent("pending.json") }

    /// Готовит каталоги, чистит недокачанные слои прошлых запусков. Скачанные
    /// блобы и записи не трогает.
    public func prepare() throws {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            try layout.prepare()
        } catch {
            throw LocalStoreError.io(error.localizedDescription)
        }
        layout.cleanTemporaryFiles()
    }

    /// Образы из OCI-индекса. Это источник правды без Docker.
    public func images() throws -> [StoredImage] {
        let descriptors = try layout.images()
        return descriptors.compactMap { descriptor -> StoredImage? in
            guard let reference = descriptor.reference else { return nil }
            let downloadedAt = descriptor.annotations?[ImageLayout.downloadedAtAnnotation]
                .flatMap(RegistryClient.date(fromISO8601:)) ?? Date(timeIntervalSince1970: 0)
            let registry = descriptor.annotations?[ImageLayout.registryAnnotation]
                ?? RegistryReference.parse(reference)?.registry
                ?? RegistryReference.defaultRegistry
            return StoredImage(
                reference: reference,
                digest: descriptor.digest,
                sizeBytes: layout.imageSize(digest: descriptor.digest),
                platform: descriptor.platform?.text ?? "linux/arm64",
                downloadedAt: downloadedAt,
                sourceRegistry: registry
            )
        }
    }

    /// Удалить образ из хранилища iPhone. Контейнеры, созданные из образа,
    /// остаются: их снапшоты живут в containerd отдельно, а недостающий образ
    /// скачается заново при запуске контейнера.
    public func removeImage(reference: String) throws {
        do {
            try layout.removeImage(reference: reference)
        } catch {
            throw LocalStoreError.io(error.localizedDescription)
        }
    }

    public func storedReference(matching reference: String) throws -> String? {
        try images().first { ImageName.same($0.reference, reference) }?.reference
    }

    public func containers() throws -> [LocalContainer] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: containersURL.path) else { return [] }
        do {
            let data = try Data(contentsOf: containersURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([LocalContainer].self, from: data)
        } catch {
            throw LocalStoreError.io("не читается список контейнеров: \(error.localizedDescription)")
        }
    }

    public func saveContainers(_ containers: [LocalContainer]) throws {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(containers).write(to: containersURL, options: .atomic)
        } catch {
            throw LocalStoreError.io("список контейнеров не записался: \(error.localizedDescription)")
        }
    }

    /// Группы контейнеров, сохранённые на iPhone. При выключенной ВМ список
    /// групп ведётся локально и переносится в Docker при его появлении.
    public func groups() throws -> [LocalGroup] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: groupsURL.path) else { return [] }
        do {
            let data = try Data(contentsOf: groupsURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([LocalGroup].self, from: data)
        } catch {
            throw LocalStoreError.io("не читается список групп: \(error.localizedDescription)")
        }
    }

    public func saveGroups(_ groups: [LocalGroup]) throws {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(groups).write(to: groupsURL, options: .atomic)
        } catch {
            throw LocalStoreError.io("список групп не записался: \(error.localizedDescription)")
        }
    }

    /// Свести записи iPhone с контейнерами живого Docker: если контейнер,
    /// который приложение считает запущенным, в Docker отсутствует (после
    /// восстановления снимка старше изменений или Docker потерял контейнер),
    /// запись возвращается в `pending`, чтобы синхронизация создала его заново.
    /// Если Docker-контейнер найден по имени, то у записи обновляется
    /// `dockerID` — пересоздавать контейнер с занятым именем не нужно.
    public func reconcileContainers(
        withDockerIDs ids: Set<String>,
        namesByID: [String: [String]] = [:]
    ) throws -> (containers: [LocalContainer], changed: Bool) {
        var list = try containers()
        var changed = false
        var byName: [String: String] = [:]
        for (id, names) in namesByID {
            for raw in names {
                let name = raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
                if !name.isEmpty, byName[name] == nil { byName[name] = id }
            }
        }
        for index in list.indices {
            if list[index].isPending {
                if list[index].dockerID == nil,
                   !list[index].name.isEmpty,
                   let matched = byName[list[index].name] {
                    list[index].dockerID = matched
                    list[index].state = .created
                    list[index].error = nil
                    changed = true
                }
                continue
            }
            if let dockerID = list[index].dockerID, ids.contains(dockerID) { continue }
            if !list[index].name.isEmpty, let matched = byName[list[index].name] {
                if list[index].dockerID != matched {
                    list[index].dockerID = matched
                    changed = true
                }
                continue
            }
            list[index].state = .pending
            list[index].dockerID = nil
            list[index].error = nil
            changed = true
        }
        if changed { try saveContainers(list) }
        return (list, changed)
    }

    /// Перевести записи запущенных контейнеров в `exited`: ВМ выключена или
    /// приложение запущено заново, а процессов контейнеров уже нет. Нужно,
    /// чтобы интерфейс не показывал остановленный контейнер запущенным.
    public func markRunningContainersStopped() throws -> (containers: [LocalContainer], changed: Bool) {
        var list = try containers()
        var changed = false
        for index in list.indices where list[index].state == .running {
            list[index].state = .exited
            changed = true
        }
        if changed { try saveContainers(list) }
        return (list, changed)
    }

    public func pendingDeletes() throws -> PendingDeletes {
        guard FileManager.default.fileExists(atPath: pendingURL.path) else { return PendingDeletes() }
        do {
            let data = try Data(contentsOf: pendingURL)
            return try JSONDecoder().decode(PendingDeletes.self, from: data)
        } catch {
            throw LocalStoreError.io("не читается очередь удалений: \(error.localizedDescription)")
        }
    }

    public func savePendingDeletes(_ pending: PendingDeletes) throws {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if pending.isEmpty {
                try? manager.removeItem(at: pendingURL)
            } else {
                try encoder.encode(pending).write(to: pendingURL, options: .atomic)
            }
        } catch {
            throw LocalStoreError.io("очередь удалений не записалась: \(error.localizedDescription)")
        }
    }

    /// Собирает `docker-archive` для `POST /images/load` из локального
    /// OCI-расклада. Слои не распаковываются и не пересобираются.
    public func makeDockerArchive(reference: String, to url: URL) throws -> DockerArchive.Contents {
        let spelling = try storedReference(matching: reference) ?? reference
        return try DockerArchive.write(layout: layout, reference: spelling, to: url)
    }
}

/// Строка списка образов: одно место хранения или оба сразу.
public struct ImageRow: Equatable, Sendable, Identifiable {
    public var id: String
    public var reference: String
    public var digest: String
    public var sizeBytes: Int64
    public var inStore: Bool
    public var inDocker: Bool
    public var dockerID: String?

    public init(
        id: String,
        reference: String,
        digest: String,
        sizeBytes: Int64,
        inStore: Bool,
        inDocker: Bool,
        dockerID: String?
    ) {
        self.id = id
        self.reference = reference
        self.digest = digest
        self.sizeBytes = sizeBytes
        self.inStore = inStore
        self.inDocker = inDocker
        self.dockerID = dockerID
    }

    public var presence: String {
        switch (inStore, inDocker) {
        case (true, true): return "на iPhone · в Docker"
        case (true, false): return "на iPhone"
        case (false, true): return "в Docker"
        case (false, false): return "нет"
        }
    }
}

/// Строка списка контейнеров: локальная запись и/или живой контейнер Docker.
public struct ContainerRow: Equatable, Sendable, Identifiable {
    public var id: String
    public var displayName: String
    public var image: String
    public var stateLabel: String
    public var details: String
    public var localID: String?
    public var dockerID: String?
    public var isPending: Bool
    public var error: String?

    public init(
        id: String,
        displayName: String,
        image: String,
        stateLabel: String,
        details: String,
        localID: String?,
        dockerID: String?,
        isPending: Bool,
        error: String?
    ) {
        self.id = id
        self.displayName = displayName
        self.image = image
        self.stateLabel = stateLabel
        self.details = details
        self.localID = localID
        self.dockerID = dockerID
        self.isPending = isPending
        self.error = error
    }

    /// Контейнер запущен (или перезапускается) по данным Docker/локальной
    /// записи; по этому признаку доступна кнопка остановки. Ожидающий
    /// создания контейнер никогда не считается запущенным.
    public var isRunning: Bool {
        !isPending && (stateLabel == "running" || stateLabel == "restarting")
    }
}

/// Сведение данных iPhone и ответов Docker в один список без дублей.
public enum CatalogMerge {
    public static func images(
        stored: [StoredImage],
        docker: [DockerImage],
        dockerKnown: Bool
    ) -> [ImageRow] {
        var rows: [ImageRow] = []
        var claimed: Set<String> = []
        for image in stored {
            let match = docker.first { candidate in
                candidate.references.contains { ImageName.same($0, image.reference) }
            }
            if let match { claimed.insert(match.id) }
            rows.append(
                ImageRow(
                    id: "store:\(image.canonical)",
                    reference: image.reference,
                    digest: image.digest,
                    sizeBytes: image.sizeBytes,
                    inStore: true,
                    inDocker: match != nil,
                    dockerID: match?.id
                )
            )
        }
        for image in docker where !claimed.contains(image.id) {
            rows.append(
                ImageRow(
                    id: "docker:\(image.id)",
                    reference: image.displayName,
                    digest: "",
                    sizeBytes: image.sizeBytes,
                    inStore: false,
                    inDocker: true,
                    dockerID: image.id
                )
            )
        }
        return rows
    }

    public static func containers(
        local: [LocalContainer],
        docker: [DockerContainer],
        dockerKnown: Bool
    ) -> [ContainerRow] {
        let byID = dockerKnown
            ? Dictionary(uniqueKeysWithValues: docker.map { ($0.id, $0) })
            : [:]
        let byName = dockerKnown
            ? Dictionary(uniqueKeysWithValues: docker.map { ($0.displayName, $0) })
            : [:]
        var claimed: Set<String> = []
        var rows: [ContainerRow] = []
        for container in local {
            var match = container.dockerID.flatMap { byID[$0] }
            if match == nil, !container.name.isEmpty {
                if let candidate = byName[container.name], !claimed.contains(candidate.id) {
                    match = candidate
                }
            }
            if let matched = match, claimed.contains(matched.id) { match = nil }
            if let match { claimed.insert(match.id) }
            if let match {
                var parts = [match.image]
                if !match.portSummary.isEmpty { parts.append("порты \(match.portSummary)") }
                if let shm = container.shmSizeBytes {
                    parts.append("shm \(shm / 1_048_576) МБ")
                }
                if !match.status.isEmpty { parts.append(match.status) }
                rows.append(
                    ContainerRow(
                        id: container.id,
                        displayName: container.name.isEmpty ? match.displayName : container.name,
                        image: container.imageReference,
                        stateLabel: match.state,
                        details: parts.joined(separator: " · "),
                        localID: container.id,
                        dockerID: match.id,
                        isPending: false,
                        error: container.error
                    )
                )
            } else {
                let stateLabel: String
                switch container.state {
                case .pending: stateLabel = "ждёт Docker"
                case .created: stateLabel = "created"
                case .running:
                    // Живой Docker авторитетен: если записи нет в его списке,
                    // контейнер не запущен, даже если локальная запись осталась
                    // `.running` (например, после восстановления снимка).
                    stateLabel = dockerKnown ? "exited" : "running"
                case .exited: stateLabel = "exited"
                case .failed: stateLabel = "ошибка"
                }
                var details = [container.imageReference]
                let publishedPorts = container.ports.compactMap { mapping in
                    mapping.hostPort.map { "\($0)→\(mapping.containerPort)/\(mapping.protocol)" }
                }
                if !publishedPorts.isEmpty {
                    details.append("порты \(publishedPorts.joined(separator: ", "))")
                } else if let first = container.ports.first {
                    details.append("порт \(first.containerPort)/\(first.protocol) без публикации")
                }
                if !container.mounts.isEmpty {
                    details.append("тома \(container.mounts.map(\.volumeName).joined(separator: ", "))")
                }
                if let shm = container.shmSizeBytes {
                    details.append("shm \(shm / 1_048_576) МБ")
                }
                if let command = container.command.isEmpty ? nil : container.command.joined(separator: " ") {
                    details.append("команда \(command)")
                }
                rows.append(
                    ContainerRow(
                        id: container.id,
                        displayName: container.displayName,
                        image: container.imageReference,
                        stateLabel: stateLabel,
                        details: details.joined(separator: " · "),
                        localID: container.id,
                        // При известном Docker-списке отсутствующий в нём
                        // dockerID устарел: запуск/остановка должны идти
                        // через синхронизацию, а не по старому ID.
                        dockerID: dockerKnown ? nil : container.dockerID,
                        isPending: container.isPending,
                        error: container.error
                    )
                )
            }
        }
        for container in docker where dockerKnown && !claimed.contains(container.id) {
            var parts = [container.image]
            if !container.portSummary.isEmpty { parts.append("порты \(container.portSummary)") }
            if !container.status.isEmpty { parts.append(container.status) }
            rows.append(
                ContainerRow(
                    id: "docker:\(container.id)",
                    displayName: container.displayName,
                    image: container.image,
                    stateLabel: container.state,
                    details: parts.joined(separator: " · "),
                    localID: nil,
                    dockerID: container.id,
                    isPending: false,
                    error: nil
                )
            )
        }
        return rows
    }
}
