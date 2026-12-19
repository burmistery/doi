import SwiftUI
import SteadCore

// Экраны запуска ядра и ошибки запуска (макет 5.1 и 5.3), журнал ядра и лог
// контейнера.

struct BootView: View {
    @EnvironmentObject private var controller: EngineController
    @State private var showLog = false
    @State private var startDate = Date()

    private struct Step {
        let title: String
        let matches: (EnginePhase) -> Bool
    }

    private var restoring: Bool { controller.status.phase == .restoring }

    private var steps: [Step] {
        [
            Step(title: "Проверил окружение", matches: { $0 != .preparing && $0 != .idle }),
            Step(title: "Запустил Linux", matches: { $0 == .waitingDocker || $0 == .booting || $0 == .savingGolden }),
            Step(title: restoring ? "Восстанавливаю ядро" : "Запускаю ядро", matches: { $0 == .waitingDocker || $0 == .savingGolden }),
            Step(title: "Проверяю готовность", matches: { _ in false })
        ]
    }

    private func activeIndex(_ phase: EnginePhase) -> Int {
        switch phase {
        case .preparing: return 0
        case .restoring: return 0
        case .booting: return 1
        case .waitingDocker: return 2
        case .savingGolden: return 3
        case .idle, .ready, .failed: return steps.count
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)
            GlyphTile(glyph: .box, tint: .blue, size: .lg)
                .scaleEffect(1.25)
                .padding(.bottom, 18)
            Text(restoring ? "Восстанавливаю ядро" : "Запускаю ядро")
                .font(SteadFont.headline)
                .foregroundStyle(SteadColors.label)
            Text(restoring ? "Из сохранённого снимка" : "Обычно это занимает пару секунд")
                .font(SteadFont.sub)
                .foregroundStyle(SteadColors.label2)
                .padding(.top, 8)
                .padding(.bottom, 20)

            VStack(spacing: 0) {
                let current = activeIndex(controller.status.phase)
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(spacing: 12) {
                        stepMark(done: index < current && !(index == 0 && controller.status.phase == .preparing) || isDone(index: index, current: current, phase: controller.status.phase))
                            .frame(width: 22, height: 22)
                        Text(step.title)
                            .font(SteadFont.body)
                            .foregroundStyle(index <= current ? SteadColors.label : SteadColors.label2)
                        Spacer()
                        if index <= current, controller.status.phase == .savingGolden, index == 3 {
                            Text("Готовлю снимок ядра")
                                .font(.system(size: 12.5))
                                .foregroundStyle(SteadColors.label2)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(minHeight: 48)
                    if index < steps.count - 1 {
                        ListDivider()
                    }
                }
            }
            .steadCard()

            Text("Первый запуск дольше обычного")
                .font(.system(size: 12))
                .foregroundStyle(SteadColors.label2)
                .padding(.top, 14)

            Button("Показать журнал") {
                showLog = true
            }
            .buttonStyle(SecondaryButtonStyle())
            .padding(.top, 14)

            Spacer(minLength: 20)
        }
        .padding(.horizontal, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showLog) {
            EngineLogScreen(inSheet: true)
                .environmentObject(controller)
        }
    }

    private func isDone(index: Int, current: Int, phase: EnginePhase) -> Bool {
        if phase == .savingGolden { return index < 3 }
        if phase == .preparing { return index < 0 }
        if phase == .restoring { return index < current || (index == 0 && current > 0) }
        return index < current
    }

    @ViewBuilder
    private func stepMark(done: Bool) -> some View {
        ZStack {
            if done {
                Circle().fill(SteadColors.green.opacity(0.18))
                Image(systemName: Glyph.check.systemName)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(SteadColors.green)
            } else {
                Circle().strokeBorder(SteadColors.label3, lineWidth: 1.5)
                ProgressView()
                    .controlSize(.mini)
            }
        }
    }
}

struct EngineErrorView: View {
    @EnvironmentObject private var controller: EngineController
    @State private var showLog = false

    private var humanMessage: String {
        let detail = controller.status.detail.lowercased()
        if detail.contains("memory") || detail.contains("памят") || detail.contains("mem") {
            return "Не хватило памяти: системе не удалось запустить виртуальную машину. Закройте другие приложения и попробуйте снова."
        }
        return "Ядро не удалось запустить. Попробуйте ещё раз — подробности в журнале."
    }

