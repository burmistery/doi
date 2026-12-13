// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Параметры `docker run`, которых нет в обычной форме сервиса.
///
/// Отдельная модель, а не россыпь полей в ``CatalogService``: старые записи
/// `custom-services.json` про параметры не знают вовсе, и опциональное поле
/// читается как `nil` — список сервисов не теряется. Всё, чего человек не
/// задал, в тело `POST /containers/create` не попадает: движок получает ровно
/// то же, что получал до появления параметров.
///
/// Строки, а не разобранные значения: человек вводит «0.5» и «256m», а разбор
/// и ошибки — здесь, в ядре, чтобы это проверялось тестами на Linux без
/// сборки приложения.
public struct ContainerOptions: Codable, Equatable, Sendable {
    /// Проверка здоровья контейнера (`--health-*`).
    public struct Healthcheck: Codable, Equatable, Sendable {
        /// Команда проверки; выполняется оболочкой внутри контейнера.
        public var command: String?
        /// Как часто проверять: `30s`, `1m`.
        public var interval: String?
        /// Сколько ждать ответа одной проверки: `5s`.
        public var timeout: String?
        /// Сколько подряд неудач считать болезнью.
        public var retries: Int?

        public init(
            command: String? = nil,
            interval: String? = nil,
            timeout: String? = nil,
            retries: Int? = nil
        ) {
            self.command = command
            self.interval = interval
            self.timeout = timeout
            self.retries = retries
        }

        /// Ни одного поля не задано — проверки здоровья нет.
        public var isEmpty: Bool {
            let filled = [command, interval, timeout].contains { ContainerOptions.text($0) != nil }
            return !filled && retries == nil
        }
    }

    /// Параметр параметров: по одному на каждый пункт расширенного блока.
    ///
    /// Имя совпадает с флагом `docker run` без дефисов — по нему же строятся
    /// `docs/docker-params.md` и строка «задано: …» в карточке.
    public enum Key: String, CaseIterable, Sendable {
        case hostname
        case network
        case user
        case workdir
        case entrypoint
        case cmd
        case health
        case capAdd = "cap-add"
        case capDrop = "cap-drop"
        case privileged
        case securityOpt = "security-opt"
        case readOnlyRootfs = "read-only"
        case dns
        case dnsSearch = "dns-search"
        case dnsOptions = "dns-option"
        case extraHosts = "add-host"
        case initProcess = "init"
        case stopSignal = "stop-signal"
        case tmpfs
        case ulimits = "ulimit"
        case sysctls = "sysctl"
        case cpus
        case pidsLimit = "pids-limit"
        case shmSize = "shm-size"
        case restart
    }

    // MARK: - Корень тела запроса

    public var hostname: String?
    /// Режим сети: пусто — своя сеть `stead`, иначе `host` или `bridge`.
    public var network: String?
    public var user: String?
    public var workdir: String?
    public var entrypoint: String?
    public var cmd: String?
    public var health: Healthcheck?

    // MARK: - HostConfig

    public var capAdd: [String] = []
    public var capDrop: [String] = []
    public var privileged: Bool?
    public var securityOpt: [String] = []
    public var readOnlyRootfs: Bool?
    public var dns: [String] = []
    public var dnsSearch: [String] = []
    public var dnsOptions: [String] = []
    public var extraHosts: [String] = []
    public var initProcess: Bool?
    public var stopSignal: String?
    public var tmpfs: [String] = []
    public var ulimits: [String] = []
    public var sysctls: [String] = []

    // MARK: - Ресурсы

    public var cpus: String?
    public var pidsLimit: Int?
    public var shmSize: String?
    public var restart: String?

