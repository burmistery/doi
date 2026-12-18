import SwiftUI
import SteadCore

// Экран «Ядро» (макет 5.9): состояние ядра, включение/выключение, память и
// процессоры (пока автоматические — как в конфигурации) и журнал ядра.

struct EngineSettingsScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var path: [AppRoute]
    @State private var browser: BrowserTarget?

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                statusCard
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

                PlainSectionLabel(text: "Управление")
                VStack(spacing: 0) {
                    Button {
                        controller.toggleVM()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: controller.status.isReady ? Glyph.stop.systemName : Glyph.play.systemName)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(controller.status.isReady ? SteadColors.red : SteadColors.green)
                                .frame(width: 26)
                            Text(controller.status.isReady ? "Выключить ядро" : "Включить ядро")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(SteadColors.label)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 13)
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!controller.canToggleVM)
                    ListDivider()
                    Button {
                        path.append(.engineLog)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "doc.text")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(SteadColors.label2)
                                .frame(width: 26)
                            Text("Журнал ядра")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(SteadColors.label)
                            Spacer()
                            Image(systemName: Glyph.chev.systemName)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(SteadColors.label3)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 13)
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    ListDivider()
                    Button {
                        path.append(.diagnostics)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: Glyph.gear.systemName)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(SteadColors.label2)
                                .frame(width: 26)
                            Text("Обслуживание и диагностика")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(SteadColors.label)
                            Spacer()
                            Image(systemName: Glyph.chev.systemName)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(SteadColors.label3)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 13)
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .steadCard()

                if let error = controller.operationError, !error.isEmpty {
                    Text(error)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 12)
                        .padding(.horizontal, 4)
                }

                if !controller.status.detail.isEmpty {
                    Text(controller.status.detail)
                        .font(SteadFont.small)
                        .foregroundStyle(SteadColors.label3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 12)
                        .padding(.horizontal, 4)
                }
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
        .navigationTitle("Ядро")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var plannedMemoryText: String {
        let megabytes = controller.plannedMemoryMB > 0 ? controller.plannedMemoryMB : SteadConfig.VM.memoryMB
        if megabytes % 1024 == 0 { return "Автоматически · \(megabytes / 1024) ГБ" }
        return String(format: "Автоматически · %.1f ГБ", Double(megabytes) / 1024.0)
    }

    private var plannedCPUsText: String {
        let cpus = controller.plannedCPUs > 0 ? controller.plannedCPUs : SteadConfig.VM.cpus
        return "Автоматически · \(cpus) ядра"
    }

    private var plannedSwapText: String {
        let megabytes = controller.swapMB
        guard megabytes > 0 else { return "Автоматически" }
        if megabytes % 1024 == 0 { return "Автоматически · \(megabytes / 1024) ГБ" }
        return String(format: "Автоматически · %.1f ГБ", Double(megabytes) / 1024.0)
    }

    private var memoryText: String {
        let megabytes = SteadConfig.VM.memoryMB
        if megabytes % 1024 == 0 { return "\(megabytes / 1024) ГБ" }
        return String(format: "%.1f ГБ", Double(megabytes) / 1024.0)
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                StatusDot(state: engineDot, size: 12)
                VStack(alignment: .leading, spacing: 2) {
                    Text(engineTitle)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(SteadColors.label)
                    Text(engineSubtitle)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                }
                Spacer(minLength: 0)
            }
            if controller.status.isBusy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(controller.operationStage.isEmpty ? "Подождите…" : controller.operationStage)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                    Spacer()
                }
            }
        }
        .padding(16)
        .steadCard()
        .padding(.top, 12)
    }

    private var engineDot: StatusDot.State {
        switch controller.status.indicator {
        case .idle: return .off
        case .busy: return .busy
        case .ready: return .ok
        case .failed: return .error
        }
    }

    private var engineTitle: String {
        switch controller.status.phase {
        case .ready: return "Ядро работает"
        case .idle: return "Ядро выключено"
        case .failed: return "Ядро не запустилось"
        default: return "Ядро запускается"
        }
    }

    private var engineSubtitle: String {
        switch controller.status.phase {
        case .ready:
            let active = controller.containerRows.filter { $0.isRunning }.count
            return "Docker 27 · приложений запущено: \(active)"
        case .idle:
            return "Приложения запустятся после включения ядра"
        default:
            return controller.status.detail
        }
    }
}
