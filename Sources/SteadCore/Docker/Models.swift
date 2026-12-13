// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

public enum ContainerStatus: String, Codable, Sendable {
    case created
    case running
    case paused
    case restarting
    case exited
    case dead
    case removing

    public var isRunning: Bool { self == .running || self == .restarting }
}

/// Куда контейнер смонтировал папку с данными: `GET /containers/json` отдаёт
/// это полем `Mounts`. По нему видно, чей это том (`t_68dbd0bf`).
public struct ContainerMount: Codable, Equatable, Sendable {
    /// `volume`, `bind` или `tmpfs`.
    public var type: String?
    public var name: String?
    public var destination: String?

    public init(type: String? = nil, name: String? = nil, destination: String? = nil) {
        self.type = type
        self.name = name
        self.destination = destination
    }

    enum CodingKeys: String, CodingKey {
        case type = "Type"
        case name = "Name"
        case destination = "Destination"
    }
}

public struct ContainerSummary: Codable, Equatable, Sendable {
    public var id: String
    public var names: [String]
    public var image: String
    public var state: ContainerStatus
    public var status: String?
    public var labels: [String: String]
    /// Порты на стороне хоста, которые занял контейнер: по ним выбирается
    /// свободный порт для нового сервиса.
    public var publicPorts: [Int]
    /// Смонтированные папки с данными и каталоги.
    public var mounts: [ContainerMount]

    public init(
        id: String,
        names: [String],
        image: String,
        state: ContainerStatus,
        status: String? = nil,
        labels: [String: String] = [:],
        publicPorts: [Int] = [],
        mounts: [ContainerMount] = []
    ) {
        self.id = id
        self.names = names
        self.image = image
        self.state = state
        self.status = status
        self.labels = labels
        self.publicPorts = publicPorts
        self.mounts = mounts
    }

    public var displayName: String {
        names.first.map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 } ?? String(id.prefix(12))
    }

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case names = "Names"
        case image = "Image"
        case state = "State"
        case status = "Status"
        case labels = "Labels"
        case ports = "Ports"
        case mounts = "Mounts"
    }

    /// `Ports` приходит массивом объектов вида
    /// `{"PrivatePort":80,"PublicPort":8080,"Type":"tcp"}`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        names = try container.decodeIfPresent([String].self, forKey: .names) ?? []
        image = try container.decodeIfPresent(String.self, forKey: .image) ?? ""
        state = try container.decode(ContainerStatus.self, forKey: .state)
        status = try container.decodeIfPresent(String.self, forKey: .status)
        labels = try container.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        let entries = try container.decodeIfPresent([PortEntry].self, forKey: .ports) ?? []
        publicPorts = entries.compactMap { $0.publicPort }
        mounts = try container.decodeIfPresent([ContainerMount].self, forKey: .mounts) ?? []
    }

    /// Кодируем те же поля, что и читаем: кэш списка контейнеров на диске.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(names, forKey: .names)
        try container.encode(image, forKey: .image)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encode(labels, forKey: .labels)
        let entries = publicPorts.map { PortEntry(publicPort: $0) }
        try container.encode(entries, forKey: .ports)
        try container.encode(mounts, forKey: .mounts)
    }

    private struct PortEntry: Codable {
        var publicPort: Int?

        enum CodingKeys: String, CodingKey {
            case publicPort = "PublicPort"
        }
    }
}

/// Строка списка образов.
///
/// Сюда же положены два признака «где образ лежит» — в хранилище iPhone и/или в
/// Docker. Раньше список собирался из двух источников и признак был один,
/// зашитый в id (`oci:<digest>`), поэтому образ, попавший в Docker мимо
/// приложения (`docker build`, `docker load`, прошлые версии), в списке не
/// появлялся вовсе (`t_7d63356c`): его строка либо терялась, либо считалась
/// «скачанной на iPhone».
public struct ImageSummary: Codable, Equatable, Sendable {
    public var id: String
    public var repoTags: [String]
    public var sizeBytes: Int64
    /// Digest'ы манифестов, известные движку (`RepoDigests`): по ним строка
    /// движка сходится со строкой хранилища. `Id` для этого не годится — это
    /// digest конфига, а не манифеста.
    public var repoDigests: [String]
    /// Образ лежит в хранилище iPhone (`Store/oci`).
    public var inStore: Bool
    /// Образ есть в Docker (гость).
    public var inDocker: Bool