    private var codeLine: String {
        let detail = controller.status.detail.lowercased()
        let code = (detail.contains("memory") || detail.contains("памят")) ? "E_MEM" : "E_ENGINE"
        return "Код \(code) · подробности в журнале"
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)
            ZStack {
                Circle().fill(SteadColors.red.opacity(0.14)).frame(width: 86, height: 86)
                Image(systemName: Glyph.warn.systemName)
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(SteadColors.red)
            }
            .padding(.bottom, 18)
            Text("Ядро не запустилось")
                .font(SteadFont.headline)
                .foregroundStyle(SteadColors.label)
            Text(humanMessage)
                .font(SteadFont.sub)
                .foregroundStyle(SteadColors.label2)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
            Text(codeLine)
                .font(SteadFont.monoSmall)
                .foregroundStyle(SteadColors.label2)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(SteadColors.bg3, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.top, 14)

            Button("Повторить") {
                controller.toggleVM()
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.top, 20)

            Button("Показать журнал") {
                showLog = true
            }
            .buttonStyle(SecondaryButtonStyle())
            .padding(.top, 10)

            Spacer(minLength: 20)
        }
        .padding(.horizontal, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showLog) {
            EngineLogScreen(inSheet: true)
                .environmentObject(controller)
        }
    }
}

/// Разобранная строка журнала: `16:31:02.123 +012.345 I категория  текст`.
struct ParsedLogLine {
    let time: String
    let elapsed: String?
    let level: String
    let category: String
    let message: String

    static func parse(_ line: String) -> ParsedLogLine? {
        let parts = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count == 5 else { return nil }
        let time = String(parts[0])
        let elapsedRaw = String(parts[1])
        let level = String(parts[2])
        let category = String(parts[3])
        guard time.contains(":"), elapsedRaw.hasPrefix("+"),
              ["I", "W", "E"].contains(level), !category.isEmpty else { return nil }
        let message = String(parts[4]).trimmingCharacters(in: .whitespaces)
        return ParsedLogLine(
            time: time,
            elapsed: String(elapsedRaw.dropFirst()),
            level: level,
            category: category,
            message: message
        )
    }
}

/// Одна строка журнала в цвете: время (бирюзовое), уровень (зелёный/оранжевый/
/// красный), категория («кто пишет» — своим цветом) и текст сообщения.
struct LogRowView: View {
    let line: String

    private static let categoryColors: [Color] = [
        SteadColors.blue, SteadColors.purple, SteadColors.pink,
        SteadColors.teal, SteadColors.indigo, SteadColors.yellow,
        SteadColors.orange
    ]

    var body: some View {
        if let entry = ParsedLogLine.parse(line) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.time)
                        .foregroundStyle(SteadColors.teal)
                    if let elapsed = entry.elapsed {
                        Text("+\(elapsed)")
                            .foregroundStyle(SteadColors.label3)
                    }
                }
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .frame(width: 74, alignment: .leading)

                Text(entry.level)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(levelColor(entry.level))
                    .frame(width: 9, alignment: .leading)

                Text(entry.category)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(categoryColor(entry.category))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: 58, alignment: .leading)

                Text(entry.message.isEmpty ? " " : entry.message)
                    .font(SteadFont.monoSmall)
                    .foregroundStyle(messageColor(entry.level))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        } else {
            Text(line.isEmpty ? " " : line)
                .font(SteadFont.monoSmall)
                .foregroundStyle(fallbackColor(line))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func levelColor(_ level: String) -> Color {
        switch level {
        case "E": return SteadColors.red
        case "W": return SteadColors.orange
        default: return SteadColors.green
        }
    }

    private func messageColor(_ level: String) -> Color {
        switch level {
        case "E": return SteadColors.red.opacity(0.95)
        case "W": return SteadColors.orange.opacity(0.95)
        default: return SteadColors.label
        }
    }

    private func categoryColor(_ category: String) -> Color {
        let hash = category.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return Self.categoryColors[hash % Self.categoryColors.count]
    }

    private func fallbackColor(_ line: String) -> Color {
        let lower = line.lowercased()
        if lower.contains("error") || lower.contains("fatal") || lower.contains("panic") || lower.contains("ошибк") {
            return SteadColors.red.opacity(0.95)
        }
        if lower.contains("warn") || lower.contains("предупрежд") {
            return SteadColors.orange.opacity(0.95)
        }
        return SteadColors.label2
    }
}

