// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Проброс устройства в контейнер (`--device`). Доступны только устройства
/// гостевого Linux (`/dev/...`); произвольные узлы вне гостя не пробрасываются.
public struct ContainerDevice: Codable, Equatable, Hashable, Sendable {
    public var hostPath: String
    public var containerPath: String?
    public var permissions: String

    public init(hostPath: String, containerPath: String? = nil, permissions: String = "rwm") {
        self.hostPath = hostPath
        self.containerPath = containerPath
        self.permissions = permissions
    }

    public var resolvedContainerPath: String {
        if let containerPath, !containerPath.isEmpty { return containerPath }
        return hostPath
    }
}

/// Лимит ресурса процесса (`--ulimit name=soft:hard`).
public struct ContainerUlimit: Codable, Equatable, Hashable, Sendable {
    public var name: String
    public var soft: Int
    public var hard: Int

    public init(name: String, soft: Int, hard: Int) {
        self.name = name
        self.soft = soft
        self.hard = hard
    }
}

/// Проверка состояния контейнера (`HEALTHCHECK`). Время — в секундах, как в
/// форме; в Docker API/агенте уходят наносекунды (`Interval`, `Timeout`,
/// `StartPeriod`).
public struct ContainerHealthcheck: Codable, Equatable, Hashable, Sendable {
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

    public var isDisabled: Bool {
        test.first?.uppercased() == "NONE"
    }
}

/// Проверка параметров запуска контейнера (`docker run`). Единые правила для
/// создания и редактирования: движок и агент отклоняют недопустимые значения,
/// а не игнорируют их.
public enum ContainerRunRules {
    public static let knownCapabilities: Set<String> = [
        "CHOWN", "DAC_OVERRIDE", "DAC_READ_SEARCH", "FOWNER", "FSETID", "KILL",
        "SETGID", "SETUID", "SETPCAP", "LINUX_IMMUTABLE", "NET_BIND_SERVICE",
        "NET_BROADCAST", "NET_ADMIN", "NET_RAW", "IPC_LOCK", "IPC_OWNER",
        "SYS_MODULE", "SYS_RAWIO", "SYS_CHROOT", "SYS_PTRACE", "SYS_PACCT",
        "SYS_ADMIN", "SYS_BOOT", "SYS_NICE", "SYS_RESOURCE", "SYS_TIME",
        "SYS_TTY_CONFIG", "MKNOD", "LEASE", "AUDIT_WRITE", "AUDIT_CONTROL",
        "SETFCAP", "MAC_OVERRIDE", "MAC_ADMIN", "SYSLOG", "WAKE_ALARM",
        "BLOCK_SUSPEND", "AUDIT_READ", "PERFMON", "BPF", "CHECKPOINT_RESTORE",
    ]

    public static let knownUlimitNames: Set<String> = [
        "as", "core", "cpu", "data", "fsize", "locks", "memlock", "msgqueue",
        "nice", "nofile", "nproc", "rss", "rtprio", "sigpending", "stack",
    ]

    public static let knownSignals: Set<String> = [
        "HUP", "INT", "QUIT", "ILL", "TRAP", "ABRT", "BUS", "FPE", "KILL",
        "USR1", "SEGV", "USR2", "PIPE", "ALRM", "TERM", "STKFLT", "CHLD",
        "CONT", "STOP", "TSTP", "TTIN", "TTOU", "URG", "XCPU", "XFSZ",
        "VTALRM", "PROF", "WINCH", "IO", "PWR", "SYS",
    ]