    public init(
        id: String,
        repoTags: [String],
        sizeBytes: Int64,
        repoDigests: [String] = [],
        inStore: Bool = false,
        inDocker: Bool = true
    ) {
        self.id = id
        self.repoTags = repoTags
        self.sizeBytes = sizeBytes
        self.repoDigests = repoDigests
        self.inStore = inStore
        self.inDocker = inDocker
    }

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case repoTags = "RepoTags"
        case sizeBytes = "Size"
        case repoDigests = "RepoDigests"
        case inStore
        case inDocker
    }

    /// Чтение снисходительное, и это не украшение: движок отдаёт `"RepoTags":
    /// null` и `"RepoDigests": null` для образов без тегов (висячие слои после
    /// `docker build`, `<none>` после прошлых версий). Строгое чтение валило
    /// весь ответ `/images/json` целиком — и в списке не появлялось ни одного
    /// образа движка, включая только что созданный контейнером (`memos`).
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        repoTags = try container.decodeIfPresent([String].self, forKey: .repoTags) ?? []
        sizeBytes = try container.decodeIfPresent(Int64.self, forKey: .sizeBytes) ?? 0
        repoDigests = try container.decodeIfPresent([String].self, forKey: .repoDigests) ?? []
        inStore = try container.decodeIfPresent(Bool.self, forKey: .inStore) ?? false
        inDocker = try container.decodeIfPresent(Bool.self, forKey: .inDocker) ?? true
    }

    /// Digest'ы манифестов строки: из `RepoDigests` (`nginx@sha256:…` → `sha256:…`).
    public var manifestDigests: Set<String> {
        Set(repoDigests.compactMap { digest in
            guard let at = digest.lastIndex(of: "@") else { return digitDigest(digest) }
            return digitDigest(String(digest[digest.index(after: at)...]))
        })
    }

    private func digitDigest(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        return text.hasPrefix("sha256:") ? text : nil
    }
}

/// One sample of `docker stats` in its one-shot form.
public struct ContainerStats: Codable, Equatable, Sendable {
    public var containerID: String
    public var memoryUsageBytes: Int64
    public var memoryLimitBytes: Int64
    public var cpuPercent: Double

    public init(containerID: String, memoryUsageBytes: Int64, memoryLimitBytes: Int64, cpuPercent: Double) {
        self.containerID = containerID
        self.memoryUsageBytes = memoryUsageBytes
        self.memoryLimitBytes = memoryLimitBytes
        self.cpuPercent = cpuPercent
    }

    enum CodingKeys: String, CodingKey {
        case containerID = "id"
        case memoryStats = "memory_stats"
        case cpuStats = "cpu_stats"
        case precpuStats = "precpu_stats"
    }

    private struct MemoryStats: Codable {
        var usage: Int64?
        var limit: Int64?
    }

    private struct CPUStats: Codable {
        var cpuUsage: CPUUsage?
        var systemUsage: Int64?

        struct CPUUsage: Codable {
            var totalUsage: Int64?

            enum CodingKeys: String, CodingKey {
                case totalUsage = "total_usage"
            }
        }

        enum CodingKeys: String, CodingKey {
            case cpuUsage = "cpu_usage"
            case systemUsage = "system_cpu_usage"
        }
    }

    enum MemoryCodingKeys: String, CodingKey {
        case usage
        case limit
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        containerID = try container.decodeIfPresent(String.self, forKey: .containerID) ?? ""
        let memory = try container.decodeIfPresent(MemoryStats.self, forKey: .memoryStats)
        memoryUsageBytes = memory?.usage ?? 0
        memoryLimitBytes = memory?.limit ?? 0

        let cpu = try container.decodeIfPresent(CPUStats.self, forKey: .cpuStats)
        let previous = try container.decodeIfPresent(CPUStats.self, forKey: .precpuStats)
        let cpuDelta = Double((cpu?.cpuUsage?.totalUsage ?? 0) - (previous?.cpuUsage?.totalUsage ?? 0))
        let systemDelta = Double((cpu?.systemUsage ?? 0) - (previous?.systemUsage ?? 0))
        if systemDelta > 0, cpuDelta >= 0 {
            cpuPercent = cpuDelta / systemDelta * 100
        } else {
            cpuPercent = 0
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(containerID, forKey: .containerID)
    }
}

/// Проверка здоровья контейнера: `Healthcheck` в корне запроса.
///
/// Длительности API ждёт в наносекундах, команда — массивом: первый элемент
/// способ запуска, дальше сама команда.
public struct HealthcheckSpec: Codable, Equatable, Sendable {
    /// `["CMD-SHELL", "curl -f http://localhost/"]`.
    public var test: [String]
    public var intervalNanoseconds: Int64?
    public var timeoutNanoseconds: Int64?
    public var retries: Int?

