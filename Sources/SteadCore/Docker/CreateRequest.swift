// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Единственное место, где рецепт сервиса превращается в тело
/// `POST /containers/create`.
///
/// Сборка тела живёт в ядре, а не в хосте движка: тесты на Linux собирают
/// только `SteadCore`, поэтому маппинг в теле запроса проверяется здесь и
/// нигде больше. Порты, память, тома и параметры `docker run` сходятся в одном
/// объекте — второго места, где можно забыть параметр, нет.
public struct ContainerCreateSpec: Equatable, Sendable {
    public var image: String
    /// Имя контейнера: из него получается DNS-имя внутри сети группы.
    public var name: String?
    /// Сеть группы, если у группы включена общая сеть и контейнер в ней.
    /// `nil` — обычная сеть docker, как раньше.
    public var groupNetwork: String?
    public var environment: [String: String]
    public var ports: [PortMapping]
    public var volumes: [String]
    /// Лимит памяти в мебибайтах; 0 — без ограничения.
    public var memoryMB: Int
    /// Расширенные параметры. `nil` — тело как до появления параметров.
    public var options: ContainerOptions?
    public var labels: [String: String]

    public init(
        image: String,
        name: String? = nil,
        groupNetwork: String? = nil,
        environment: [String: String] = [:],
        ports: [PortMapping] = [],
        volumes: [String] = [],
        memoryMB: Int = 0,
        options: ContainerOptions? = nil,
        labels: [String: String] = [:]
    ) {
        self.image = image
        self.name = name
        self.groupNetwork = groupNetwork
        self.environment = environment
        self.ports = ports
        self.volumes = volumes
        self.memoryMB = memoryMB
        self.options = options
        self.labels = labels
    }

    /// Тело запроса. Бросает ``ContainerOptionError`` с именем параметра, если
    /// значение не прошло проверку: до демона кривое значение не доходит.
    public func request() throws -> CreateContainerRequest {
        let options = try options?.validated()
        // Сеть решает, что вообще можно опубликовать: в режиме `host` docker
        // отвергает порт-маппинг (`conflicting options`), поэтому привязки в
        // тело не попадают. Человек видит предупреждение в форме, а не отказ
        // демона через полминуты.
        let plan = ContainerNetworkPlan(
            network: options?.network,
            groupNetwork: groupNetwork,
            containerName: name
        )

        var bindings: [String: [CreateContainerRequest.HostConfig.PortBinding]] = [:]
        var exposed: [String: [String: String]] = [:]
        if plan.mode.publishesPorts {
            for mapping in ports where mapping.proto == .tcp {
                let key = "\(mapping.containerPort)/tcp"
                bindings[key] = [.init(hostIP: mapping.hostIP ?? "", hostPort: "\(mapping.hostPort)")]
                exposed[key] = [:]
            }
        }

        var hostConfig = CreateContainerRequest.HostConfig(
            memoryBytes: memoryMB > 0 ? Int64(memoryMB) * 1_000_000 : nil,
            portBindings: bindings,
            binds: volumes,
            restartPolicy: Self.restartPolicy(options?.restart)
        )
        // `nil` — обычная сеть docker: ключ в тело не попадает, поведение как
        // до появления параметра.
        hostConfig.networkMode = plan.name

        var networkingConfig: NetworkingConfig?
        if let network = plan.name, plan.resolvesNames {
            networkingConfig = NetworkingConfig(endpoints: [
                network: .init(aliases: plan.aliases)
            ])
        }

        var request = CreateContainerRequest(
            image: image,
            environment: environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" },
            exposedPorts: exposed,
            hostConfig: hostConfig,
            networkingConfig: networkingConfig,
            labels: labels
        )

        guard let options else { return request }

        // Корень тела: там, где docker CLI кладёт эти флаги.
        request.hostname = options.hostname
        request.user = options.user
        request.workingDir = options.workdir
        request.entrypoint = Self.words(options.entrypoint)
        request.cmd = Self.words(options.cmd)
        if let health = options.health, !health.isEmpty {
            request.healthcheck = HealthcheckSpec(
                test: ["CMD-SHELL", health.command ?? ""],
                intervalNanoseconds: health.interval.flatMap(ContainerOptions.duration),
                timeoutNanoseconds: health.timeout.flatMap(ContainerOptions.duration),
                retries: health.retries
            )
        }

        hostConfig.nanoCPUs = options.cpus.flatMap(ContainerOptions.nanoCPUs)
        hostConfig.pidsLimit = options.pidsLimit
        hostConfig.shmSizeBytes = options.shmSize.flatMap(ContainerOptions.bytes)
        hostConfig.capAdd = Self.list(options.capAdd)
        hostConfig.capDrop = Self.list(options.capDrop)
        hostConfig.privileged = options.privileged
        hostConfig.securityOpt = Self.list(options.securityOpt)
        hostConfig.readOnlyRootfs = options.readOnlyRootfs
        hostConfig.dns = Self.list(options.dns)
        hostConfig.dnsSearch = Self.list(options.dnsSearch)
        hostConfig.dnsOptions = Self.list(options.dnsOptions)
        hostConfig.extraHosts = Self.list(options.extraHosts)
        hostConfig.initProcess = options.initProcess
        hostConfig.stopSignal = options.stopSignal
        hostConfig.tmpfs = Self.pairs(options.tmpfs, parse: ContainerOptions.parseTmpfs) { ($0.path, $0.options) }
        let ulimits = ContainerOptions.cleaned(options.ulimits).compactMap { raw in
            ContainerOptions.parseUlimit(raw).map { UlimitSpec(name: $0.name, soft: $0.soft, hard: $0.hard) }
        }
        hostConfig.ulimits = ulimits.isEmpty ? nil : ulimits
        hostConfig.sysctls = Self.pairs(options.sysctls, parse: ContainerOptions.parseSysctl) { ($0.key, $0.value) }
        request.hostConfig = hostConfig
        return request
    }

    /// `no` | `on-failure[:N]`; пусто — политика по умолчанию, как раньше.
    static func restartPolicy(_ raw: String?) -> CreateContainerRequest.HostConfig.RestartPolicySpec {
        guard let raw, let parsed = ContainerOptions.parseRestart(raw) else { return .init() }
        return .init(name: parsed.name, maximumRetryCount: parsed.retries)
    }

    /// Команда строкой: слова разделены пробелами. Кавычки не разбираем —
    /// значения уходят в контейнер как есть, без оболочки посередине.
    static func words(_ raw: String?) -> [String]? {
        guard let raw else { return nil }
        let parts = raw.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        return parts.isEmpty ? nil : parts
    }

    static func list(_ values: [String]) -> [String]? {
        let cleaned = ContainerOptions.cleaned(values)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Пары из строк вида `a=b` (`tmpfs`, `sysctl`).
    static func pairs<T>(
        _ values: [String],
        parse: (String) -> T?,
        extract: (T) -> (String, String)
    ) -> [String: String]? {
        var result: [String: String] = [:]
        for raw in ContainerOptions.cleaned(values) {
            guard let parsed = parse(raw) else { continue }
            let (key, value) = extract(parsed)
            result[key] = value
        }
        return result.isEmpty ? nil : result
    }
}
