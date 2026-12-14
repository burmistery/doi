// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// A parsed `compose.yaml` reduced to what the app supports.
///
/// The loader keeps only supported keys; anything else is reported through
/// ``ComposeLoadResult/unsupported`` so the UI can show what will not be applied.
public struct ComposeFile: Equatable, Sendable {
    public var name: String
    public var services: [String: ComposeService]
    public var volumes: [String: ComposeVolume]
    public var networks: [String: ComposeNetwork]

    public init(
        name: String,
        services: [String: ComposeService],
        volumes: [String: ComposeVolume] = [:],
        networks: [String: ComposeNetwork] = [:]
    ) {
        self.name = name
        self.services = services
        self.volumes = volumes
        self.networks = networks
    }
}

public struct ComposeService: Equatable, Sendable {
    public var image: String?
    public var build: ComposeBuild?
    public var command: [String]?
    public var entrypoint: [String]?
    public var environment: [String: String]
    public var ports: [PortMapping]
    public var volumes: [VolumeMount]
    public var dependsOn: [String: DependsCondition]
    public var healthcheck: Healthcheck?
    public var restart: RestartPolicy
    public var user: String?
    public var workingDir: String?
    public var profiles: [String]
    public var memoryLimitBytes: Int64?
    public var cpus: Double?
    public var shmSizeBytes: Int64?

    public init(
        image: String? = nil,
        build: ComposeBuild? = nil,
        command: [String]? = nil,
        entrypoint: [String]? = nil,
        environment: [String: String] = [:],
        ports: [PortMapping] = [],
        volumes: [VolumeMount] = [],
        dependsOn: [String: DependsCondition] = [:],
        healthcheck: Healthcheck? = nil,
        restart: RestartPolicy = .no,
        user: String? = nil,
        workingDir: String? = nil,
        profiles: [String] = [],
        memoryLimitBytes: Int64? = nil,
        cpus: Double? = nil,
        shmSizeBytes: Int64? = nil
    ) {
        self.image = image
        self.build = build
        self.command = command
        self.entrypoint = entrypoint
        self.environment = environment
        self.ports = ports
        self.volumes = volumes
        self.dependsOn = dependsOn
        self.healthcheck = healthcheck
        self.restart = restart
        self.user = user
        self.workingDir = workingDir
        self.profiles = profiles
        self.memoryLimitBytes = memoryLimitBytes
        self.cpus = cpus
        self.shmSizeBytes = shmSizeBytes
    }
}

public struct ComposeBuild: Equatable, Sendable {
    public var context: String
    public var dockerfile: String?
    public var args: [String: String]

    public init(context: String, dockerfile: String? = nil, args: [String: String] = [:]) {
        self.context = context
        self.dockerfile = dockerfile
        self.args = args
    }
}

public struct ComposeVolume: Equatable, Sendable {
    public var driver: String?

    public init(driver: String? = nil) {
        self.driver = driver
    }
}

public struct ComposeNetwork: Equatable, Sendable {
    public var internalOnly: Bool

    public init(internalOnly: Bool = false) {
        self.internalOnly = internalOnly
    }
}

public enum DependsCondition: String, Equatable, Sendable {
    case serviceStarted = "service_started"
    case serviceHealthy = "service_healthy"
    case serviceCompletedSuccessfully = "service_completed_successfully"
}

public enum RestartPolicy: String, Equatable, Sendable {
    case no
    case always
    case unlessStopped = "unless-stopped"
    case onFailure = "on-failure"
}

public struct Healthcheck: Equatable, Sendable {
    public var test: [String]
    public var intervalSeconds: Int?
    public var timeoutSeconds: Int?
    public var retries: Int?
    public var startPeriodSeconds: Int?

    public init(
        test: [String],
        intervalSeconds: Int? = nil,
        timeoutSeconds: Int? = nil,
        retries: Int? = nil,
        startPeriodSeconds: Int? = nil
    ) {
        self.test = test
        self.intervalSeconds = intervalSeconds
        self.timeoutSeconds = timeoutSeconds
        self.retries = retries
        self.startPeriodSeconds = startPeriodSeconds
    }
}

public struct VolumeMount: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case named(String)
        case bind(String)
    }

    public var kind: Kind
    public var containerPath: String
    public var readOnly: Bool

    public init(kind: Kind, containerPath: String, readOnly: Bool = false) {
        self.kind = kind
        self.containerPath = containerPath
        self.readOnly = readOnly
    }
}

/// A key from the compose file that the app will not apply.
public struct UnsupportedKey: Equatable, Sendable {
    public var service: String?
    public var key: String

    public init(service: String? = nil, key: String) {
        self.service = service
        self.key = key
    }
}

public struct ComposeLoadResult: Equatable, Sendable {
    public var file: ComposeFile
    public var unsupported: [UnsupportedKey]

    public init(file: ComposeFile, unsupported: [UnsupportedKey]) {
        self.file = file
        self.unsupported = unsupported
    }
}

public enum ComposeError: Error, Equatable, CustomStringConvertible, LocalizedMessageError {
    case emptyFile
    case notAMapping
    case missingServices
    case serviceNotAMapping(String)
    case invalidPort(String, service: String)
    case invalidVolume(String, service: String)
    case interpolation(String)

    /// Текст для человека: ключ и аргументы, слова выбирает приложение.
    public var message: LocalizedMessage {
        switch self {
        case .emptyFile:
            return .text("compose.error.empty")
        case .notAMapping:
            return .text("compose.error.not.a.mapping")
        case .missingServices:
            return .text("compose.error.no.services")
        case .serviceNotAMapping(let name):
            return LocalizedMessage("compose.error.service.not.a.mapping", .text(name))
        case .invalidPort(let value, let service):
            return LocalizedMessage("compose.error.port", .text(value), .text(service))
        case .invalidVolume(let value, let service):
            // ui-ok: импорт compose — слово из файла, человек ждёт docker-термин
            return LocalizedMessage("compose.error.volume", .text(value), .text(service))
        case .interpolation(let message):
            return LocalizedMessage("compose.error.interpolation", .text(message))
        }
    }

    /// Машинная запись для журнала и отладки.
    public var description: String { message.logText }
}