    public static func validationError(
        entrypoint: [String]?,
        hostname: String?,
        workingDir: String?,
        extraHosts: [String],
        dns: [String],
        dnsSearch: [String],
        dnsOptions: [String],
        capAdd: [String],
        capDrop: [String],
        devices: [ContainerDevice],
        pidsLimit: Int?,
        ulimits: [ContainerUlimit],
        memoryLimitMB: Int?,
        memorySwapMB: Int?,
        cpuShares: Int?,
        stopSignal: String?,
        stopTimeout: Int?,
        healthcheck: ContainerHealthcheck?,
        ipcMode: String? = nil,
        pidMode: String? = nil,
        networkMode: String? = nil,
        groupID: String? = nil
    ) -> String? {
        let flagErrors = unsupportedFlagErrors(
            ipcMode: ipcMode,
            pidMode: pidMode,
            networkMode: networkMode,
            groupID: groupID
        )
        if let first = flagErrors.first { return first }
        if let entrypoint {
            if let first = entrypoint.first, !entrypoint.isEmpty, first.isEmpty {
                return "команда запуска (entrypoint) не должна начинаться с пустого аргумента"
            }
            for part in entrypoint where part.contains("\0") || part.contains("\n") || part.contains("\r") {
                return "команда запуска (entrypoint) содержит перевод строки"
            }
        }
        if let hostname {
            let clean = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty || !validHostname(clean) {
                return "имя хоста должно состоять из латинских букв, цифр, «-» и «.» (до 253 символов)"
            }
        }
        if let workingDir {
            let clean = workingDir.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty || !clean.hasPrefix("/") || clean.contains("\0")
                || clean.contains("\n") || clean.contains("\r") {
                return "рабочий каталог должен быть абсолютным путём (начинаться с «/»)"
            }
        }
        if extraHosts.count > 64 {
            return "дополнительных хостов (extra hosts) должно быть не больше 64"
        }
        for raw in extraHosts {
            let item = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = item.firstIndex(of: ":"), colon > item.startIndex else {
                return "неверный формат «имя:адрес»: «\(raw)»"
            }
            let host = String(item[..<colon])
            let address = String(item[item.index(after: colon)...])
            if !validHostName(host) || address.isEmpty || !isIPAddress(address) {
                return "неверный формат «имя:адрес»: «\(raw)»"
            }
        }
        if dns.count > 8 {
            return "DNS-серверов должно быть не больше 8"
        }
        for raw in dns where !isIPAddress(raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return "DNS-сервер должен быть IP-адресом: «\(raw)»"
        }
        if dnsSearch.count > 8 {
            return "доменов поиска DNS должно быть не больше 8"
        }
        for raw in dnsSearch {
            let item = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if item.isEmpty || item.count > 253 || !validDomain(item) {
                return "недопустимый домен поиска DNS: «\(raw)»"
            }
        }
        if dnsOptions.count > 16 {
            return "опций DNS должно быть не больше 16"
        }
        for raw in dnsOptions {
            let item = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if item.isEmpty || item.count > 64 || !validOption(item) {
                return "недопустимая опция DNS: «\(raw)»"
            }
        }
        for (label, values) in [("capAdd", capAdd), ("capDrop", capDrop)] {
            if values.count > 64 {
                return "capabilities (\(label)) должно быть не больше 64"
            }
            for raw in values {
                guard let name = normalizedCapability(raw) else {
                    return "неизвестная capability «\(raw)»"
                }
                if name != "ALL" && !knownCapabilities.contains(name) {
                    return "неизвестная capability «\(raw)»"
                }
            }
        }
        if devices.count > 64 {
            return "устройств должно быть не больше 64"
        }
        var seenDevices = Set<String>()
        for device in devices {
            let host = device.hostPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !host.hasPrefix("/dev/") || host.contains("..") || host.contains(where: { $0.isWhitespace }) {
                return "устройство должно быть путём в /dev: «\(device.hostPath)»"
            }
            if let target = device.containerPath {
                let cleanTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanTarget.hasPrefix("/") || cleanTarget.contains("..")
                    || cleanTarget.contains(where: { $0.isWhitespace }) {
                    return "путь устройства в контейнере должен быть абсолютным: «\(target)»"
                }
            }
            let permissions = device.permissions.lowercased()
            if permissions.isEmpty || permissions.contains(where: { !"rwm".contains($0) }) {
                return "права устройства — сочетание r, w, m (например rwm)"
            }
            if !seenDevices.insert(host).inserted {
                return "устройство \(host) указано дважды"
            }
        }
        if let pidsLimit, pidsLimit < 1 || pidsLimit > 4_194_304 {
            return "лимит процессов (pids limit) должен быть от 1 до 4194304"
        }
        if ulimits.count > 32 {
            return "лимитов ресурсов (ulimits) должно быть не больше 32"
        }
        var seenUlimits = Set<String>()
        for limit in ulimits {
            let name = limit.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !knownUlimitNames.contains(name) {
                return "неизвестный лимит ресурсов «\(limit.name)»"
            }
            if limit.soft < 0 || limit.hard < 0 {
                return "лимит \(name): значения не могут быть отрицательными"
            }
            if limit.soft > limit.hard {
                return "лимит \(name): мягкий предел больше жёсткого"
            }
            if !seenUlimits.insert(name).inserted {
                return "лимит \(name) указан дважды"
            }
        }
        if let memorySwapMB {
            guard let memoryLimitMB else {
                return "лимит swap задаётся вместе с лимитом памяти"
            }
            if memorySwapMB != -1 {
                if memorySwapMB < 1 || memorySwapMB > 65_536 {
                    return "лимит swap должен быть от 1 до 65536 МБ или -1 (без ограничения)"
                }
                if memorySwapMB < memoryLimitMB {
                    return "лимит swap не может быть меньше лимита памяти (\(memoryLimitMB) МБ)"
                }
            }
        }
        if let cpuShares, cpuShares < 2 || cpuShares > 262_144 {
            return "вес CPU (cpu shares) должен быть от 2 до 262144"
        }
        if let stopSignal {
            let clean = stopSignal.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && normalizedSignal(clean) == nil {
                return "неизвестный сигнал остановки «\(stopSignal)»"
            }
        }
        if let stopTimeout, stopTimeout < 0 || stopTimeout > 300 {
            return "таймаут остановки должен быть от 0 до 300 секунд"
        }
        if let healthcheck {
            if healthcheck.test.isEmpty {
                return "проверка состояния (healthcheck): укажите команду CMD/CMD-SHELL или NONE"
            }
            let mode = healthcheck.test[0].uppercased()
            if mode == "NONE" {
                if healthcheck.test.count != 1 {
                    return "healthcheck NONE не принимает аргументов"
                }
            } else if mode == "CMD" {
                if healthcheck.test.count < 2 || healthcheck.test[1].isEmpty {
                    return "healthcheck CMD: укажите команду"
                }
            } else if mode == "CMD-SHELL" {
                if healthcheck.test.count != 2 || healthcheck.test[1].isEmpty {
                    return "healthcheck CMD-SHELL: укажите одну команду оболочки"
                }
            } else {
                return "healthcheck: первым элементом должно быть CMD, CMD-SHELL или NONE"
            }
            if let interval = healthcheck.intervalSeconds, interval < 1 || interval > 86_400 {
                return "healthcheck: интервал должен быть от 1 до 86400 секунд"
            }
            if let timeout = healthcheck.timeoutSeconds, timeout < 1 || timeout > 86_400 {
                return "healthcheck: таймаут должен быть от 1 до 86400 секунд"
            }
            if let retries = healthcheck.retries, retries < 1 || retries > 100 {
                return "healthcheck: число попыток должно быть от 1 до 100"
            }
            if let start = healthcheck.startPeriodSeconds, start < 0 || start > 86_400 {
                return "healthcheck: начальный период должен быть от 0 до 86400 секунд"
            }
        }
        return nil
    }