    public init(
        hostname: String? = nil,
        network: String? = nil,
        user: String? = nil,
        workdir: String? = nil,
        entrypoint: String? = nil,
        cmd: String? = nil,
        health: Healthcheck? = nil,
        capAdd: [String] = [],
        capDrop: [String] = [],
        privileged: Bool? = nil,
        securityOpt: [String] = [],
        readOnlyRootfs: Bool? = nil,
        dns: [String] = [],
        dnsSearch: [String] = [],
        dnsOptions: [String] = [],
        extraHosts: [String] = [],
        initProcess: Bool? = nil,
        stopSignal: String? = nil,
        tmpfs: [String] = [],
        ulimits: [String] = [],
        sysctls: [String] = [],
        cpus: String? = nil,
        pidsLimit: Int? = nil,
        shmSize: String? = nil,
        restart: String? = nil
    ) {
        self.hostname = hostname
        self.network = network
        self.user = user
        self.workdir = workdir
        self.entrypoint = entrypoint
        self.cmd = cmd
        self.health = health
        self.capAdd = capAdd
        self.capDrop = capDrop
        self.privileged = privileged
        self.securityOpt = securityOpt
        self.readOnlyRootfs = readOnlyRootfs
        self.dns = dns
        self.dnsSearch = dnsSearch
        self.dnsOptions = dnsOptions
        self.extraHosts = extraHosts
        self.initProcess = initProcess
        self.stopSignal = stopSignal
        self.tmpfs = tmpfs
        self.ulimits = ulimits
        self.sysctls = sysctls
        self.cpus = cpus
        self.pidsLimit = pidsLimit
        self.shmSize = shmSize
        self.restart = restart
    }

    // MARK: - Чтение и запись

    private enum CodingKeys: String, CodingKey {
        case hostname, user, workdir, entrypoint, cmd, health
        case network
        case capAdd, capDrop, privileged, securityOpt, readOnlyRootfs
        case dns, dnsSearch, dnsOptions, extraHosts, initProcess, stopSignal
        case tmpfs, ulimits, sysctls, cpus, pidsLimit, shmSize, restart
    }

