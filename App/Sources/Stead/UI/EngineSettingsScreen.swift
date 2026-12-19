import SwiftUI
import SteadCore

// Экран «Docker» (макет `s-enginesettings`): состояние с индикатором,
// включение/перезапуск, журнал, ресурсы и версия с гостевой системой.
// Слово «выключено» не пишем — состояние показывает индикатор.

struct EngineSettingsScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var path: [AppRoute]
    @State private var restartBusy = false
    @State private var actionNote: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                statusCard
                if let error = controller.operationError, !error.isEmpty {
                    Text(error)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 10)
                        .padding(.horizontal, 4)
                }
                if let actionNote {
                    Text(loc(actionNote))
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 10)
                        .padding(.horizontal, 4)
                }

                PlainSectionLabel(text: "Ресурсы")
                VStack(spacing: 0) {
                    KeyValueRow(key: "Память", value: plannedMemoryText)
                    ListDivider()
                    KeyValueRow(key: "Процессоры", value: plannedCPUsText)
                    ListDivider()
                    KeyValueRow(key: "Файл подкачки", value: plannedSwapText)
                    ListDivider()
                    KeyValueRow(key: "Диск данных", value: controller.dataDiskSizeBytes > 0 ? SteadFormat.bytes(controller.dataDiskSizeBytes) : "—")
                }
                .steadCard()

                PlainSectionLabel(text: "Журналы")
                VStack(spacing: 0) {
                    Button {
                        path.append(.engineLog)
                    } label: {
                        TiledRow(glyph: .doc, tint: .gray, title: "Журнал ядра", subtitle: "", chevron: true) { EmptyView() }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    ListDivider()
                    Button {
                        path.append(.diagnostics)
                    } label: {
                        TiledRow(glyph: .gear, tint: .gray, title: "Обслуживание и диагностика", subtitle: "", chevron: true) { EmptyView() }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .steadCard()

                Text("Stead \(AppInfo.version) · \(AppInfo.guestOS)")
                    .font(SteadFont.small)
                    .foregroundStyle(SteadColors.label3)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 18)
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
        .navigationTitle("Ядро")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshSnapshotText() }
    }

    private func refreshSnapshotText() {}

    private var statusDot: StatusDot.State {
        switch controller.status.indicator {
        case .idle: return .off
        case .busy: return .busy
        case .ready: return .ok
        case .failed: return .error
        }
    }

    /// Заголовок состояния: при выключенном Docker — только название и
    /// индикатор, без слова «выключено».
    private var statusTitle: String {
        switch controller.status.phase {
        case .ready: return loc("Работает")
        case .preparing, .restoring, .booting, .waitingDocker, .savingGolden: return loc("Запускается")
        case .failed: return loc("Не запустился")
        case .idle: return loc("Ядро")
        }
    }

    private var statusSubtitle: String {
        switch controller.status.phase {
        case .ready:
            let active = controller.containerRows.filter { $0.isRunning }.count
            let source: String
            switch controller.status.source {
            case .golden: source = loc("из снимка")
            case .cold: source = loc("с нуля")
            default: source = "Docker Engine 27"
            }
            return active == 0
                ? "\(source) · \(loc("приложений не запущено"))"
                : "\(source) · \(loc("приложений запущено: %lld", active))"
        case .idle:
            return ""
        default:
            return controller.status.detail.isEmpty ? (controller.operationStage.isEmpty ? loc("Подождите…") : controller.operationStage) : controller.status.detail
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                GlyphTile(glyph: .box, tint: controller.status.isReady ? .green : .gray, size: .md)
                VStack(alignment: .leading, spacing: 2) {
                    Text(loc(statusTitle))
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(SteadColors.label)
                    if !statusSubtitle.isEmpty {
                        Text(loc(statusSubtitle))
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                StatusDot(state: statusDot, size: 12)
            }
            if controller.status.isBusy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(controller.operationStage.isEmpty ? "Подождите…" : controller.operationStage)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                    Spacer()
                }
                .padding(.top, 12)
            }
            if !controller.status.isReady && !controller.status.isBusy {
                Button {
                    Haptics.tap()
                    controller.toggleVM()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: Glyph.play.systemName)
                            .font(.system(size: 13, weight: .semibold))
                        Text("Включить ядро")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle(tint: SteadColors.green))
                .disabled(!controller.canToggleVM)
                .padding(.top, 12)
            } else if controller.status.isReady {
                HStack(spacing: 8) {
                    Button {
                        restart()
                    } label: {
                        HStack(spacing: 6) {
                            if restartBusy {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: Glyph.refresh.systemName)
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            Text("Перезапустить")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(restartBusy || !controller.canToggleVM)

                    Button {
                        path.append(.engineLog)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: Glyph.doc.systemName)
                                .font(.system(size: 13, weight: .semibold))
                            Text("Журнал")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryButtonStyle())
                }
                .padding(.top, 12)
            }
        }
        .padding(16)
        .steadCard()
        .padding(.top, 12)
    }

    private func restart() {
        restartBusy = true
        actionNote = nil
        Task { @MainActor in
            let error = await controller.restartEngine()
            restartBusy = false
            if let error, !error.isEmpty {
                actionNote = error
            } else {
                actionNote = "Ядро перезапущено"
            }
        }
    }

    private var plannedMemoryText: String {
        let megabytes = controller.plannedMemoryMB > 0 ? controller.plannedMemoryMB : SteadConfig.VM.memoryMB
        if megabytes % 1024 == 0 { return loc("Автоматически · %lld ГБ", megabytes / 1024) }
        return loc("Автоматически · %.1f ГБ", Double(megabytes) / 1024.0)
    }

    private var plannedCPUsText: String {
        let cpus = controller.plannedCPUs > 0 ? controller.plannedCPUs : SteadConfig.VM.cpus
        return loc("Автоматически · все ядра телефона (%lld)", cpus)
    }

    private var plannedSwapText: String {
        let megabytes = controller.swapMB
        guard megabytes > 0 else { return loc("Автоматически") }
        if megabytes % 1024 == 0 { return loc("Автоматически · %lld ГБ", megabytes / 1024) }
        return loc("Автоматически · %.1f ГБ", Double(megabytes) / 1024.0)
    }
}
