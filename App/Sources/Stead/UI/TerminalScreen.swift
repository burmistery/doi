import SwiftUI
import SteadCore

// Терминал контейнера (макет 5.14 `s-terminal`): вывод exec-сессии, поле ввода,
// быстрые команды и очистка. Работает через startTerminal/sendTerminalInput.

struct TerminalScreen: View {
    @EnvironmentObject private var controller: EngineController
    let itemID: String
    @Binding var path: [AppRoute]

    @State private var input = ""
    @FocusState private var focused: Bool
    @State private var started = false

    private var row: ContainerRow? {
        controller.containerRows.first { $0.id == itemID }
    }

    private var title: String {
        if case .some(let row) = row {
            let local = row.localID.flatMap { id in controller.localContainers.first { $0.id == id } }
            return AppCatalog.displayName(name: row.displayName, image: row.image, labels: local?.labels ?? [:])
        }
        return "Терминал"
    }

    private var isRunning: Bool { row?.isRunning ?? false }

    private static let quickCommands = ["ls", "df -h", "ps", "env", "top", "sh"]

    var body: some View {
        VStack(spacing: 0) {
            outputArea
            quickBar
            inputBar
        }
        .background(SteadColors.bg)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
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

    private var quickBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(TerminalScreen.quickCommands, id: \.self) { command in
                    Button(command) {
                        Task { await run(command) }
                    }
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(SteadColors.label)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(SteadColors.bg3, in: Capsule())
                    .buttonStyle(.plain)
                    .disabled(!controller.terminalRunning)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(SteadColors.bg2)
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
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
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(SteadColors.searchField, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .disabled(!controller.terminalRunning)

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
        let patterns = [
            "\u{1B}\\[[0-9;?]*[ -/]*[@-~]",
            "\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)",
            "\u{1B}[@-Z\\\\-_]",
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
            Text(text)
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.label2)
            Spacer(minLength: 0)
        }
        .padding(12)
        .steadCard()
    }
}