    public static func normalizedCapability(_ raw: String) -> String? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if name.isEmpty || name.contains(where: { !($0.isLetter || $0.isNumber || $0 == "_") }) {
            return nil
        }
        if name == "ALL" { return "ALL" }
        if name.hasPrefix("CAP_") { name = String(name.dropFirst(4)) }
        guard !name.isEmpty else { return nil }
        return name
    }

    public static func normalizedSignal(_ raw: String) -> String? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if clean.isEmpty { return nil }
        if clean.allSatisfy(\.isNumber) {
            guard let number = Int(clean), number >= 1, number <= 64 else { return nil }
            return String(number)
        }
        let name = clean.hasPrefix("SIG") ? String(clean.dropFirst(3)) : clean
        guard !name.isEmpty, knownSignals.contains(name) else { return nil }
        return "SIG" + name
    }

    public static func validHostname(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 253 else { return false }
        for label in value.split(separator: ".", omittingEmptySubsequences: false) {
            if label.isEmpty || label.count > 63 { return false }
            if label.first == "-" || label.last == "-" { return false }
            for ch in label where !(ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-")) {
                return false
            }
        }
        return true
    }

    public static func validHostName(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 253 else { return false }
        for ch in value where !(ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "-" || ch == "_")) {
            return false
        }
        return true
    }

    public static func validDomain(_ value: String) -> Bool {
        var trimmed = value
        if trimmed.hasSuffix(".") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return false }
        for label in trimmed.split(separator: ".", omittingEmptySubsequences: false) {
            if label.isEmpty || label.count > 63 { return false }
            if label.first == "-" || label.last == "-" { return false }
            for ch in label where !(ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-")) {
                return false
            }
        }
        return true
    }

    private static func validOption(_ value: String) -> Bool {
        for ch in value where !(ch.isASCII && (ch.isLetter || ch.isNumber || "_:-.".contains(ch))) {
            return false
        }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        return !parts.isEmpty && !parts[0].isEmpty && parts.count <= 2 && !(parts.count == 2 && parts[1].isEmpty)
    }

    /// Список флагов `docker run`, невозможных на iOS: `--ipc=host`,
    /// `--pid=host`, `--network=host` вне группы (и иные режимы, кроме
    /// private/bridge/сети группы). Возвращает все причины разом, чтобы форма
    /// отклонила разбор, а не показывала подпись.
    public static func unsupportedFlagErrors(
        ipcMode: String? = nil,
        pidMode: String? = nil,
        networkMode: String? = nil,
        groupID: String? = nil
    ) -> [String] {
        var errors: [String] = []
        let ipc = ipcMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !ipc.isEmpty && ipc != "private" {
            if ipc == "host" {
                errors.append("флаг --ipc=host недоступен на iOS")
            } else {
                errors.append("недопустимый режим --ipc=\(ipcMode ?? ""): доступен только private")
            }
        }
        let pid = pidMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !pid.isEmpty && pid != "private" {
            if pid == "host" {
                errors.append("флаг --pid=host недоступен на iOS")
            } else {
                errors.append("недопустимый режим --pid=\(pidMode ?? ""): доступен только private")
            }
        }
        let network = networkMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let group = groupID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !network.isEmpty && network != "default" && network != "bridge" && !( !group.isEmpty && network == group ) {
            if network == "host" {
                if !group.isEmpty {
                    errors.append("флаг --network=host недоступен контейнеру группы \(groupID ?? ""): используется сеть группы")
                } else {
                    errors.append("флаг --network=host недоступен вне группы: укажите сеть группы")
                }
            } else {
                errors.append("сеть «\(networkMode ?? "")» недоступна: контейнер работает в сети своей группы или bridge")
            }
        }
        return errors
    }

    /// Проверка списка `--expose`: порты контейнера без публикации на телефоне.
    public static func exposeValidationError(_ ports: [PortMapping]) -> String? {
        if ports.count > 64 {
            return "портов expose должно быть не больше 64"
        }
        var seen = Set<String>()
        for port in ports {
            if port.hostPort != nil {
                return "expose не публикует порт на телефоне: укажите только порт контейнера"
            }
            if port.containerPort < 1 || port.containerPort > 65_535 {
                return "порт expose должен быть от 1 до 65535"
            }
            let proto = port.protocol.lowercased()
            if proto != "tcp" && proto != "udp" {
                return "протокол expose должен быть tcp или udp"
            }
            if !seen.insert("\(port.containerPort)/\(proto)").inserted {
                return "порт expose \(port.containerPort)/\(proto) указан дважды"
            }
        }
        return nil
    }

    public static func isIPAddress(_ value: String) -> Bool {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        if text.contains(":") {
            // IPv6: допустимы hex-цифры, двоеточия и встроенный IPv4 после «.»
            let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF:.")
            return text.rangeOfCharacter(from: allowed.inverted) == nil && text.contains(":")
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isNumber), let number = Int(part),
                  number >= 0, number <= 255 else { return false }
        }
        return true
    }
}
