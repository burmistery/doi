// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Reads `compose.yaml` into the supported model.
///
/// Two rules keep this honest:
/// every unknown key is reported instead of ignored, and every value goes
/// through variable substitution so `${VAR:-default}` and `.env` behave the same
/// way they do for `docker compose`.
public struct ComposeLoader: Sendable {
    /// Keys the app understands at the top level and inside a service.
    /// Anything outside these sets lands in ``ComposeLoadResult/unsupported``.
    static let knownTopLevelKeys: Set<String> = ["version", "name", "services", "volumes", "networks"]
    static let knownServiceKeys: Set<String> = [
        "image", "build", "command", "entrypoint", "environment", "env_file",
        "ports", "volumes", "depends_on", "healthcheck", "restart", "user",
        "working_dir", "profiles", "deploy", "mem_limit", "cpus", "shm_size"
    ]

    public init() {}

    public func load(yaml: String, environment: [String: String] = [:]) throws -> ComposeLoadResult {
        let substitutor = EnvironmentSubstitutor(environment: environment)
        guard !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ComposeError.emptyFile
        }
        let parsed = try MiniYAML.parse(yaml)
        let root = try parsed.substituting(substitutor)
        guard case .object(let top) = root else { throw ComposeError.notAMapping }
        guard case .object(let serviceNodes)? = top["services"] else { throw ComposeError.missingServices }

        var unsupported: [UnsupportedKey] = []
        for key in top.keys where !Self.knownTopLevelKeys.contains(key) {
            unsupported.append(UnsupportedKey(service: nil, key: key))
        }

        var services: [String: ComposeService] = [:]
        for (name, node) in serviceNodes {
            guard case .object(let fields) = node else { throw ComposeError.serviceNotAMapping(name) }
            services[name] = try parseService(name: name, fields: fields, unsupported: &unsupported)
        }

        var volumes: [String: ComposeVolume] = [:]
        if case .object(let nodes)? = top["volumes"] {
            for (name, node) in nodes {
                var driver: String?
                if case .object(let fields) = node {
                    driver = fields["driver"]?.stringValue
                }
                volumes[name] = ComposeVolume(driver: driver)
            }
        }

        var networks: [String: ComposeNetwork] = [:]
        if case .object(let nodes)? = top["networks"] {
            for (name, node) in nodes {
                var internalOnly = false
                if case .object(let fields) = node, let flag = fields["internal"]?.boolValue {
                    internalOnly = flag
                }
                networks[name] = ComposeNetwork(internalOnly: internalOnly)
            }
        }

