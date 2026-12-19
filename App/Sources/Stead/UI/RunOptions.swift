import SwiftUI
import SteadCore

/// Параметр расширенных настроек (`docker run`). Одноразовые параметры
/// исчезают из выпадающего списка после добавления, повторяемые (метки, тома,
/// дополнительные порты, списки хостов/DNS/capabilities/устройства/ulimits)
/// можно добавлять несколько раз.
enum RunOption: String, CaseIterable, Identifiable {
    case restart
    case memory
    case memorySwap
    case cpus
    case cpuShares
    case user
    case privileged
    case readonlyRootfs
    case labels
    case shm
    case logDriver
    case logRotation
    case volumes
    case ports
    case entrypoint
    case hostname
    case workingDir
    case extraHosts
    case dns
    case dnsSearch
    case dnsOptions
    case capAdd
    case capDrop
    case devices
    case pidsLimit
    case ulimits
    case stopSignal
    case stopTimeout
    case healthcheck
    case initProcess
    case expose

    var id: String { rawValue }

    var title: String {
        switch self {
        case .restart: return "Политика перезапуска"
        case .memory: return "Лимит памяти, МБ"
        case .memorySwap: return "Лимит swap, МБ"
        case .cpus: return "Лимит процессора, ядер"
        case .cpuShares: return "Вес процессора (cpu shares)"
        case .user: return "Пользователь"
        case .privileged: return "Привилегированный"
        case .readonlyRootfs: return "Только чтение"
        case .labels: return "Метка KEY=value"
        case .shm: return "Размер /dev/shm, МБ"
        case .logDriver: return "Драйвер журнала"
        case .logRotation: return "Ротация журнала"
        case .volumes: return "Том"
        case .ports: return "Ещё порт"
        case .entrypoint: return "Точка входа (entrypoint)"
        case .hostname: return "Имя хоста"
        case .workingDir: return "Рабочий каталог"
        case .extraHosts: return "Запись /etc/hosts"
        case .dns: return "DNS-сервер"
        case .dnsSearch: return "Домен поиска DNS"
        case .dnsOptions: return "Опция DNS"
        case .capAdd: return "Добавить capability"
        case .capDrop: return "Убрать capability"
        case .devices: return "Устройство"
        case .pidsLimit: return "Лимит процессов (pids)"
        case .ulimits: return "Лимит ресурсов (ulimit)"
        case .stopSignal: return "Сигнал остановки"
        case .stopTimeout: return "Таймаут остановки, с"
        case .healthcheck: return "Проверка состояния (healthcheck)"
        case .initProcess: return "Процесс-инициализатор (init)"
        case .expose: return "Открыть порт внутри сети"
        }
    }

    var help: String {
        switch self {
        case .restart: return "restart"
        case .memory: return "memory"
        case .memorySwap: return "memory-swap"
        case .cpus: return "cpu"
        case .cpuShares: return "cpu-shares"
        case .user: return "user"
        case .privileged: return "privileged"
        case .readonlyRootfs: return "readonly"
        case .labels: return "labels"
        case .shm: return "shm"
        case .logDriver, .logRotation: return "logging"
        case .volumes: return "mounts"
        case .ports: return "extraports"
        case .entrypoint: return "entrypoint"
        case .hostname: return "hostname"
        case .workingDir: return "workdir"
        case .extraHosts: return "add-host"
        case .dns, .dnsSearch, .dnsOptions: return "dns"
        case .capAdd: return "cap-add"
        case .capDrop: return "cap-drop"
        case .devices: return "device"
        case .pidsLimit: return "pids-limit"
        case .ulimits: return "ulimit"
        case .stopSignal: return "stop-signal"
        case .stopTimeout: return "stop-timeout"
        case .healthcheck: return "healthcheck"
        case .initProcess: return "init"
        case .expose: return "expose"
        }
    }

    var isRepeatable: Bool {
        switch self {
        case .labels, .volumes, .ports, .extraHosts, .dns, .dnsSearch, .dnsOptions,
             .capAdd, .capDrop, .devices, .ulimits, .expose:
            return true
        default:
            return false
        }
    }