/// Журнал Docker (5.22): текущий запуск и прошлые сеансы. Открывается и
/// пушем в навигации (без вложенного NavigationStack), и листом (`inSheet`).
/// Показываем последние строки ленивым списком: один огромный Text со всем
/// журналом съедал память и приложение вылетало при открытии.
struct EngineLogScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Environment(\.dismiss) private var dismiss
    var inSheet = false

    private static let maxLines = 600

    private var logSource: String {
        controller.viewedText.isEmpty ? controller.logText : controller.viewedText
    }

    private var lines: [String] {
        let all = logSource.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if all.count <= Self.maxLines { return all }
        return Array(all.suffix(Self.maxLines))
    }

    var body: some View {
        if inSheet {
            NavigationStack {
                content
            }
        } else {
            content
        }
    }

    private var content: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if logSource.isEmpty {
                    Text("Журнал пуст — ядро ещё не запускалось")
                        .font(SteadFont.sub)
                        .foregroundStyle(SteadColors.label2)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                } else {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if logSource.split(separator: "\n", omittingEmptySubsequences: false).count > Self.maxLines {
                            Text("…показаны последние \(Self.maxLines) строк, «Копировать» сохраняет журнал целиком")
                                .font(SteadFont.small)
                                .foregroundStyle(SteadColors.label3)
                                .padding(.bottom, 4)
                        }
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            LogRowView(line: line)
                        }
                        Color.clear.frame(height: 1).id("engine-log-bottom")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
            .background(SteadColors.bg)
            .onChange(of: controller.viewedText) { _, _ in
                if !lines.isEmpty {
                    proxy.scrollTo("engine-log-bottom", anchor: .bottom)
                }
            }
            .onAppear {
                if !lines.isEmpty {
                    DispatchQueue.main.async {
                        proxy.scrollTo("engine-log-bottom", anchor: .bottom)
                    }
                }
            }
        }
        .navigationTitle("Журнал ядра")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if inSheet {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Закрыть") { dismiss() }
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button("Текущий запуск") { controller.viewSession(nil) }
                    ForEach(controller.sessions) { session in
                        Button(Self.sessionTitle(session)) { controller.viewSession(session.url) }
                    }
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                Button {
                    controller.copyViewed()
                } label: {
                    Image(systemName: controller.copied ? "checkmark" : "doc.on.doc")
                }
                .accessibilityLabel("Копировать журнал")
            }
        }
    }

    private static func sessionTitle(_ session: SessionSummary) -> String {
        formatter.string(from: session.startedAt)
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM HH:mm:ss"
        return formatter
    }()
}

/// Лог контейнера из Docker (stdout+stderr), обновляется, пока лист открыт.
struct ContainerLogsSheet: View {
    @EnvironmentObject private var controller: EngineController

    private var containerLines: [String] {
        let all = controller.containerLogsText
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        if all.count <= 600 { return all }
        return Array(all.suffix(600))
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if controller.containerLogsLoading {
                            ProgressView("Читаю лог…")
                        }
                        if let error = controller.containerLogsError {
                            Text(error)
                                .font(SteadFont.caption)
                                .foregroundStyle(SteadColors.orange)
                        }
                        if !controller.containerLogsLoading || !controller.containerLogsText.isEmpty {
                            LazyVStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(containerLines.enumerated()), id: \.offset) { _, line in
                                    LogRowView(line: line)
                                }
                            }
                            Color.clear.frame(height: 1).id("container-log-bottom")
                        }
                    }
                    .padding(14)
                }
                .background(SteadColors.bg)
                .onChange(of: controller.containerLogsText) { _, _ in
                    guard controller.containerLogsVisible else { return }
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("container-log-bottom", anchor: .bottom)
                    }
                }
            }
            .navigationTitle(controller.containerLogsTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { controller.containerLogsVisible = false }
                }
            }
        }
    }
}