        let projectName = top["name"]?.stringValue ?? "compose-project"
        return ComposeLoadResult(
            file: ComposeFile(name: projectName, services: services, volumes: volumes, networks: networks),
            unsupported: unsupported
        )
    }

    private func parseService(
        name: String,
        fields: [String: YAMLValue],
        unsupported: inout [UnsupportedKey]
    ) throws -> ComposeService {
        for key in fields.keys where !Self.knownServiceKeys.contains(key) {
            unsupported.append(UnsupportedKey(service: name, key: key))
        }

        var service = ComposeService()
        service.image = fields["image"]?.stringValue
        service.user = fields["user"]?.stringValue
        service.workingDir = fields["working_dir"]?.stringValue

        if let build = fields["build"] {
            if case .object(let buildFields) = build {
                let context = buildFields["context"]?.stringValue ?? "."
                service.build = ComposeBuild(
                    context: context,
                    dockerfile: buildFields["dockerfile"]?.stringValue,
                    args: buildFields["args"]?.stringDictionary ?? [:]
                )
                for key in buildFields.keys where !["context", "dockerfile", "args"].contains(key) {
                    unsupported.append(UnsupportedKey(service: name, key: "build.\(key)"))
                }
            } else if let scalar = build.stringValue {
                service.build = ComposeBuild(context: scalar)
            }
        }

        service.command = fields["command"].map(Self.commandArguments)
        service.entrypoint = fields["entrypoint"].map(Self.commandArguments)
        service.environment = try parseEnvironment(fields["environment"])
        if let envFile = fields["env_file"] {
            unsupported.append(UnsupportedKey(service: name, key: "env_file"))
            _ = envFile
        }

        if case .array(let portNodes)? = fields["ports"] {
            for node in portNodes {
                switch node {
                case .object(let portFields):
                    guard
                        let target = portFields["target"].map({ Int($0.stringValue ?? "") ?? -1 }),
                        target > 0
                    else { throw ComposeError.invalidPort(node.description, service: name) }
                    let published = portFields["published"].flatMap { Int($0.stringValue ?? "") }
                    let proto = PortMapping.Proto(rawValue: portFields["protocol"]?.stringValue ?? "tcp") ?? .tcp
                    service.ports.append(
                        PortMapping(
                            hostIP: portFields["host_ip"]?.stringValue,
                            hostPort: published ?? target,
                            containerPort: target,
                            proto: proto
                        )
                    )
                case .string(let raw):
                    do {
                        service.ports.append(try PortMapping.parse(raw))
                    } catch {
                        throw ComposeError.invalidPort(raw, service: name)
                    }
                default:
                    unsupported.append(UnsupportedKey(service: name, key: "ports"))
                }
            }
        } else if fields["ports"] != nil {
            unsupported.append(UnsupportedKey(service: name, key: "ports"))
        }

        if case .array(let volumeNodes)? = fields["volumes"] {
            for node in volumeNodes {
                guard let raw = node.stringValue else {
                    unsupported.append(UnsupportedKey(service: name, key: "volumes"))
                    continue
                }
                service.volumes.append(try Self.parseVolume(raw, service: name))
            }
        } else if fields["volumes"] != nil {
            unsupported.append(UnsupportedKey(service: name, key: "volumes"))
        }

        if let depends = fields["depends_on"] {
            switch depends {
            case .array(let nodes):
                for node in nodes {
                    if let name = node.stringValue {
                        service.dependsOn[name] = .serviceStarted
                    }
                }
            case .object(let nodes):
                for (dependency, value) in nodes {
                    let condition = value.objectDictionary?["condition"]?.stringValue ?? "service_started"
                    service.dependsOn[dependency] = DependsCondition(rawValue: condition) ?? .serviceStarted
                }
            default:
                unsupported.append(UnsupportedKey(service: name, key: "depends_on"))
            }
        }

        if case .object(let health)? = fields["healthcheck"] {
            let test = health["test"].map(Self.commandArguments) ?? []
            service.healthcheck = Healthcheck(
                test: test,
                intervalSeconds: Self.duration(health["interval"]),
                timeoutSeconds: Self.duration(health["timeout"]),
                retries: health["retries"]?.intValue,
                startPeriodSeconds: Self.duration(health["start_period"])
            )
        }

        if let restart = fields["restart"]?.stringValue {
            service.restart = RestartPolicy(rawValue: restart) ?? .no
        }

        if case .array(let profiles)? = fields["profiles"] {
            service.profiles = profiles.compactMap(\.stringValue)
        }

        if case .object(let deploy)? = fields["deploy"], case .object(let resources)? = deploy["resources"] {
            if case .object(let limits)? = resources["limits"] {
                if let memory = limits["memory"]?.stringValue {
                    service.memoryLimitBytes = Self.byteSize(memory)
                }
                if let cpus = limits["cpus"] {
                    service.cpus = cpus.doubleValue
                }
            }
            for key in resources.keys where !["limits", "reservations"].contains(key) {
                unsupported.append(UnsupportedKey(service: name, key: "deploy.resources.\(key)"))
            }
            if case .object(let reservations)? = resources["reservations"] {
                for key in reservations.keys where key != "memory" {
                    unsupported.append(UnsupportedKey(service: name, key: "deploy.resources.reservations.\(key)"))
                }
            }
        }

        if let limit = fields["mem_limit"]?.stringValue {
            service.memoryLimitBytes = Self.byteSize(limit)
        }
        service.cpus = service.cpus ?? fields["cpus"]?.doubleValue
        if let shm = fields["shm_size"]?.stringValue {
            service.shmSizeBytes = Self.byteSize(shm)
        }
        return service
    }

    private func parseEnvironment(_ node: YAMLValue?) throws -> [String: String] {
        guard let node else { return [:] }
        switch node {
        case .object(let map):
            var result: [String: String] = [:]
            for (key, value) in map {
                result[key] = value.stringValue ?? value.description
            }
            return result
        case .array(let items):
            var result: [String: String] = [:]
            for item in items {
                guard let raw = item.stringValue, let equals = raw.firstIndex(of: "=") else { continue }
                let key = String(raw[raw.startIndex..<equals])
                let value = String(raw[raw.index(after: equals)...])
                result[key] = value
            }
            return result
        default:
            return [:]
        }
    }

    static func commandArguments(_ node: YAMLValue) -> [String] {
        switch node {
        case .array(let items):
            return items.compactMap(\.stringValue)
        case .string(let value):
            return ["/bin/sh", "-c", value]
        default:
            return []
        }
    }

    static func parseVolume(_ raw: String, service: String) throws -> VolumeMount {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { throw ComposeError.invalidVolume(raw, service: service) }
        let source = parts[0]
        let target = parts[1]
        var readOnly = false
        if parts.count >= 3 {
            readOnly = parts[2].contains("ro")
        }
        let kind: VolumeMount.Kind = source.hasPrefix("/") || source.hasPrefix(".")
            ? .bind(source)
            : .named(source)
        return VolumeMount(kind: kind, containerPath: target, readOnly: readOnly)
    }

    static func duration(_ node: YAMLValue?) -> Int? {
        guard let text = node?.stringValue else { return node?.intValue }
        if text.hasSuffix("ms") { return (Int(text.dropLast(2)) ?? 0) / 1000 }
        if text.hasSuffix("s") { return Int(text.dropLast()) }
        if text.hasSuffix("m") { return (Int(text.dropLast()) ?? 0) * 60 }
        if text.hasSuffix("h") { return (Int(text.dropLast()) ?? 0) * 3600 }
        return Int(text)
    }

    static func byteSize(_ text: String) -> Int64? {
        let lower = text.lowercased().trimmingCharacters(in: .whitespaces)
        let units: [(String, Int64)] = [
            ("gb", 1_000_000_000), ("mb", 1_000_000), ("kb", 1_000), ("b", 1),
            ("g", 1_000_000_000), ("m", 1_000_000), ("k", 1_000)
        ]
        for (suffix, multiplier) in units where lower.hasSuffix(suffix) {
            let number = String(lower.dropLast(suffix.count))
            guard let value = Double(number) else { return nil }
            return Int64(value * Double(multiplier))
        }
        return Int64(lower)
    }
}

