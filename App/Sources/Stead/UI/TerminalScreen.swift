import SwiftUI
import SteadCore

// Терминал контейнера (макет 5.14 `s-terminal`): вывод exec-сессии и ввод.
// Все контейнеры интерактивные: exec всегда запрашивает TTY. Клавиатурная
// панель как в Termius: Esc, Tab, Ctrl, Alt, стрелки и буквы для модификаторов.
// Таб-бар на экране терминала скрыт, чтобы поле ввода не наезжало на него.

struct TerminalScreen: View {
    @EnvironmentObject private var controller: EngineController
    let itemID: String
    @Binding var path: [AppRoute]

    @State private var input = ""
    @FocusState private var focused: Bool
    @State private var started = false
    @State private var ctrlActive = false
    @State private var altActive = false

    private var row: ContainerRow? {
        controller.containerRows.first { $0.id == itemID }
    }

    private var title: String {
        if case .some(let row) = row {
            let local = row.localID.flatMap { id in controller.localContainers.first { $0.id == id } }
            return AppCatalog.displayName(name: row.displayName, image: row.image, labels: local?.labels ?? [:])
        }
        return loc("Терминал")
    }

    private var isRunning: Bool {
        guard let row else { return false }
        return controller.appItem(for: row).isRunning
    }

    var body: some View {
        VStack(spacing: 0) {
            outputArea
            keyBar
            if ctrlActive || altActive { modifierLetters }
            inputBar
        }
        .background(SteadColors.bg)
        .navigationTitle(loc(title))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    controller.clearTerminal()
                } label: {
                    Image(systemName: "eraser")
                }
                .disabled(controller.terminalOutput.isEmpty)
                .accessibilityLabel("Очистить")
            }
        }
        .task {
            guard !started, let row, row.isRunning else { return }
            started = true
            _ = await controller.startTerminal(for: row)
            focused = true
        }
        .onDisappear {
            controller.closeTerminal()
        }
    }

    private var outputArea: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let row, !row.isRunning {
                        InfoNote(text: "Приложение остановлено — запустите его, чтобы работать в терминале.")
                    } else if let error = controller.terminalError, !error.isEmpty {
                        Text(error)
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.red)
                            .textSelection(.enabled)
                    } else if !controller.terminalActive && controller.terminalOutput.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Запускаю терминал…")
                                .font(SteadFont.caption)
                                .foregroundStyle(SteadColors.label2)
                        }
                    }
                    let text = TerminalScreen.cleanOutput(controller.terminalOutput)
                    if !text.isEmpty {
                        Text(text)
                            .font(SteadFont.monoSmall)
                            .foregroundStyle(SteadColors.label)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let code = controller.terminalExitCode, !controller.terminalRunning {
                        Text("Сеанс завершён · код \(code)")
                            .font(SteadFont.small)
                            .foregroundStyle(SteadColors.label2)
                    }
                    Color.clear.frame(height: 1).id("terminal-bottom")
                }
                .padding(14)
            }
            .background(Color(hex: 0x08090b))
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: controller.terminalOutput) { _, _ in
                proxy.scrollTo("terminal-bottom", anchor: .bottom)
            }
            .onTapGesture { focused = false }
        }
    }

    // MARK: - Клавиатурная панель (Termius)

    private var keyBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                key("esc") { send("\u{1B}") }
                key("tab") { send("\t") }
                modifierKey("ctrl", active: $ctrlActive)
                modifierKey("alt", active: $altActive)
                key("←") { send("\u{1B}[D") }
                key("↓") { send("\u{1B}[B") }
                key("↑") { send("\u{1B}[A") }
                key("→") { send("\u{1B}[C") }
                key("⌫") { send("\u{7F}") }
                key("|") { send("|") }
                key("/") { send("/") }
                key("-") { send("-") }
                key("~") { send("~") }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
        .background(SteadColors.bg2)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.06)).frame(height: 0.5)
        }
    }

    private var modifierLetters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ"), id: \.self) { ch in
                    Button {
                        let upper = String(ch)
                        if ctrlActive, let scalar = upper.unicodeScalars.first {
                            let code = Int(scalar.value) - 64
                            if code >= 1, let u = UnicodeScalar(code) {
                                send(String(Character(u)))
                            }
                        } else {
                            send("\u{1B}" + upper.lowercased())
                        }
                        ctrlActive = false
                        altActive = false
                    } label: {
                        Text(String(ch))
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(SteadColors.label)
                            .frame(width: 28, height: 30)
                            .background(SteadColors.bg3, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(SteadColors.bg3.opacity(0.55))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.06)).frame(height: 0.5)
        }
    }

    private func key(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(controller.terminalRunning ? SteadColors.label : SteadColors.label3)
                .padding(.horizontal, 9)
                .frame(minWidth: 34, minHeight: 30)
                .background(SteadColors.bg3, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!controller.terminalRunning)
    }

    private func modifierKey(_ label: String, active: Binding<Bool>) -> some View {
        Button {
            let next = !active.wrappedValue
            ctrlActive = false
            altActive = false
            active.wrappedValue = next
        } label: {
            Text(label)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(active.wrappedValue ? .white : SteadColors.label)
                .padding(.horizontal, 9)
                .frame(minWidth: 40, minHeight: 30)
                .background(
                    active.wrappedValue ? SteadColors.blue : SteadColors.bg3,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .disabled(!controller.terminalRunning)
    }

    private func send(_ text: String) {
        guard controller.terminalRunning else { return }
        Haptics.tap()
        Task { _ = await controller.sendTerminalInput(text) }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Text("$")
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .foregroundStyle(SteadColors.green)
                TextField("Команда", text: $input)
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(SteadColors.label)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.send)
                    .focused($focused)
                    .onSubmit {
                        let value = input
                        input = ""
                        Task { await run(value) }
                    }
                    .disabled(!controller.terminalRunning)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(SteadColors.searchField, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            Button {
                let value = input
                input = ""
                Task { await run(value) }
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(
                        (controller.terminalRunning && !input.isEmpty) ? SteadColors.blue : SteadColors.bg4,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .disabled(!controller.terminalRunning || input.isEmpty)
            .accessibilityLabel("Отправить")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(SteadColors.bg2)
    }

    private func run(_ text: String) async {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        // Сервер TTY ждёт Enter: отправляем строку с переводом строки.
        _ = await controller.sendTerminalInput(clean + "\n")
    }

    /// Убрать escape-последовательности терминала, оставив читаемый текст.
    static func cleanOutput(_ raw: String) -> String {
        var text = raw
        // CSI/OSC и прочие ESC-последовательности.
        let esc = "\u{1B}"
        let patterns = [
            esc + "\\[[0-9;?]*[ -/]*[@-~]",
            esc + "\\][^\u{07}" + esc + "]*(?:\u{07}|" + esc + "\\\\)",
            esc + "[@-Z\\\\-_]",
            "\\r(?!\\n)"
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        }
        return text
    }
}

/// Короткая поясняющая строка состояния на экране (не подсказка внизу).
struct InfoNote: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: Glyph.info.systemName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SteadColors.orange)
            Text(loc(text))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.label2)
            Spacer(minLength: 0)
        }
        .padding(12)
        .steadCard()
    }
}
