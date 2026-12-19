import SwiftUI
import SteadCore

/// Параметр расширенных настроек (`docker run`). Одноразовые параметры
/// исчезают из выпадающего списка после добавления, повторяемые (метки, тома,
/// дополнительные порты) можно добавлять несколько раз.
enum RunOption: String, CaseIterable, Identifiable {
    case restart
    case memory
    case cpus
    case user
    case privileged
    case labels
    case shm
    case logDriver
    case logRotation
    case volumes
    case ports

    var id: String { rawValue }

    var title: String {
        switch self {
        case .restart: return "Перезапуск"
        case .memory: return "Память, МБ"
        case .cpus: return "Процессор, ядер"
        case .user: return "Пользователь"
        case .privileged: return "Привилегированный"
        case .labels: return "Метка KEY=value"
        case .shm: return "Размер /dev/shm, МБ"
        case .logDriver: return "Драйвер журнала"
        case .logRotation: return "Ротация журнала"
        case .volumes: return "Том"
        case .ports: return "Ещё порт"
        }
    }

    var help: String {
        switch self {
        case .restart: return "restart"
        case .memory: return "memory"
        case .cpus: return "cpu"
        case .user: return "user"
        case .privileged: return "privileged"
        case .labels: return "labels"
        case .shm: return "shm"
        case .logDriver, .logRotation: return "logging"
        case .volumes: return "mounts"
        case .ports: return "extraports"
        }
    }

    var isRepeatable: Bool {
        switch self {
        case .labels, .volumes, .ports: return true
        default: return false
        }
    }

    var defaultValue: String {
        switch self {
        case .restart: return ContainerRestartMode.no.rawValue
        case .memory, .cpus, .user, .labels, .volumes, .ports: return ""
        case .privileged: return ""
        case .shm: return "64"
        case .logDriver: return "json-file"
        case .logRotation: return "10m"
        }
    }

    var defaultSecondary: String {
        self == .logRotation ? "3" : ""
    }
}

struct AdvItem: Identifiable, Equatable {
    let id = UUID()
    var option: RunOption
    var value: String
    var secondary: String = ""
    var flag: Bool = false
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
        var optionsSet = Set<RunOption>()
        var commandTokens: [String] = []
        var skipNext = false

        func addOption(_ option: RunOption, _ value: String, secondary: String = "", flag: Bool = false) {
            let item = AdvItem(option: option, value: value, secondary: secondary, flag: flag)
            if option.isRepeatable {
                result.options.append(item)
            } else {
                if let existing = result.options.firstIndex(where: { $0.option == option }) {
                    result.options[existing] = item
                } else {
                    result.options.append(item)
                }
            }
            optionsSet.insert(option)
        }

        func parseSizeMB(_ text: String) -> String? {
            let lower = text.lowercased().trimmingCharacters(in: .whitespaces)
            let digits = lower.prefix { $0.isNumber || $0 == "." }
            guard let value = Double(digits), value > 0 else { return nil }
            if lower.hasSuffix("g") { return String(Int(value * 1024)) }
            if lower.hasSuffix("k") { return String(Int(value / 1024)) }
            return String(Int(value))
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
                _ = nextValue()
            case "--restart":
                if let value = nextValue() { addOption(.restart, normalizeRestart(value)) }
            case "-m", "--memory":
                if let value = nextValue(), let mb = parseSizeMB(value) { addOption(.memory, mb) }
            case "--cpus":
                if let value = nextValue() { addOption(.cpus, value) }
            case "-u", "--user":
                if let value = nextValue() { addOption(.user, value) }
            case "--privileged":
                addOption(.privileged, "", flag: true)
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
            case "-i", "--interactive", "-t", "--tty", "-it", "-ti":
                result.tty = true
            case "-d", "--detach":
                break
            case "--rm", "--init":
                break
            case "-w", "--workdir", "--hostname", "-h", "--add-host", "--dns",
                 "--cap-add", "--cap-drop", "--device", "--pids-limit", "--ulimit",
                 "--memory-swap", "--cpu-shares", "--stop-signal", "--stop-timeout",
                 "--health-cmd", "--expose", "--entrypoint":
                _ = nextValue()
            default:
                if flag.hasPrefix("-") && flag.count <= 3 && !flag.hasPrefix("--") {
                    // Короткие комбинированные флаги вроде -it уже разобраны выше.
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