    public init(
        test: [String],
        intervalNanoseconds: Int64? = nil,
        timeoutNanoseconds: Int64? = nil,
        retries: Int? = nil
    ) {
        self.test = test
        self.intervalNanoseconds = intervalNanoseconds
        self.timeoutNanoseconds = timeoutNanoseconds
        self.retries = retries
    }

    enum CodingKeys: String, CodingKey {
        case test = "Test"
        case intervalNanoseconds = "Interval"
        case timeoutNanoseconds = "Timeout"
        case retries = "Retries"
    }
}

/// Предел ресурса процесса: `nofile=1024:2048`.
public struct UlimitSpec: Codable, Equatable, Sendable {
    public var name: String
    public var soft: Int
    public var hard: Int

    public init(name: String, soft: Int, hard: Int) {
        self.name = name
        self.soft = soft
        self.hard = hard
    }

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case soft = "Soft"
        case hard = "Hard"
    }
}

/// Request body for `POST /containers/create`.
public struct CreateContainerRequest: Codable, Equatable, Sendable {
    public struct HostConfig: Codable, Equatable, Sendable {
        public var memoryBytes: Int64?
        public var nanoCPUs: Int64?
        public var pidsLimit: Int?
        public var shmSizeBytes: Int64?
        public var portBindings: [String: [PortBinding]]
        public var binds: [String]
        public var restartPolicy: RestartPolicySpec
        /// Права сверх обычного набора (`--cap-add`).
        public var capAdd: [String]?
        /// Права, которых контейнер лишается (`--cap-drop`).
        public var capDrop: [String]?
        public var privileged: Bool?
        public var securityOpt: [String]?
        public var readOnlyRootfs: Bool?
        public var dns: [String]?
        public var dnsSearch: [String]?
        public var dnsOptions: [String]?
        public var extraHosts: [String]?
        /// Сеть контейнера (`NetworkMode`): `stead`, `host` или `bridge`.
        /// `nil` — как раньше: docker выберет сеть сам.
        public var networkMode: String?
        /// Свой init первым процессом (PID 1).
        public var initProcess: Bool?
        public var stopSignal: String?
        /// Каталоги в памяти: путь → параметры монтирования.
        public var tmpfs: [String: String]?
        public var ulimits: [UlimitSpec]?
        public var sysctls: [String: String]?

        public struct PortBinding: Codable, Equatable, Sendable {
            public var hostIP: String
            public var hostPort: String

            public init(hostIP: String = "", hostPort: String) {
                self.hostIP = hostIP
                self.hostPort = hostPort
            }

            enum CodingKeys: String, CodingKey {
                case hostIP = "HostIp"
                case hostPort = "HostPort"
            }
        }

        public struct RestartPolicySpec: Codable, Equatable, Sendable {
            public var name: String
            public var maximumRetryCount: Int

            public init(name: String = "no", maximumRetryCount: Int = 0) {
                self.name = name
                self.maximumRetryCount = maximumRetryCount
            }

            enum CodingKeys: String, CodingKey {
                case name = "Name"
                case maximumRetryCount = "MaximumRetryCount"
            }
        }

        public init(
            memoryBytes: Int64? = nil,
            nanoCPUs: Int64? = nil,
            pidsLimit: Int? = nil,
            shmSizeBytes: Int64? = nil,
            portBindings: [String: [PortBinding]] = [:],
            binds: [String] = [],
            restartPolicy: RestartPolicySpec = .init(),
            capAdd: [String]? = nil,
            capDrop: [String]? = nil,
            privileged: Bool? = nil,
            securityOpt: [String]? = nil,
            readOnlyRootfs: Bool? = nil,
            dns: [String]? = nil,
            dnsSearch: [String]? = nil,
            dnsOptions: [String]? = nil,
            extraHosts: [String]? = nil,
            networkMode: String? = nil,
            initProcess: Bool? = nil,
            stopSignal: String? = nil,
            tmpfs: [String: String]? = nil,
            ulimits: [UlimitSpec]? = nil,
            sysctls: [String: String]? = nil
        ) {
            self.memoryBytes = memoryBytes
            self.nanoCPUs = nanoCPUs
            self.pidsLimit = pidsLimit
            self.shmSizeBytes = shmSizeBytes
            self.portBindings = portBindings
            self.binds = binds
            self.restartPolicy = restartPolicy
            self.capAdd = capAdd
            self.capDrop = capDrop
            self.privileged = privileged
            self.securityOpt = securityOpt
            self.readOnlyRootfs = readOnlyRootfs
            self.dns = dns
            self.dnsSearch = dnsSearch
            self.dnsOptions = dnsOptions
            self.extraHosts = extraHosts
            self.networkMode = networkMode
            self.initProcess = initProcess
            self.stopSignal = stopSignal
            self.tmpfs = tmpfs
            self.ulimits = ulimits
            self.sysctls = sysctls
        }