    var isFlag: Bool {
        self == .privileged || self == .readonlyRootfs || self == .initProcess
    }

    var defaultValue: String {
        switch self {
        case .restart: return ContainerRestartMode.no.rawValue
        case .shm: return "64"
        case .logDriver: return "json-file"
        case .logRotation: return "10m"
        case .healthcheck: return "CMD-SHELL "
        default: return ""
        }
    }

    var defaultSecondary: String {
        switch self {
        case .logRotation: return "3"
        case .healthcheck: return "30"
        default: return ""
        }
    }

    var defaultTertiary: String {
        self == .healthcheck ? "5" : ""
    }

    var defaultQuaternary: String {
        self == .healthcheck ? "3" : ""
    }

    var defaultQuinary: String {
        self == .healthcheck ? "0" : ""
    }
}

struct AdvItem: Identifiable, Equatable {
    let id = UUID()
    var option: RunOption
    var value: String
    var secondary: String = ""
    var flag: Bool = false
    var tertiary: String = ""
    var quaternary: String = ""
    var quinary: String = ""
}

/// Строка расширенных настроек со свайпом влево для удаления.
struct SwipeDeleteRow<Content: View>: View {
    let onDelete: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var offset: CGFloat = 0

    var body: some View {
        ZStack(alignment: .trailing) {
            Button(role: .destructive) {
                onDelete()
            } label: {
                Text("Удалить")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .frame(maxHeight: .infinity)
                    .background(SteadColors.red)
            }
            .buttonStyle(.plain)

            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SteadColors.card)
                .offset(x: offset)
                .gesture(
                    DragGesture(minimumDistance: 12)
                        .onChanged { gesture in
                            guard abs(gesture.translation.width) > abs(gesture.translation.height) else { return }
                            offset = max(-120, min(0, gesture.translation.width))
                        }
                        .onEnded { gesture in
                            if gesture.translation.width < -90 {
                                withAnimation(.easeInOut(duration: 0.15)) { offset = 0 }
                                onDelete()
                            } else {
                                withAnimation(.easeInOut(duration: 0.15)) { offset = 0 }
                            }
                        }
                )
                .clipped()
        }
        .clipped()
    }
}

/// Разбор команды запуска контейнера (`docker run …`) для кнопки
/// «Вставить из docker run».
struct ParsedRun {
    var image: String = ""
    var environment: [String] = []
    var ports: [(host: String, container: String, proto: String)] = []
    var options: [AdvItem] = []
    var command: String = ""
    var tty: Bool = false
    var name: String = ""
}

extension ContainerRestartMode {
    var title: String {
        switch self {
        case .no: return "Нет"
        case .onFailure: return "При сбое"
        case .always: return "Всегда"
        case .unlessStopped: return "Пока запущено"
        }
    }
}