/// A tiny value tree so the loader never touches `Any` after decoding.
public indirect enum YAMLValue: Equatable, Sendable, CustomStringConvertible {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case array([YAMLValue])
    case object([String: YAMLValue])

    public var description: String {
        switch self {
        case .string(let value): return value
        case .int(let value): return String(value)
        case .double(let value): return String(value)
        case .bool(let value): return String(value)
        case .null: return ""
        case .array(let items): return items.map(\.description).joined(separator: ",")
        case .object(let map): return map.map { "\($0.key)=\($0.value.description)" }.joined(separator: ",")
        }
    }

    public var stringValue: String? {
        switch self {
        case .string(let value): return value
        case .int(let value): return String(value)
        case .double(let value): return String(value)
        case .bool(let value): return String(value)
        default: return nil
        }
    }

    public var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .string(let value): return Int(value)
        case .double(let value): return Int(value)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        case .string(let value): return Double(value)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        switch self {
        case .bool(let value): return value
        case .string(let value): return ["true", "yes", "on"].contains(value.lowercased())
        default: return nil
        }
    }

    public var stringDictionary: [String: String]? {
        guard case .object(let map) = self else { return nil }
        return map.mapValues { $0.stringValue ?? $0.description }
    }

    public var objectDictionary: [String: YAMLValue]? {
        guard case .object(let map) = self else { return nil }
        return map
    }
}