        enum CodingKeys: String, CodingKey {
            case memoryBytes = "Memory"
            case nanoCPUs = "NanoCpus"
            case pidsLimit = "PidsLimit"
            case shmSizeBytes = "ShmSize"
            case portBindings = "PortBindings"
            case binds = "Binds"
            case restartPolicy = "RestartPolicy"
            case capAdd = "CapAdd"
            case capDrop = "CapDrop"
            case privileged = "Privileged"
            case securityOpt = "SecurityOpt"
            case readOnlyRootfs = "ReadonlyRootfs"
            case dns = "Dns"
            case dnsSearch = "DnsSearch"
            case dnsOptions = "DnsOptions"
            case extraHosts = "ExtraHosts"
            case networkMode = "NetworkMode"
            case initProcess = "Init"
            case stopSignal = "StopSignal"
            case tmpfs = "Tmpfs"
            case ulimits = "Ulimits"
            case sysctls = "Sysctls"
        }
    }

    public var image: String
    public var cmd: [String]?
    public var entrypoint: [String]?
    public var environment: [String]
    public var exposedPorts: [String: [String: String]]
    public var workingDir: String?
    public var user: String?
    /// Имя хоста внутри контейнера (`--hostname`).
    public var hostname: String?
    public var healthcheck: HealthcheckSpec?
    public var hostConfig: HostConfig
    /// Сеть и имена внутри неё; `nil` — без явной сети.
    public var networkingConfig: NetworkingConfig?
    public var labels: [String: String]

    public init(
        image: String,
        cmd: [String]? = nil,
        entrypoint: [String]? = nil,
        environment: [String] = [],
        exposedPorts: [String: [String: String]] = [:],
        workingDir: String? = nil,
        user: String? = nil,
        hostname: String? = nil,
        healthcheck: HealthcheckSpec? = nil,
        hostConfig: HostConfig = .init(),
        networkingConfig: NetworkingConfig? = nil,
        labels: [String: String] = [:]
    ) {
        self.image = image
        self.cmd = cmd
        self.entrypoint = entrypoint
        self.environment = environment
        self.exposedPorts = exposedPorts
        self.workingDir = workingDir
        self.user = user
        self.hostname = hostname
        self.healthcheck = healthcheck
        self.hostConfig = hostConfig
        self.networkingConfig = networkingConfig
        self.labels = labels
    }

    enum CodingKeys: String, CodingKey {
        case image = "Image"
        case cmd = "Cmd"
        case entrypoint = "Entrypoint"
        case environment = "Env"
        case exposedPorts = "ExposedPorts"
        case workingDir = "WorkingDir"
        case user = "User"
        case hostname = "Hostname"
        case healthcheck = "Healthcheck"
        case hostConfig = "HostConfig"
        case networkingConfig = "NetworkingConfig"
        case labels = "Labels"
    }
}

/// Куда подключить контейнер: сеть и имена, по которым его видят соседи.
///
/// Без этого объект `stead` был бы просто сетью без DNS-записей: docker
/// регистрирует имя контейнера и алиасы именно из `EndpointsConfig`.
public struct NetworkingConfig: Codable, Equatable, Sendable {
    public struct EndpointConfig: Codable, Equatable, Sendable {
        /// Имена внутри сети: по ним контейнер находят другие контейнеры.
        public var aliases: [String]

        public init(aliases: [String] = []) {
            self.aliases = aliases
        }

        enum CodingKeys: String, CodingKey {
            case aliases = "Aliases"
        }
    }

    /// Сеть → её настройки для этого контейнера.
    public var endpoints: [String: EndpointConfig]

    public init(endpoints: [String: EndpointConfig] = [:]) {
        self.endpoints = endpoints
    }

    enum CodingKeys: String, CodingKey {
        case endpoints = "EndpointsConfig"
    }
}

public struct CreateContainerResponse: Codable, Equatable, Sendable {
    public var id: String

    enum CodingKeys: String, CodingKey {
        case id = "Id"
    }
}