import SwiftUI
import SteadCore
import DockerAPIKit

// Обслуживание и диагностика ядра: системная информация, занятое место,
// журналы, отчёт об ошибке (zip + нативное «Поделиться»), пересоздание снимка
// ядра, сброс и расширение диска данных.

struct DiagnosticsScreen: View {
    @EnvironmentObject private var controller: EngineController

    @State private var logInfo: DockerLogStorage?
    @State private var logError: String?
    @State private var retentionDays = 14
    @State private var maxTotalGB = 0
    @State private var logBusy = false
    @State private var confirmReset = false
    @State private var confirmSnapshot = false
    @State private var showExtend = false
    @State private var actionNote: String?
    @State private var actionError: String?

    private let dayChoices = [1, 3, 7, 14, 30, 90]
    private let sizeChoices = [0, 1, 4, 16]

    private var engineReady: Bool { controller.status.isReady }

    private var currentDiskGB: Int {
        let bytes = controller.dataDiskSizeBytes
        guard bytes > 0 else { return 0 }
        return Int((Double(bytes) / Double(1024 * 1024 * 1024)).rounded(.up))
    }

    private var extendChoices: [Int] {
        let base = max(currentDiskGB, 0)
        return [base + 1, base + 2, base + 4, base + 8, base + 16, base + 32]
            .filter { $0 <= 4096 }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if let message = actionNote, !message.isEmpty {
                    InfoNote(text: message).padding(.top, 12)
                }
                if let error = actionError ?? controller.diagnosticsError ?? controller.dataDiskResizeError,
                   !error.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Text(error)
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.red)
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                        Button("Скрыть") {
                            actionError = nil
                            controller.clearDiagnosticsBundle()
                        }
                        .font(SteadFont.caption)
                    }
                    .padding(12)
                    .steadCard()
                    .padding(.top, 10)
                }

                systemSection
                diskSection
                logsSection
                reportSection
                maintenanceSection

                if !engineReady {
                    Text("Ядро недоступно — часть разделов пока не работает")
                        .font(SteadFont.small)
                        .foregroundStyle(SteadColors.label3)
                        .padding(.top, 16)
                }
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
        .navigationTitle("Обслуживание")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await controller.loadSystemInfo()
            await controller.loadDiskUsage()
            await loadLogs()
            let size = controller.dataDiskSizeBytes
            if size > 0 {
                        actionNote = loc("Размер диска данных: %@", SteadFormat.bytes(size))
            }
        }
        .refreshable {
            await controller.loadSystemInfo()
            await controller.loadDiskUsage()
            await loadLogs()
        }
        .confirmationDialog("Пересоздать снимок ядра?", isPresented: $confirmSnapshot, titleVisibility: .visible) {
            Button("Пересоздать", role: .destructive) { runSnapshot() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Ядро остановится, текущий снимок будет удалён и собран заново. Приложения и данные сохранятся.")
        }
        .confirmationDialog("Сбросить ядро?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Сбросить", role: .destructive) { runReset() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Ядро остановится и запустится заново с чистым снимком. Приложения и данные сохранятся.")
        }
        .confirmationDialog("Увеличить диск данных?", isPresented: $showExtend, titleVisibility: .visible) {
            ForEach(extendChoices, id: \.self) { size in
                Button("До \(size) ГБ") { runExtend(size) }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Ядро остановится, диск будет увеличен, и ядро запустится снова. Свободное место на диске: \(SteadFormat.bytes(controller.dataDiskSizeBytes))")
        }
    }

    // MARK: Система

    private var systemSection: some View {
        Group {
            PlainSectionLabel(text: "Система")
            VStack(spacing: 0) {
                if controller.systemInfoLoading && controller.systemInfo == nil {
                    loadingRow("Читаю сведения о системе…")
                } else if let info = controller.systemInfo {
                    KeyValueRow(key: "Ядро", value: info.serverVersion)
                    ListDivider()
                    KeyValueRow(key: "Система", value: "\(info.operatingSystem) · \(info.architecture)")
                    ListDivider()
                    KeyValueRow(key: "Процессоры", value: "\(info.ncpu)")
                    ListDivider()
                    KeyValueRow(key: "Память", value: SteadFormat.bytes(Int64(info.memTotal)))
                    ListDivider()
                    KeyValueRow(key: "Приложения", value: loc("%lld работают · %lld остановлены", info.containersRunning, info.containersStopped))
                    ListDivider()
                    KeyValueRow(key: "Образы", value: "\(info.images)")
                    ListDivider()
                    KeyValueRow(key: "Диск данных", value: controller.dataDiskSizeBytes > 0 ? SteadFormat.bytes(controller.dataDiskSizeBytes) : "—")
                } else if let error = controller.systemInfoError, !error.isEmpty {
                    errorRow(error)
                } else {
                    passiveRow("Ядро недоступно")
                }
            }
            .steadCard()
        }
    }

    // MARK: Диск

    private var diskSection: some View {
        Group {
            PlainSectionLabel(text: "Занятое место")
            VStack(spacing: 0) {
                if controller.diskUsageLoading && controller.diskUsage == nil {
                    loadingRow("Считаю занятое место…")
                } else if let usage = controller.diskUsage {
                    KeyValueRow(key: "Образы", value: "\(usage.images.count) · \(SteadFormat.bytes(usage.layersSize))")
                    ListDivider()
                    KeyValueRow(key: "Приложения", value: "\(usage.containers.count)")
                    ListDivider()
                    KeyValueRow(key: "Тома", value: "\(usage.volumes.count) · \(SteadFormat.bytes(usage.volumes.reduce(0) { $0 + $1.sizeBytes }))")
                    ListDivider()
                    KeyValueRow(key: "Свободно на диске данных", value: freeSpaceText(usage))
                } else if let error = controller.diskUsageError, !error.isEmpty {
                    errorRow(error)
                } else {
                    passiveRow("Ядро недоступно")
                }
                ListDivider()
                Button {
                    showExtend = true
                } label: {
                    actionRow(
                        title: "Увеличить диск данных",
                        glyph: "arrow.up.right.square",
                        tint: SteadColors.blue,
                        subtitle: controller.dataDiskSizeBytes > 0 ? "сейчас \(SteadFormat.bytes(controller.dataDiskSizeBytes))" : nil,
                        busy: controller.dataDiskResizeActive
                    )
                }
                .buttonStyle(.plain)
                .disabled(controller.dataDiskResizeActive || currentDiskGB == 0 || currentDiskGB >= 4096 || !controller.canLocalOperate)
            }
            .steadCard()
        }
    }

    private func freeSpaceText(_ usage: DockerDiskUsage) -> String {
        guard controller.dataDiskSizeBytes > 0 else { return "—" }
        let used = usage.layersSize
        let free = max(0, controller.dataDiskSizeBytes - used)
        return SteadFormat.bytes(free)
    }

    // MARK: Журналы

    private var logsSection: some View {
        Group {
            PlainSectionLabel(text: "Журналы приложений")
            VStack(spacing: 0) {
                if let info = logInfo {
                    KeyValueRow(key: "Занято", value: loc("%@ · сессий: %lld", SteadFormat.bytes(info.totalBytes), info.sessionCount))
                    ListDivider()
                    HStack {
                        Text("Хранить")
                            .font(SteadFont.body)
                            .foregroundStyle(SteadColors.label)
                        Spacer()
                        Picker("Хранить", selection: $retentionDays) {
                            ForEach(dayChoices, id: \.self) { days in
                                Text(daysText(days)).tag(days)
                            }
                        }
                        .pickerStyle(.menu)
                        .disabled(logBusy || !engineReady)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 48)
                    ListDivider()
                    HStack {
                        Text("Общий лимит")
                            .font(SteadFont.body)
                            .foregroundStyle(SteadColors.label)
                        Spacer()
                        Picker("Общий лимит", selection: $maxTotalGB) {
                            ForEach(sizeChoices, id: \.self) { gb in
                                Text(gb == 0 ? "Без лимита" : "\(gb) ГБ").tag(gb)
                            }
                        }
                        .pickerStyle(.menu)
                        .disabled(logBusy || !engineReady)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 48)
                    ListDivider()
                    Button {
                        applyLogs()
                    } label: {
                        actionRow(
                            title: "Сохранить настройки журналов",
                            glyph: Glyph.check.systemName,
                            tint: SteadColors.blue,
                            subtitle: nil,
                            busy: logBusy
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(logBusy || !engineReady)
                    ListDivider()
                    Button {
                        pruneLogs()
                    } label: {
                        actionRow(
                            title: "Очистить журналы сейчас",
                            glyph: Glyph.trash.systemName,
                            tint: SteadColors.orange,
                            subtitle: nil,
                            busy: logBusy
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(logBusy || !engineReady)
                } else if let logError, !logError.isEmpty {
                    errorRow(logError)
                } else if engineReady {
                    loadingRow("Читаю журналы…")
                } else {
                    passiveRow("Ядро недоступно")
                }
            }
            .steadCard()
        }
    }

    private func daysText(_ days: Int) -> String {
        if days == 1 { return loc("1 день") }
        if [2, 3, 4].contains(days % 10) && ![12, 13, 14].contains(days % 100) { return loc("%lld дня", days) }
        return loc("%lld дней", days)
    }

    private func loadLogs() async {
        guard engineReady else { return }
        do {
            let info = try await controller.logStorage()
            logInfo = info
            logError = nil
            if dayChoices.contains(info.retentionDays) { retentionDays = info.retentionDays }
            let gb = Int((Double(info.maxTotalBytes) / Double(1024 * 1024 * 1024)).rounded())
            maxTotalGB = sizeChoices.contains(gb) ? gb : (info.maxTotalBytes == 0 ? 0 : 1)
        } catch {
            logError = (error as? DockerClientError)?.description ?? error.localizedDescription
        }
    }

    private func applyLogs() {
        logBusy = true
        logError = nil
        Task {
            do {
                let info = try await controller.updateLogRetention(
                    retentionDays: retentionDays,
                    maxTotalBytes: Int64(maxTotalGB) * 1024 * 1024 * 1024
                )
                logInfo = info
                actionNote = "Настройки журналов сохранены"
            } catch {
                logError = (error as? DockerClientError)?.description ?? error.localizedDescription
            }
            logBusy = false
        }
    }

    private func pruneLogs() {
        logBusy = true
        logError = nil
        Task {
            do {
                let info = try await controller.pruneLogsNow()
                logInfo = info
                actionNote = "Журналы очищены"
            } catch {
                logError = (error as? DockerClientError)?.description ?? error.localizedDescription
            }
            logBusy = false
        }
    }

    // MARK: Отчёт

    private var reportSection: some View {
        Group {
            PlainSectionLabel(text: "Отчёт об ошибке")
            VStack(spacing: 0) {
                Button {
                    actionError = nil
                    actionNote = nil
                    if let url = controller.makeDiagnosticsBundle() {
                        actionNote = loc("Отчёт готов: %@", url.lastPathComponent)
                    }
                } label: {
                    actionRow(
                        title: "Собрать отчёт",
                        glyph: Glyph.doc.systemName,
                        tint: SteadColors.indigo,
                        subtitle: "журналы ядра и состояние",
                        busy: controller.diagnosticsBuilding
                    )
                }
                .buttonStyle(.plain)
                .disabled(controller.diagnosticsBuilding)
                if let url = controller.diagnosticsBundleURL {
                    ListDivider()
                    ShareLink(item: url) {
                        HStack(spacing: 12) {
                            Image(systemName: Glyph.share.systemName)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(SteadColors.blue)
                                .frame(width: 26)
                            Text("Отправить отчёт…")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(SteadColors.label)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 13)
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                }
            }
            .steadCard()
        }
    }

    // MARK: Обслуживание ядра

    private var maintenanceSection: some View {
        Group {
            PlainSectionLabel(text: "Ядро")
            VStack(spacing: 0) {
                Button {
                    actionError = nil
                    Task {
                        if let error = await controller.restartEngine(), !error.isEmpty {
                            actionError = error
                        } else {
                            actionNote = "Ядро перезапущено"
                        }
                    }
                } label: {
                    actionRow(
                        title: "Перезапустить ядро",
                        glyph: Glyph.refresh.systemName,
                        tint: SteadColors.blue,
                        subtitle: nil,
                        busy: controller.status.isBusy || controller.engineResetActive
                    )
                }
                .buttonStyle(.plain)
                .disabled(controller.status.isBusy || controller.operationBusy || controller.engineResetActive)
                ListDivider()
                Button {
                    confirmSnapshot = true
                } label: {
                    actionRow(
                        title: "Пересоздать снимок ядра",
                        glyph: "camera.metering.unknown",
                        tint: SteadColors.orange,
                        subtitle: nil,
                        busy: controller.engineResetActive
                    )
                }
                .buttonStyle(.plain)
                .disabled(controller.engineResetActive || controller.operationBusy)
                ListDivider()
                Button(role: .destructive) {
                    confirmReset = true
                } label: {
                    actionRow(
                        title: "Сбросить ядро",
                        glyph: Glyph.trash.systemName,
                        tint: SteadColors.red,
                        subtitle: nil,
                        busy: controller.engineResetActive
                    )
                }
                .buttonStyle(.plain)
                .disabled(controller.engineResetActive || controller.operationBusy)
            }
            .steadCard()
        }
    }

    // MARK: Действия

    private func runSnapshot() {
        actionError = nil
        actionNote = nil
        Task {
            if let error = await controller.recreateGoldenSnapshot(), !error.isEmpty {
                actionError = error
            } else {
                actionNote = "Снимок ядра пересоздан"
            }
        }
    }

    private func runReset() {
        actionError = nil
        actionNote = nil
        Task {
            if let error = await controller.resetEngine(), !error.isEmpty {
                actionError = error
            } else {
                actionNote = "Ядро сброшено"
            }
        }
    }

    private func runExtend(_ size: Int) {
        actionError = nil
        actionNote = nil
        Task {
            if let error = await controller.extendDataDisk(toGB: size), !error.isEmpty {
                actionError = error
            } else {
                actionNote = loc("Диск данных увеличен до %lld ГБ", size)
            }
        }
    }

    // MARK: Строки

    private func loadingRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(loc(text))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.label2)
            Spacer()
        }
        .padding(14)
    }

    private func passiveRow(_ text: String) -> some View {
        HStack {
            Text(loc(text))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.label2)
            Spacer()
        }
        .padding(14)
    }

    private func errorRow(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(loc(text))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.red)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(14)
    }

    private func actionRow(title: String, glyph: String, tint: Color, subtitle: String?, busy: Bool) -> some View {
        HStack(spacing: 12) {
            if busy {
                ProgressView().controlSize(.small).frame(width: 26)
            } else {
                Image(systemName: glyph)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 26)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(loc(title))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(SteadColors.label)
                if let subtitle, !subtitle.isEmpty {
                    Text(loc(subtitle))
                        .font(SteadFont.small)
                        .foregroundStyle(SteadColors.label2)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }
}