    /// Пустые списки и `nil` в JSON не пишем: старый формат остаётся старым,
    /// а «не задано» и «задано пустым» — это одно и то же.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hostname = try container.decodeIfPresent(String.self, forKey: .hostname)
        network = try container.decodeIfPresent(String.self, forKey: .network)
        user = try container.decodeIfPresent(String.self, forKey: .user)
        workdir = try container.decodeIfPresent(String.self, forKey: .workdir)
        entrypoint = try container.decodeIfPresent(String.self, forKey: .entrypoint)
        cmd = try container.decodeIfPresent(String.self, forKey: .cmd)
        health = try container.decodeIfPresent(Healthcheck.self, forKey: .health)
        capAdd = try container.decodeIfPresent([String].self, forKey: .capAdd) ?? []
        capDrop = try container.decodeIfPresent([String].self, forKey: .capDrop) ?? []
        privileged = try container.decodeIfPresent(Bool.self, forKey: .privileged)
        securityOpt = try container.decodeIfPresent([String].self, forKey: .securityOpt) ?? []
        readOnlyRootfs = try container.decodeIfPresent(Bool.self, forKey: .readOnlyRootfs)
        dns = try container.decodeIfPresent([String].self, forKey: .dns) ?? []
        dnsSearch = try container.decodeIfPresent([String].self, forKey: .dnsSearch) ?? []
        dnsOptions = try container.decodeIfPresent([String].self, forKey: .dnsOptions) ?? []
        extraHosts = try container.decodeIfPresent([String].self, forKey: .extraHosts) ?? []
        initProcess = try container.decodeIfPresent(Bool.self, forKey: .initProcess)
        stopSignal = try container.decodeIfPresent(String.self, forKey: .stopSignal)
        tmpfs = try container.decodeIfPresent([String].self, forKey: .tmpfs) ?? []
        ulimits = try container.decodeIfPresent([String].self, forKey: .ulimits) ?? []
        sysctls = try container.decodeIfPresent([String].self, forKey: .sysctls) ?? []
        cpus = try container.decodeIfPresent(String.self, forKey: .cpus)
        pidsLimit = try container.decodeIfPresent(Int.self, forKey: .pidsLimit)
        shmSize = try container.decodeIfPresent(String.self, forKey: .shmSize)
        restart = try container.decodeIfPresent(String.self, forKey: .restart)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(Self.text(hostname), forKey: .hostname)
        try container.encodeIfPresent(Self.text(network)?.lowercased(), forKey: .network)
        try container.encodeIfPresent(Self.text(user), forKey: .user)
        try container.encodeIfPresent(Self.text(workdir), forKey: .workdir)
        try container.encodeIfPresent(Self.text(entrypoint), forKey: .entrypoint)
        try container.encodeIfPresent(Self.text(cmd), forKey: .cmd)
        if let health, !health.isEmpty { try container.encode(health, forKey: .health) }
        try Self.encodeList(capAdd, into: &container, forKey: .capAdd)
        try Self.encodeList(capDrop, into: &container, forKey: .capDrop)
        try container.encodeIfPresent(privileged, forKey: .privileged)
        try Self.encodeList(securityOpt, into: &container, forKey: .securityOpt)
        try container.encodeIfPresent(readOnlyRootfs, forKey: .readOnlyRootfs)
        try Self.encodeList(dns, into: &container, forKey: .dns)
        try Self.encodeList(dnsSearch, into: &container, forKey: .dnsSearch)
        try Self.encodeList(dnsOptions, into: &container, forKey: .dnsOptions)
        try Self.encodeList(extraHosts, into: &container, forKey: .extraHosts)
        try container.encodeIfPresent(initProcess, forKey: .initProcess)
        try container.encodeIfPresent(Self.text(stopSignal), forKey: .stopSignal)
        try Self.encodeList(tmpfs, into: &container, forKey: .tmpfs)
        try Self.encodeList(ulimits, into: &container, forKey: .ulimits)
        try Self.encodeList(sysctls, into: &container, forKey: .sysctls)
        try container.encodeIfPresent(Self.text(cpus), forKey: .cpus)
        try container.encodeIfPresent(pidsLimit, forKey: .pidsLimit)
        try container.encodeIfPresent(Self.text(shmSize), forKey: .shmSize)
        try container.encodeIfPresent(Self.text(restart), forKey: .restart)
    }

    private static func encodeList(
        _ values: [String],
        into container: inout KeyedEncodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) throws {
        let cleaned = values.compactMap(text)
        guard !cleaned.isEmpty else { return }
        try container.encode(cleaned, forKey: key)
    }

    // MARK: - Что задано

    /// Ни одного параметра не задано — объект можно не хранить и не слать.
    public var isEmpty: Bool {
        Key.allCases.allSatisfy { !isSet($0) }
    }

    public func isSet(_ key: Key) -> Bool {
        switch key {
        case .hostname: return Self.text(hostname) != nil
        case .network: return Self.text(network) != nil
        case .user: return Self.text(user) != nil
        case .workdir: return Self.text(workdir) != nil
        case .entrypoint: return Self.text(entrypoint) != nil
        case .cmd: return Self.text(cmd) != nil
        case .health: return !(health?.isEmpty ?? true)
        case .capAdd: return !Self.cleaned(capAdd).isEmpty
        case .capDrop: return !Self.cleaned(capDrop).isEmpty
        case .privileged: return privileged == true
        case .securityOpt: return !Self.cleaned(securityOpt).isEmpty
        case .readOnlyRootfs: return readOnlyRootfs == true
        case .dns: return !Self.cleaned(dns).isEmpty
        case .dnsSearch: return !Self.cleaned(dnsSearch).isEmpty
        case .dnsOptions: return !Self.cleaned(dnsOptions).isEmpty
        case .extraHosts: return !Self.cleaned(extraHosts).isEmpty
        case .initProcess: return initProcess == true
        case .stopSignal: return Self.text(stopSignal) != nil
        case .tmpfs: return !Self.cleaned(tmpfs).isEmpty
        case .ulimits: return !Self.cleaned(ulimits).isEmpty
        case .sysctls: return !Self.cleaned(sysctls).isEmpty
        case .cpus: return Self.text(cpus) != nil
        case .pidsLimit: return pidsLimit != nil
        case .shmSize: return Self.text(shmSize) != nil
        case .restart: return Self.text(restart) != nil
        }
    }

    /// Убирает значение параметра.
    ///
    /// Нужно форме: пункт, который человек убрал из расширенного блока, не
    /// должен остаться в теле `POST /containers/create` невидимым.
    public mutating func clear(_ key: Key) {
        switch key {
        case .hostname: hostname = nil
        case .network: network = nil
        case .user: user = nil
        case .workdir: workdir = nil
        case .entrypoint: entrypoint = nil
        case .cmd: cmd = nil
        case .health: health = nil
        case .capAdd: capAdd = []
        case .capDrop: capDrop = []
        case .privileged: privileged = nil
        case .securityOpt: securityOpt = []
        case .readOnlyRootfs: readOnlyRootfs = nil
        case .dns: dns = []
        case .dnsSearch: dnsSearch = []
        case .dnsOptions: dnsOptions = []
        case .extraHosts: extraHosts = []
        case .initProcess: initProcess = nil
        case .stopSignal: stopSignal = nil
        case .tmpfs: tmpfs = []
        case .ulimits: ulimits = []
        case .sysctls: sysctls = []
        case .cpus: cpus = nil
        case .pidsLimit: pidsLimit = nil
        case .shmSize: shmSize = nil
        case .restart: restart = nil
        }
    }

    /// Заданные параметры в порядке каталога.
    public var assignedKeys: [Key] {
        Key.allCases.filter(isSet)
    }

    /// Короткая подпись значения — для строки «задано: …» в карточке.
    ///
    /// Не задано — `nil`. Значения показываем как есть, без сырых флагов и
    /// без служебных кавычек: «DNS 1.1.1.1», «cap-add NET_ADMIN».
    public func shortLabel(for key: Key) -> String? {
        guard isSet(key) else { return nil }
        switch key {
        case .hostname: return "хост \(Self.text(hostname) ?? "")"
        case .network: return "сеть \(Self.text(network) ?? "")"
        case .user: return "пользователь \(Self.text(user) ?? "")"
        case .workdir: return "рабочий каталог \(Self.text(workdir) ?? "")"
        case .entrypoint: return "точка входа \(Self.text(entrypoint) ?? "")"
        case .cmd: return "команда \(Self.text(cmd) ?? "")"
        case .health: return "проверка здоровья"
        case .capAdd: return "cap-add \(Self.cleaned(capAdd).joined(separator: ", "))"
        case .capDrop: return "cap-drop \(Self.cleaned(capDrop).joined(separator: ", "))"
        case .privileged: return "привилегированный режим"
        case .securityOpt: return "security-opt \(Self.cleaned(securityOpt).joined(separator: ", "))"
        case .readOnlyRootfs: return "корень только для чтения"
        case .dns: return "DNS \(Self.cleaned(dns).joined(separator: ", "))"
        case .dnsSearch: return "поиск DNS \(Self.cleaned(dnsSearch).joined(separator: ", "))"
        case .dnsOptions: return "параметры DNS \(Self.cleaned(dnsOptions).joined(separator: ", "))"
        case .extraHosts: return "hosts \(Self.cleaned(extraHosts).joined(separator: ", "))"
        case .initProcess: return "свой init"
        case .stopSignal: return "сигнал \(Self.text(stopSignal) ?? "")"
        case .tmpfs: return "tmpfs \(Self.cleaned(tmpfs).joined(separator: ", "))"
        case .ulimits: return "ulimit \(Self.cleaned(ulimits).joined(separator: ", "))"
        case .sysctls: return "sysctl \(Self.cleaned(sysctls).joined(separator: ", "))"
        case .cpus: return "\(Self.text(cpus) ?? "") CPU"
        case .pidsLimit: return "процессов \(pidsLimit ?? 0)"
        case .shmSize: return "shm \(Self.text(shmSize) ?? "")"
        case .restart: return "перезапуск \(Self.text(restart) ?? "")"
        }
    }

    // MARK: - Проверка

    /// Проверенное и приведённое к каноничному виду значение.
    ///
    /// Проверяем до обращения к демону: иначе кривое значение всплывало бы
    /// ответом Docker через полминуты и без имени параметра.
    public func validated() throws -> ContainerOptions {
        var result = self
        let catalog = ContainerParameterCatalog.self

        result.hostname = try Self.check(.hostname, hostname) { value in
            Self.isValidHostname(value)
                ? nil
                : "нужно имя хоста: латинские буквы, цифры, точка и дефис, до 63 символов"
        }
        result.network = try Self.check(.network, network) { value in
            // Общую сеть группы задаёт группа, а не строка параметра: здесь
            // только режимы, которые docker понимает как `--network`.
            switch ContainerNetworkPlan.Mode(rawValue: value.lowercased()) {
            case .host?, .bridge?: return nil
            default: return "нужно host или bridge; общую сеть включает группа"
            }
        }
        result.network = result.network?.lowercased()
        result.user = try Self.check(.user, user) { value in
            Self.isValidUser(value)
                ? nil
                : "нужен пользователь вида 1000 или www-data:www-data"
        }
        result.workdir = try Self.check(.workdir, workdir) { value in
            value.hasPrefix("/") ? nil : "нужен путь от корня, например /app"
        }
        result.entrypoint = try Self.check(.entrypoint, entrypoint) { value in
            value.contains(" ") || !value.isEmpty ? nil : "нужна команда"
        }
        result.cmd = try Self.check(.cmd, cmd) { value in
            value.isEmpty ? "нужна команда" : nil
        }
        result.health = try Self.checkHealth(health)

        result.capAdd = try Self.checkList(.capAdd, capAdd) { value in
            Self.isValidCapability(value) ? nil : "право пишется заглавными, например NET_ADMIN"
        }
        result.capDrop = try Self.checkList(.capDrop, capDrop) { value in
            Self.isValidCapability(value) ? nil : "право пишется заглавными, например SYS_ADMIN"
        }
        result.securityOpt = try Self.checkList(.securityOpt, securityOpt) { value in
            Self.isValidSecurityOpt(value)
                ? nil
                : "нужно no-new-privileges или ключ=значение, например seccomp=unconfined"
        }
        result.dns = try Self.checkList(.dns, dns) { value in
            Self.isIPAddress(value) ? nil : "нужен IP-адрес сервера имён, например 1.1.1.1"
        }
        result.dnsSearch = try Self.checkList(.dnsSearch, dnsSearch) { value in
            Self.isValidDNSName(value) ? nil : "нужен домен, например example.local"
        }
        result.dnsOptions = try Self.checkList(.dnsOptions, dnsOptions) { value in
            Self.isToken(value) ? nil : "нужно значение без пробелов, например ndots:2"
        }
        result.extraHosts = try Self.checkList(.extraHosts, extraHosts) { value in
            Self.parseExtraHost(value) != nil ? nil : "нужен вид имя:адрес, например db:192.168.1.10"
        }
        result.stopSignal = try Self.check(.stopSignal, stopSignal) { value in
            Self.isValidStopSignal(value) ? nil : "нужен сигнал, например SIGTERM или 15"
        }
        result.tmpfs = try Self.checkList(.tmpfs, tmpfs) { value in
            Self.parseTmpfs(value) != nil ? nil : "нужен путь от корня, можно с размером: /tmp:size=64m"
        }
        result.ulimits = try Self.checkList(.ulimits, ulimits) { value in
            Self.parseUlimit(value) != nil ? nil : "нужен вид имя=мягкий:жёсткий, например nofile=1024:2048"
        }
        result.sysctls = try Self.checkList(.sysctls, sysctls) { value in
            Self.parseSysctl(value) != nil ? nil : "нужен вид ключ=значение, например net.ipv4.ip_forward=1"
        }
        result.cpus = try Self.check(.cpus, cpus) { value in
            Self.nanoCPUs(value) == nil ? "нужно число больше нуля, например 0.5" : nil
        }
        if let pidsLimit {
            guard pidsLimit > 0 else {
                throw ContainerOptionError.badValue(
                    option: catalog.title(for: .pidsLimit),
                    value: String(pidsLimit),
                    reason: "нужно целое число больше нуля"
                )
            }
        }
        result.shmSize = try Self.check(.shmSize, shmSize) { value in
            (Self.bytes(value) ?? 0) > 0 ? nil : "нужен размер, например 64m или 1g"
        }
        result.restart = try Self.check(.restart, restart) { value in
            if Self.parseRestart(value) != nil { return nil }
            if value == "always" || value == "unless-stopped" {
                return "перезапуск always и unless-stopped не поддерживаем: Docker поднимал бы контейнер сам, а приложение об этом не знало бы"
            }
            return "нужно no или on-failure, можно с числом попыток: on-failure:3"
        }

        // Мёртвые поля не храним: `false` от снятого переключателя — это «не задано».
        if result.privileged == false { result.privileged = nil }
        if result.readOnlyRootfs == false { result.readOnlyRootfs = nil }
        if result.initProcess == false { result.initProcess = nil }
        return result
    }

    private static func checkHealth(_ health: Healthcheck?) throws -> Healthcheck? {
        guard let health, !health.isEmpty else { return nil }
        var result = health
        let title = ContainerParameterCatalog.title(for: .health)

        result.command = try check(.health, health.command) { value in
            value.isEmpty ? "нужна команда проверки, например curl -f http://localhost/" : nil
        }
        guard let command = result.command, !command.isEmpty else {
            throw ContainerOptionError.badValue(
                option: title,
                value: "",
                reason: "без команды интервал и число попыток нечего проверять"
            )
        }
        result.interval = try check(.health, health.interval) { value in
            duration(value) == nil ? "нужна длительность, например 30s или 1m" : nil
        }
        result.timeout = try check(.health, health.timeout) { value in
            duration(value) == nil ? "нужна длительность, например 5s" : nil
        }
        if let retries = health.retries {
            guard retries > 0 else {
                throw ContainerOptionError.badValue(
                    option: title,
                    value: String(retries),
                    reason: "нужно целое число больше нуля"
                )
            }
        }
        return result
    }

    private static func check(
        _ key: Key,
        _ value: String?,
        _ rule: (String) -> String?
    ) throws -> String? {
        guard let text = text(value) else { return nil }
        if let reason = rule(text) {
            throw ContainerOptionError.badValue(
                option: ContainerParameterCatalog.title(for: key),
                value: text,
                reason: reason
            )
        }
        return text
    }

    private static func checkList(
        _ key: Key,
        _ values: [String],
        _ rule: (String) -> String?
    ) throws -> [String] {
        var result: [String] = []
        for raw in cleaned(values) {
            if let reason = rule(raw) {
                throw ContainerOptionError.badValue(
                    option: ContainerParameterCatalog.title(for: key),
                    value: raw,
                    reason: reason
                )
            }
            result.append(raw)
        }
        return result
    }

    // MARK: - Разбор значений

    static func text(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func cleaned(_ values: [String]) -> [String] {
        values.compactMap(text)
    }

    /// `--cpus 0.5` → 500 000 000 нано-CPU. `nil` — не число или не больше нуля.
    public static func nanoCPUs(_ raw: String) -> Int64? {
        guard let value = Double(raw.trimmingCharacters(in: .whitespaces)), value > 0 else { return nil }
        let nano = (value * 1_000_000_000).rounded()
        guard nano >= 1, nano <= 1_000_000_000_000 else { return nil }
        return Int64(nano)
    }

    /// `256m`, `1g`, `512k`, `1048576` → байты. Двоичные множители: так считает docker.
    public static func bytes(_ raw: String) -> Int64? {
        let text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !text.isEmpty else { return nil }
        var digits = ""
        var suffix = ""
        for character in text {
            if character.isNumber || character == "." {
                guard suffix.isEmpty else { return nil }
                digits.append(character)
            } else {
                suffix.append(character)
            }
        }
        guard let amount = Double(digits), amount > 0 else { return nil }
        let multiplier: Double
        switch suffix {
        case "": multiplier = 1
        case "b": multiplier = 1
        case "k", "kb", "kib": multiplier = 1024
        case "m", "mb", "mib": multiplier = 1024 * 1024
        case "g", "gb", "gib": multiplier = 1024 * 1024 * 1024
        default: return nil
        }
        let value = (amount * multiplier).rounded()
        guard value <= 1_099_511_627_776 else { return nil }
        return Int64(value)
    }

    /// `30s`, `5m`, `1h`, `500ms` → наносекунды (так их ждёт API).
    public static func duration(_ raw: String) -> Int64? {
        let text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !text.isEmpty else { return nil }
        var digits = ""
        var unit = ""
        for character in text {
            if character.isNumber || character == "." {
                guard unit.isEmpty else { return nil }
                digits.append(character)
            } else {
                unit.append(character)
            }
        }
        guard let amount = Double(digits), amount > 0 else { return nil }
        let seconds: Double
        switch unit {
        case "ns": seconds = amount / 1_000_000_000
        case "us", "µs": seconds = amount / 1_000_000
        case "ms": seconds = amount / 1_000
        case "s": seconds = amount
        case "m": seconds = amount * 60
        case "h": seconds = amount * 3600
        default: return nil
        }
        return Int64(seconds * 1_000_000_000)
    }

    /// `no` | `on-failure` | `on-failure:3`. `always` и `unless-stopped` — нет.
    public static func parseRestart(_ raw: String) -> (name: String, retries: Int)? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        if text == "no" { return ("no", 0) }
        if text == "on-failure" { return ("on-failure", 0) }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "on-failure", let retries = Int(parts[1]), retries > 0 else {
            return nil
        }
        return ("on-failure", retries)
    }

    static func isValidHostname(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 63 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-.")
        guard raw.lowercased().unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        guard !raw.hasPrefix("-"), !raw.hasSuffix("-"), !raw.hasPrefix("."), !raw.hasSuffix(".") else {
            return false
        }
        return !raw.contains("..")
    }

    static func isValidUser(_ raw: String) -> Bool {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, !parts.isEmpty else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_.-")
        return parts.allSatisfy { part in
            !part.isEmpty && part.lowercased().unicodeScalars.allSatisfy { allowed.contains($0) }
        }
    }

    static func isIPAddress(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespaces)
        if text.contains(":") {
            // IPv6: проверяем хотя бы форму, полный разбор не нужен.
            return text.allSatisfy { $0.isHexDigit || $0 == ":" }
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard let value = Int(part), part.count <= 3, String(value) == part || part == "0" else { return false }
            return (0...255).contains(value)
        }
    }

    static func isValidDNSName(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 253 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-.")
        guard raw.lowercased().unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        return !raw.hasPrefix(".") && !raw.hasSuffix(".") && !raw.contains("..")
    }

    static func isToken(_ raw: String) -> Bool {
        !raw.isEmpty && !raw.contains(" ") && !raw.contains("\t")
    }

    static func isValidCapability(_ raw: String) -> Bool {
        guard !raw.isEmpty else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
        return raw.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    static func isValidSecurityOpt(_ raw: String) -> Bool {
        if raw == "no-new-privileges" || raw == "no-new-privileges:true" { return true }
        let parts = raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
        return isToken(raw)
    }

    static func isValidStopSignal(_ raw: String) -> Bool {
        let text = raw.uppercased()
        if Int(text) != nil { return true }
        let body = text.hasPrefix("SIG") ? String(text.dropFirst(3)) : text
        return !body.isEmpty && body.allSatisfy { ($0.isLetter && $0.isASCII) || $0.isNumber }
    }

    /// `db:192.168.1.10` → (`db`, `192.168.1.10`). `docker` ещё знает `host-gateway`.
    static func parseExtraHost(_ raw: String) -> (host: String, address: String)? {
        guard let separator = raw.lastIndex(of: ":") else { return nil }
        let host = String(raw[..<separator]).trimmingCharacters(in: .whitespaces)
        let address = String(raw[raw.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !address.isEmpty else { return nil }
        if address == "host-gateway" { return (host, address) }
        // IPv6 в записи выглядит как `db:[::1]` или `db:::1`.
        guard isIPAddress(address) || isIPAddress(String(address.drop(while: { $0 == "[" }).prefix(while: { $0 != "]" }))) else {
            return nil
        }
        return (host, address)
    }

    /// `/tmp` → (`/tmp`, ""), `/tmp:size=64m` → (`/tmp`, `size=64m`).
    static func parseTmpfs(_ raw: String) -> (path: String, options: String)? {
        let parts = raw.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let path = parts.first.map(String.init), path.hasPrefix("/"), !path.contains(" ") else { return nil }
        let options = parts.count == 2 ? String(parts[1]) : ""
        return (path, options)
    }

    /// `nofile=1024:2048` или `nofile=1024` → имя, мягкий, жёсткий предел.
    static func parseUlimit(_ raw: String) -> (name: String, soft: Int, hard: Int)? {
        let parts = raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else { return nil }
        let limits = parts[1].split(separator: ":", omittingEmptySubsequences: false)
        guard let soft = Int(limits.first ?? ""), soft >= 0 else { return nil }
        if limits.count == 1 { return (String(parts[0]), soft, soft) }
        guard limits.count == 2, let hard = Int(limits[1]), hard >= soft else { return nil }
        return (String(parts[0]), soft, hard)
    }

    /// `net.ipv4.ip_forward=1` → ключ, значение.
    static func parseSysctl(_ raw: String) -> (key: String, value: String)? {
        let parts = raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        let key = String(parts[0])
        guard key.contains("."), !key.contains(" ") else { return nil }
        return (key, String(parts[1]))
    }
}

/// Параметр не прошёл проверку: имя для человека, значение и причина.
public enum ContainerOptionError: Error, Equatable, CustomStringConvertible {
    case badValue(option: String, value: String, reason: String)

    /// Название параметра по-человечески: «DNS-серверы».
    public var optionName: String {
        if case .badValue(let option, _, _) = self { return option }
        return ""
    }

    public var reasonText: String {
        if case .badValue(_, _, let reason) = self { return reason }
        return ""
    }

    /// Причина вместе со значением: «значение «12xx» — нужно число…».
    public var detail: String {
        if case .badValue(_, let value, let reason) = self {
            return value.isEmpty ? reason : "значение «\(value)» — \(reason)"
        }
        return ""
    }

    public var description: String {
        switch self {
        case .badValue(let option, _, _):
            return "\(option): \(detail)"
        }
    }
}