enum DockerRunParser {
    static func parse(_ raw: String) -> ParsedRun? {
        let tokens = tokenize(raw)
        guard !tokens.isEmpty else { return nil }
        var index = 0
        if tokens[index] == "docker" { index += 1 }
        if index < tokens.count, tokens[index] == "container" { index += 1 }
        if index < tokens.count, tokens[index] == "run" { index += 1 }
        var result = ParsedRun()
        var commandTokens: [String] = []
        var skipNext = false

        func addOption(_ option: RunOption, _ value: String, secondary: String = "", flag: Bool = false) {
            let item = AdvItem(option: option, value: value, secondary: secondary, flag: flag)
            if option.isRepeatable {
                result.options.append(item)
            } else if let existing = result.options.firstIndex(where: { $0.option == option }) {
                result.options[existing] = item
            } else {
                result.options.append(item)
            }
        }

        func healthIndex() -> Int {
            if let existing = result.options.firstIndex(where: { $0.option == .healthcheck }) {
                return existing
            }
            var item = AdvItem(option: .healthcheck, value: "", secondary: "30", tertiary: "5", quaternary: "3", quinary: "0")
            item.value = ""
            result.options.append(item)
            return result.options.count - 1
        }

        func parseSizeMB(_ text: String) -> String? {
            let lower = text.lowercased().trimmingCharacters(in: .whitespaces)
            if lower == "-1" { return "-1" }
            let digits = lower.prefix { $0.isNumber || $0 == "." }
            guard let value = Double(digits), value > 0 else { return nil }
            if lower.hasSuffix("g") { return String(Int(value * 1024)) }
            if lower.hasSuffix("k") { return String(Int(value / 1024)) }
            return String(Int(value))
        }

        func parseDurationSeconds(_ text: String) -> String? {
            let lower = text.lowercased().trimmingCharacters(in: .whitespaces)
            if let sec = Int(lower) { return String(sec) }
            if lower.hasSuffix("s"), let sec = Int(lower.dropLast()) { return String(sec) }
            if lower.hasSuffix("m"), let min = Int(lower.dropLast()) { return String(min * 60) }
            if lower.hasSuffix("h"), let h = Int(lower.dropLast()) { return String(h * 3600) }
            return nil
        }

        while index < tokens.count {
            let token = tokens[index]
            if skipNext {
                skipNext = false
                index += 1
                continue
            }
            if !result.image.isEmpty || token == "--" {
                if token == "--" {
                    index += 1
                    if index < tokens.count {
                        if result.image.isEmpty {
                            result.image = tokens[index]
                        } else {
                            commandTokens.append(tokens[index])
                        }
                        index += 1
                    }
                    continue
                }
                commandTokens.append(token)
                index += 1
                continue
            }
            if !token.hasPrefix("-") {
                result.image = token
                index += 1
                continue
            }
            var flag = token
            var inlineValue: String?
            if flag.hasPrefix("--"), let eq = flag.firstIndex(of: "=") {
                inlineValue = String(flag[flag.index(after: eq)...])
                flag = String(flag[..<eq])
            }
            func nextValue() -> String? {
                if let inlineValue { return inlineValue }
                guard index + 1 < tokens.count else { return nil }
                index += 1
                return tokens[index]
            }
            switch flag {
            case "-p", "--publish":
                if let value = nextValue() {
                    let proto: String
                    var body = value
                    if let slash = body.lastIndex(of: "/") {
                        proto = String(body[body.index(after: slash)...]).lowercased()
                        body = String(body[..<slash])
                    } else {
                        proto = "tcp"
                    }
                    let parts = body.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                    if parts.count == 2 {
                        result.ports.append((parts[0], parts[1], proto))
                    } else if parts.count == 1 {
                        result.ports.append(("", parts[0], proto))
                    }
                }
            case "-e", "--env":
                if let value = nextValue() { result.environment.append(value) }
            case "-v", "--volume":
                if let value = nextValue() { addOption(.volumes, value) }
            case "--name":
                if let value = nextValue() { result.name = value }
            case "--restart":
                if let value = nextValue() { addOption(.restart, normalizeRestart(value)) }
            case "-m", "--memory":
                if let value = nextValue(), let mb = parseSizeMB(value) { addOption(.memory, mb) }
            case "--memory-swap":
                if let value = nextValue(), let mb = parseSizeMB(value) { addOption(.memorySwap, mb) }
            case "--cpus":
                if let value = nextValue() { addOption(.cpus, value) }
            case "--cpu-shares", "-c":
                if let value = nextValue() { addOption(.cpuShares, value) }
            case "-u", "--user":
                if let value = nextValue() { addOption(.user, value) }
            case "--privileged":
                addOption(.privileged, "", flag: true)
            case "--read-only":
                addOption(.readonlyRootfs, "", flag: true)
            case "-l", "--label":
                if let value = nextValue() { addOption(.labels, value) }
            case "--shm-size":
                if let value = nextValue(), let mb = parseSizeMB(value) { addOption(.shm, mb) }
            case "--log-driver":
                if let value = nextValue() { addOption(.logDriver, value) }
            case "--log-opt":
                if let value = nextValue() {
                    let parts = value.split(separator: "=", maxSplits: 1).map(String.init)
                    guard parts.count == 2 else { index += 1; continue }
                    if parts[0] == "max-size" {
                        if let existing = result.options.firstIndex(where: { $0.option == .logRotation }) {
                            result.options[existing].value = parts[1]
                        } else {
                            addOption(.logRotation, parts[1], secondary: "3")
                        }
                    } else if parts[0] == "max-file" {
                        if let existing = result.options.firstIndex(where: { $0.option == .logRotation }) {
                            result.options[existing].secondary = parts[1]
                        } else {
                            addOption(.logRotation, "10m", secondary: parts[1])
                        }
                    }
                }
            case "--entrypoint":
                if let value = nextValue() { addOption(.entrypoint, value) }
            case "--hostname", "-h":
                if let value = nextValue() { addOption(.hostname, value) }
            case "-w", "--workdir":
                if let value = nextValue() { addOption(.workingDir, value) }
            case "--add-host":
                if let value = nextValue() { addOption(.extraHosts, value) }
            case "--dns":
                if let value = nextValue() { addOption(.dns, value) }
            case "--dns-search":
                if let value = nextValue() { addOption(.dnsSearch, value) }
            case "--dns-option":
                if let value = nextValue() { addOption(.dnsOptions, value) }
            case "--cap-add":
                if let value = nextValue() { addOption(.capAdd, value) }
            case "--cap-drop":
                if let value = nextValue() { addOption(.capDrop, value) }
            case "--device":
                if let value = nextValue() { addOption(.devices, value) }
            case "--pids-limit":
                if let value = nextValue() { addOption(.pidsLimit, value) }
            case "--ulimit":
                if let value = nextValue() { addOption(.ulimits, value) }
            case "--stop-signal":
                if let value = nextValue() { addOption(.stopSignal, value) }
            case "--stop-timeout":
                if let value = nextValue() { addOption(.stopTimeout, value) }
            case "--health-cmd":
                if let value = nextValue() {
                    let i = healthIndex()
                    result.options[i].value = value
                }
            case "--health-interval":
                if let value = nextValue(), let sec = parseDurationSeconds(value) {
                    let i = healthIndex()
                    result.options[i].secondary = sec
                }
            case "--health-timeout":
                if let value = nextValue(), let sec = parseDurationSeconds(value) {
                    let i = healthIndex()
                    result.options[i].tertiary = sec
                }
            case "--health-retries":
                if let value = nextValue() {
                    let i = healthIndex()
                    result.options[i].quaternary = value
                }
            case "--health-start-period":
                if let value = nextValue(), let sec = parseDurationSeconds(value) {
                    let i = healthIndex()
                    result.options[i].quinary = sec
                }
            case "--no-healthcheck":
                let i = healthIndex()
                result.options[i].value = "NONE"
            case "-i", "--interactive", "-t", "--tty", "-it", "-ti":
                result.tty = true
            case "-d", "--detach":
                break
            case "--rm":
                break
            case "--init":
                addOption(.initProcess, "", flag: true)
            case "--expose":
                if let value = nextValue() { addOption(.expose, value) }
            default:
                if flag.hasPrefix("-") && flag.count <= 3 && !flag.hasPrefix("--") {
                    if flag.contains("t") { result.tty = true }
                } else if !flag.hasPrefix("--") {
                    skipNext = true
                }
            }
            index += 1
        }
        guard !result.image.isEmpty else { return nil }
        result.command = commandTokens.joined(separator: " ")
        return result
    }

    private static func normalizeRestart(_ raw: String) -> String {
        switch raw.lowercased() {
        case "no": return ContainerRestartMode.no.rawValue
        case "on-failure", "on_failure": return ContainerRestartMode.onFailure.rawValue
        case "always": return ContainerRestartMode.always.rawValue
        case "unless-stopped": return ContainerRestartMode.unlessStopped.rawValue
        default: return ContainerRestartMode.no.rawValue
        }
    }

    private static func tokenize(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var escape = false
        for ch in raw {
            if escape {
                current.append(ch)
                escape = false
                continue
            }
            if ch == "\\" && quote != "'" {
                escape = true
                continue
            }
            if let q = quote {
                if ch == q { quote = nil } else { current.append(ch) }
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
            } else if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }
}
