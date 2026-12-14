// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// A published port, in the shape compose and the Docker API use.
public struct PortMapping: Equatable, Sendable, Hashable {
    public enum Proto: String, Equatable, Sendable, Hashable {
        case tcp
        case udp
    }

    /// Address to bind on the host side. `nil` means "all interfaces".
    public var hostIP: String?
    public var hostPort: Int
    public var containerPort: Int
    public var proto: Proto

    public init(hostIP: String? = nil, hostPort: Int, containerPort: Int, proto: Proto = .tcp) {
        self.hostIP = hostIP
        self.hostPort = hostPort
        self.containerPort = containerPort
        self.proto = proto
    }

    /// Parses `"8080:80"`, `"80"`, `"127.0.0.1:8080:80"`, `"8080:80/udp"`.
    ///
    /// Ranges (`"8000-8010:80"`) are not supported on purpose: they are rare in
    /// the catalog and ambiguous to publish on a phone. Callers get a clear error
    /// instead of a silently dropped port.
    public static func parse(_ raw: String) throws -> PortMapping {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw PortMappingError.empty }

        var body = trimmed
        var proto: Proto = .tcp
        if let slash = body.lastIndex(of: "/") {
            let suffix = String(body[body.index(after: slash)...]).lowercased()
            guard let parsed = Proto(rawValue: suffix) else {
                throw PortMappingError.badProtocol(suffix, in: raw)
            }
            proto = parsed
            body = String(body[..<slash])
        }

        let parts = body.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        switch parts.count {
        case 1:
            let container = try portNumber(parts[0], in: raw)
            return PortMapping(hostIP: nil, hostPort: container, containerPort: container, proto: proto)
        case 2:
            let host = try portNumber(parts[0], in: raw)
            let container = try portNumber(parts[1], in: raw)
            return PortMapping(hostIP: nil, hostPort: host, containerPort: container, proto: proto)
        case 3:
            let ip = parts[0]
            let host = try portNumber(parts[1], in: raw)
            let container = try portNumber(parts[2], in: raw)
            return PortMapping(hostIP: ip.isEmpty ? nil : ip, hostPort: host, containerPort: container, proto: proto)
        default:
            throw PortMappingError.malformed(raw)
        }
    }

    private static func portNumber(_ value: String, in raw: String) throws -> Int {
        if value.contains("-") { throw PortMappingError.rangesNotSupported(raw) }
        guard let port = Int(value), (1...65535).contains(port) else {
            throw PortMappingError.malformed(raw)
        }
        return port
    }

    public var description: String {
        let ip = hostIP.map { "\($0):" } ?? ""
        let protoSuffix = proto == .tcp ? "" : "/udp"
        return "\(ip)\(hostPort):\(containerPort)\(protoSuffix)"
    }
}

public enum PortMappingError: Error, Equatable, CustomStringConvertible, LocalizedMessageError {
    case empty
    case malformed(String)
    case badProtocol(String, in: String)
    case rangesNotSupported(String)

    /// Причина словами: ключ и аргументы, слова выбирает приложение.
    public var message: LocalizedMessage {
        switch self {
        case .empty:
            return .text("port.empty")
        case .malformed(let raw):
            return LocalizedMessage("port.malformed", .text(raw))
        case .badProtocol(let proto, let raw):
            return LocalizedMessage("port.protocol.unknown", .text(proto), .text(raw))
        case .rangesNotSupported(let raw):
            return LocalizedMessage("port.ranges.unsupported", .text(raw))
        }
    }

    /// Машинная запись для журнала и отладки.
    public var description: String { message.logText }
}

/// Finds two services that want the same host port.
public struct PortConflict: Equatable, Sendable {
    public var port: PortMapping
    public var firstService: String
    public var secondService: String
}

public enum PortConflictDetector {
    public static func find(in services: [String: ComposeService]) -> [PortConflict] {
        var seen: [String: (service: String, port: PortMapping)] = [:]
        var conflicts: [PortConflict] = []
        for name in services.keys.sorted() {
            guard let service = services[name] else { continue }
            for port in service.ports {
                let key = "\(port.hostIP ?? "*"):\(port.hostPort)/\(port.proto.rawValue)"
                if let existing = seen[key] {
                    conflicts.append(PortConflict(port: port, firstService: existing.service, secondService: name))
                } else {
                    seen[key] = (name, port)
                }
            }
        }
        return conflicts
    }
}
