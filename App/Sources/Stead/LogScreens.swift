// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SteadCore
import SwiftUI
import UIKit

/// Экран «Логи»: журнал движка по номерам запусков.
///
/// Сделан для разбора, а не для красоты: по умолчанию виден только текущий
/// запуск, экран открывается на последней строке, старые запуски — рядом и с
/// датами. Строки несут номер запуска и время, поэтому скопированный кусок
/// остаётся понятным вне приложения.
struct LogsScreen: View {
    @Environment(AppModel.self) private var model

    /// Какой запуск смотрим. `nil` — текущий (он же первый в списке).
    @State private var selectedRun: Int?
    @State private var filter = LogFilter()
    @State private var lines: [String] = []
    @State private var follow = true
    @State private var showDetails = false
    @State private var showingClearConfirmation = false
    @State private var copied = false
    /// Что уже прочитано с диска: перечитываем файл, только когда он вырос
    /// (или по кнопке), а не каждые 1,5 с впустую.
    @State private var loadedRun: Int?
    @State private var loadedBytes: Int?

    private var shownRunID: Int? {
        if let selectedRun, model.runLog.run(id: selectedRun) != nil { return selectedRun }
        return model.runLog.currentRunID ?? model.runLog.runs.first?.id
    }

    private var shownRun: RunLogEntry? {
        shownRunID.flatMap { model.runLog.run(id: $0) }
    }

    private var visible: [String] { filter.apply(to: lines) }

    /// Строки для первого плана и «Подробности» (код, улика, деталь записи).
    ///
    /// ADR 0006: в журнале человек читает, что произошло, без кодов — они
    /// лежат под раскрытием, но из копии журнала не пропадают.
    private var split: (summary: [String], details: [String]) { RunRecord.split(visible) }

    private var previousRuns: [RunLogEntry] {
        model.runLog.runs.filter { $0.id != model.runLog.currentRunID }
    }

    var body: some View {
        VStack(spacing: 0) {
            runPicker
            if model.runLog.isEmpty {
                emptyState
            } else {
                filterBar
                Divider()
                logList
            }
        }
        .navigationTitle(L("diagnostics.logs"))
        .navigationBarTitleDisplayMode(.inline)
        // Поиск — системный: `.searchable` даёт поле в панели навигации, крестик
        // очистки, озвучку и поведение как в остальных iOS-приложениях. Своя
        // строка «лупа + TextField + крестик» повторяла это вручную.
        .searchable(
            text: $filter.query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: L("logs.search.prompt")
        )
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    refresh(force: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel(L("logs.reload.a11y"))
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(role: .destructive) {
                        showingClearConfirmation = true
                    } label: {
                        Label(L("logs.clear.all.menu"), systemImage: "trash")
                    }
                    .disabled(model.runLog.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel(L("common.more"))
            }
        }
        .confirmationDialog(
            L("logs.clear.all.confirm"),
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button(L("logs.clear.all.action"), role: .destructive) {
                model.clearAllLogs()
                selectedRun = nil
                lines = []
                refresh()
            }
            Button(L("common.cancel"), role: .cancel) {}
        } message: {
            Text(L("logs.clear.all.hint"))
        }
        // Журнал растёт, пока среда работает: подтягиваем хвост, не дёргая
        // экран — прокрутка следует за концом только если человек внизу.
        .task(id: shownRunID) {
            refresh()
            // Опроса нет только у пустого экрана: список запусков тоже должен
            // обновляться, поэтому закрытый запуск перечитывается так же.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                if Task.isCancelled { return }
                refresh()
            }
        }
        .onChange(of: filter) { _, _ in
            // После фильтра экран снова показывает конец: иначе человек ищет
            // «error» и видит пустоту выше найденных строк.
            follow = true
        }
    }

    // MARK: - Выбор запуска

    private var runPicker: some View {
        HStack(spacing: 8) {
            Menu {
                if let id = model.runLog.currentRunID, let run = model.runLog.run(id: id) {
                    Button {
                        selectedRun = nil
                        follow = true
                    } label: {
                        Text(L("logs.current.header", id, Self.time(run.startedAt)))
                    }
                }
                ForEach(previousRuns) { run in
                    Button {
                        selectedRun = run.id
                        follow = true
                    } label: {
                        Text(L("logs.run.header", run.id, Self.time(run.startedAt), Self.duration(run.duration()), run.end.map { coreText($0.label) } ?? L("logs.no.end"), run.lines))
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                    Text(pickerTitle)
                        .adaptiveLineLimit()
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                }
                .font(.footnote)
            }
            .accessibilityLabel(L("logs.run.a11y", pickerTitle))

            Spacer()

            if let run = shownRun, let end = run.end {
                Text(coreText(end.label))
                    .font(.caption)
                    .foregroundStyle(SteadTheme.secondaryText)
            } else if let run = shownRun {
                Text(L("logs.running.duration", Self.duration(run.duration())))
                    .font(.caption)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private var pickerTitle: String {
        guard let run = shownRun else { return L("logs.none") }
        let number = "№\(run.id)"
        if run.id == model.runLog.currentRunID { return L("logs.current.title", number) }
        return L("logs.run.title", number)
    }

    // MARK: - Фильтр

    private var filterBar: some View {
        HStack {
            Toggle(L("logs.only.errors"), isOn: $filter.onlyErrors)
                .toggleStyle(.switch)
                .font(.footnote)
            Spacer()
            Text(counter)
                .font(.caption.monospacedDigit())
                .foregroundStyle(SteadTheme.secondaryText)
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private var counter: String {
        if filter.isActive { return L("logs.count.filtered", visible.count, lines.count) }
        return L("logs.count", lines.count)
    }

    // MARK: - Строки

    private var logList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(split.summary.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(Self.isHeadline(line) ? .caption.monospaced() : .caption2.monospaced())
                            .fontWeight(Self.isHeadline(line) ? .semibold : .regular)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                    if !split.details.isEmpty {
                        detailsGroup
                    }
                    if split.summary.isEmpty {
                        Text(visibleEmptyText)
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                            .padding(.top, 24)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .id(-1)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            // Экран открывается на последней строке: свежее — внизу, к нему и
            // возвращаются, когда что-то сломалось.
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChange(for: Double.self) { geometry in
                max(0, geometry.contentSize.height - geometry.contentOffset.y - geometry.containerSize.height)
            } action: { _, distance in
                // Прокрутка вверх не дёргается: следим за концом только пока
                // человек внизу (``LogTail``).
                follow = LogTail.shouldFollow(distanceFromBottom: distance)
            }
            .onChange(of: visible.count) { _, count in
                guard follow, count > 0, bottomID >= 0 else { return }
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
            .safeAreaInset(edge: .bottom) {
                bottomBar(proxy)
            }
        }
    }

    /// «Подробности» записи: код, файл улики, сырая деталь.
    ///
    /// Свёрнуты по умолчанию: первый взгляд на журнал отвечает на вопрос «что
    /// произошло», а не «под каким кодом». Коды не выброшены — по ним ищут и
    /// их уносят с копией журнала (ADR 0006).
    private var detailsGroup: some View {
        DisclosureGroup(isExpanded: $showDetails) {
            ForEach(Array(split.details.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.caption2.monospaced())
                    .foregroundStyle(SteadTheme.secondaryText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } label: {
            Text(L("logs.details.title", split.details.count))
                .font(.caption)
        }
        .tint(.secondary)
        .padding(.top, 8)
        .id(bottomID)
    }

    /// Строка-заголовок записи журнала («итог: …»): её человек ищет глазами.
    ///
    /// Признак берётся из ядра: подпись заголовка — часть формата журнала и
    /// узнаётся на любом языке, в том числе в журнале, записанном до смены
    /// языка (``RunRecord/isHeadline(_:)``).
    static func isHeadline(_ line: String) -> Bool {
        RunRecord.isHeadline(line)
    }

    /// Номер строки, к которой возвращает «В конец».
    private var bottomID: Int {
        split.summary.count + (split.details.isEmpty ? -1 : 0)
    }

    private func bottomBar(_ proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 12) {
            Button {
                follow = false
                proxy.scrollTo(0, anchor: .top)
            } label: {
                Label(L("logs.scroll.top"), systemImage: "arrow.up.to.line")
            }
            .accessibilityLabel(L("logs.scroll.top"))

            Button {
                follow = true
                if bottomID >= 0 { proxy.scrollTo(bottomID, anchor: .bottom) }
            } label: {
                Label(L("logs.scroll.bottom"), systemImage: "arrow.down.to.line")
            }
            .accessibilityLabel(L("logs.scroll.bottom"))

            Spacer()

            Button {
                UIPasteboard.general.string = shareText
                copied = true
            } label: {
                Label(copied ? L("logs.copied") : L("logs.copy"), systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .accessibilityLabel(L("logs.copy"))

            // Длинный журнал читают не только глазами: строки уходят в
            // штатный share sheet одной строкой — оттуда их берёт LocalSend,
            // Telegram, почта, VoiceOver и диктовка.
            ShareLink(item: shareText) {
                Label(L("common.share"), systemImage: "square.and.arrow.up")
            }
            .accessibilityLabel(L("logs.share"))
        }
        .font(.footnote)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    /// Что попадает в «Поделиться» и в буфер: шапка со сборкой и устройством
    /// первой строкой и показанные строки целиком, с номером запуска в каждой —
    /// вставка в чат или в отчёт остаётся читаемой.
    private var shareText: String {
        LogShareText.compose(
            log: lines.joined(separator: "\n"),
            build: model.buildInfo,
            model: Self.deviceModel,
            system: UIDevice.current.systemVersion
        )
    }

    /// Модель устройства машинным именем (`iPhone15,2`): `UIDevice.current.model`
    /// даёт только «iPhone» и не говорит, какое это железо.
    private static var deviceModel: String {
        var info = utsname()
        guard uname(&info) == 0 else { return UIDevice.current.model }
        var raw = info.machine
        let machine = withUnsafeBytes(of: &raw) { bytes -> String in
            guard let base = bytes.bindMemory(to: CChar.self).baseAddress else { return "" }
            return String(cString: base)
        }
        return machine.isEmpty ? UIDevice.current.model : machine
    }

    private var visibleEmptyText: String {
        // Совпадение только в коде: поиск «BOOT-EXIT» не должен выглядеть как
        // «ничего не найдено» — строки есть, они под раскрытием.
        if !split.details.isEmpty { return L("logs.empty.details") }
        if filter.onlyErrors && !filter.query.isEmpty {
            return L("logs.empty.query", filter.query)
        }
        if filter.onlyErrors { return L("logs.empty.errors") }
        return L("logs.empty.query.only", filter.query)
    }

    // MARK: - Пустое состояние

    private var emptyState: some View {
        ContentUnavailableView {
            Label(L("logs.empty.title"), systemImage: "doc.text.magnifyingglass")
        } description: {
            Text(L("logs.empty.cleared"))
        } actions: {
            NavigationLink {
                StateFactsView()
            } label: {
                Label(L("common.state"), systemImage: "gauge.with.dots.needle.bottom.50percent")
            }
        }
    }

    // MARK: - Данные

    private func refresh(force: Bool = false) {
        guard let id = shownRunID else {
            lines = []
            loadedRun = nil
            loadedBytes = nil
            return
        }
        let bytes = model.runLog.run(id: id)?.bytes
        if !force, loadedRun == id, loadedBytes == bytes { return }
        // Весь сохранённый лог запуска, без среза: список ленивый (LazyVStack)
        // и рисует только видимое, поэтому длинный журнал не тормозит экран.
        lines = model.runLog.lines(of: id)
        loadedRun = id
        loadedBytes = bytes
    }

    static func time(_ date: Date) -> String {
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: L("log.date.locale"))
        if calendar.isDateInToday(date) {
            formatter.dateFormat = L("log.date.today")
        } else if calendar.isDateInYesterday(date) {
            formatter.dateFormat = L("log.date.yesterday")
        } else {
            formatter.dateFormat = "dd.MM HH:mm:ss"
        }
        return formatter.string(from: date)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        // Формат один на всё приложение: «40 с», «1 мин 05 с». Ширина подписи
        // не скачет от смены значения — см. `Elapsed`.
        coreText(Elapsed.message(Int(seconds.rounded())))
    }
}

/// Экран «Состояние»: только факты, по которым принимают решение.
///
/// Сырые дампы, каталог среды и журнал запросов к Docker не удалены, а убраны
/// за «Подробнее»: они нужны для разбора, но не глазами при первом взгляде.
struct StateFactsView: View {
    @Environment(AppModel.self) private var model
    @State private var load = GuestLoad()
    /// `nil` — замера ещё нет: «—», а не 0 % (дефект 14.12: ноль между
    /// всплесками читался как «среда простаивает»).
    @State private var cpuLoad: CpuLoad?
    @State private var memoryUsedMB: Int?
    @State private var thermal = ProcessInfo.processInfo.thermalState
    @State private var showingDetails = false
    @State private var showingResetConfirmation = false
    @State private var showingResetContainersConfirmation = false
    @State private var showingResetTempsConfirmation = false
    @State private var showingResetAllConfirmation = false

    /// Строка снимка: дата, размер, статус и повод — одной строкой.
    private func snapshotDetails(_ record: SnapshotRecord) -> String {
        let status = record.status == .ok
            ? L("state.snapshots.status.ok")
            : L("state.snapshots.status.failed")
        let megabytes = Int(record.bytes / 1_000_000)
        var parts = [
            LogsScreen.time(record.createdAt),
            L("state.snapshots.size", megabytes),
            status,
        ]
        if let reason = record.reason {
            parts.append(coreText(reason.title))
        }
        return parts.joined(separator: " · ")
    }

    private func snapshotKind(_ kind: SnapshotKind) -> String {
        switch kind {
        case .golden: return L("state.snapshots.kind.golden")
        case .temporary: return L("state.snapshots.kind.temporary")
        }
    }

    private var engineText: String {
        switch model.engineState {
        case .stopped: return L("logs.state.stopped")
        case .preparing: return L("logs.state.preparing")
        case .booting: return L("logs.state.booting")
        case .ready: return L("logs.state.ready")
        case .paused: return L("logs.state.paused")
        case .failed: return L("logs.state.failed")
        }
    }

    /// Текущий запуск: пока он не закрыт, его длительность тикает сама — от
    /// метки старта, а не от обновления экрана (дефект 13.12: цифра шла
    /// рывками вместе с проверками).
    @ViewBuilder
    private var runRow: some View {
        if let id = model.runLog.currentRunID, let run = model.runLog.run(id: id) {
            if run.endedAt == nil {
                TickingText(anchor: run.startedAt) { now in
                    L("logs.row.running", id, coreText(Elapsed.message(Int(run.duration(now: now)))))
                }
                .monospacedDigit()
            } else {
                Text(verbatim: L("logs.row.finished", id, LogsScreen.duration(run.duration())))
            }
        } else {
            Text(L("logs.no.run"))
        }
    }

    private var guestText: String {
        // «Процессор» и «память» вместо «CPU»: словарь ADR 0006 — понятно
        // всем, а техническое имя остаётся в Подробнее (журнал запросов).
        // Процессор — доля всех ядер телефона (0–100 %), память — «занято из
        // бюджета»: абсолют без базы ничего не говорит.
        let cpu = LoadText.cpu(cpuLoad)
        let memory = LoadText.memory(usedMB: memoryUsedMB, totalMB: model.budget.guestMemoryMB)
        return L("logs.load", cpu, memory, ThermalText.label(thermal))
    }

    private var spaceText: String {
        guard let space = model.imageFreeSpace() else { return L("logs.space.unknown") }
        let free = Double(space.free) / 1_000_000_000
        let total = Double(space.total) / 1_000_000_000
        // Числа форматируются до каталога: `%f` с точностью каталог не умеет,
        // а порядок слов в переводе может отличаться.
        let freeText = String(format: "%.1f", free)
        let totalText = String(format: "%.0f", total)
        return L("logs.space.value", freeText, totalText)
    }

    private var daemonText: String {
        guard let version = model.dockerVersion else { return L("logs.daemon.no.answer") }
        return L("logs.daemon.version", version)
    }

    /// Когда Docker последний раз ответил: для первого взгляда это лишнее,
    /// но в «Подробнее» помогает отличить «работает» от «завис минуту назад».
    private var lastAnswerText: String {
        guard let at = model.dockerLastOKAt else { return L("logs.daemon.no.answers") }
        return LogsScreen.time(at)
    }

    var body: some View {
        List {
            Section {
                LabeledContent(L("common.state")) {
                    EngineBadge(state: model.engineState, ticker: model.bootTicker)
                }
                LabeledContent(L("logs.current.section")) { runRow }
                LabeledContent(L("logs.load.section"), value: guestText)
                LabeledContent(L("logs.space.section"), value: spaceText)
                LabeledContent(L("logs.daemon.section"), value: daemonText)
                if let error = model.lastErrorLine {
                    LabeledContent(L("logs.last.error.section")) {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.failed)
                            .multilineTextAlignment(.trailing)
                    }
                }
            } header: {
                Text("Docker")
            } footer: {
                // Термин объясняется один раз и коротко (ADR 0006): сокращений
                // «CPU», «демон», «гость» на первом плане экрана больше нет.
                // Процент процессора считается от всех ядер телефона, поэтому
                // больше 100 % не бывает (было 900 % — это сумма по ядрам).
                Text(L("logs.explain"))
            }

            // Действия — рядом с фактами, а не в глубине меню: из «не отвечает»
            // человек сразу идёт перезапускать или читать логи.
            Section {
                Button(L("logs.restart")) {
                    Task { await model.restart() }
                }
                .disabled(model.isPreparingGuest)
                NavigationLink {
                    LogsScreen()
                } label: {
                    Label(L("logs.open"), systemImage: "doc.text.magnifyingglass")
                }
            }

            Section {
                Button(role: .destructive) {
                    showingResetContainersConfirmation = true
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("containers.disk.reset.button"))
                        Text(
                            model.canResetContainers
                                ? L("containers.disk.reset.hint")
                                : L("containers.disk.reset.running")
                        )
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(!model.canResetContainers)
                if let status = model.containerResetStatus {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                        .accessibilityIdentifier("containers-reset-status")
                }
            } header: {
                Text(L("containers.disk.reset.section"))
            } footer: {
                Text(L("containers.disk.reset.keeps"))
            }

            Section {
                if model.snapshots.isEmpty {
                    Text(L("state.snapshots.empty"))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                } else {
                    ForEach(model.snapshots) { record in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(record.name)
                                    .font(.body.monospaced())
                                Spacer()
                                Text(snapshotKind(record.kind))
                                    .font(.caption)
                                    .foregroundStyle(SteadTheme.secondaryText)
                            }
                            Text(snapshotDetails(record))
                                .font(.caption)
                                .foregroundStyle(SteadTheme.secondaryText)
                        }
                    }
                }
                Button {
                    showingResetTempsConfirmation = true
                } label: {
                    Text(L("state.snapshots.reset.temps"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(model.isResettingSnapshots)
                Button(role: .destructive) {
                    showingResetAllConfirmation = true
                } label: {
                    Text(L("state.snapshots.reset.all"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(model.isResettingSnapshots)
                if let stage = model.snapshotResetStage {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(stage)
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                    }
                    .accessibilityIdentifier("state-snapshots-reset-stage")
                }
                if let error = model.snapshotResetError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.failed)
                        .accessibilityIdentifier("state-snapshots-reset-error")
                }
            } header: {
                Text(L("state.snapshots.section"))
            } footer: {
                Text(L("state.snapshots.what"))
            }

            Section {
                DisclosureGroup(L("logs.details.toggle"), isExpanded: $showingDetails) {
                    LabeledContent(L("logs.unpack.section"), value: model.guestStatus)
                    LabeledContent(L("logs.daemon.last"), value: lastAnswerText)
                    // Процент в «Нагрузке» — доля всех ядер; сколько это ядер —
                    // здесь, чтобы 33 % не приходилось пересчитывать в уме.
                    LabeledContent(L("logs.cpu"), value: LoadText.cores(cpuLoad))
                    Button(L("logs.diagnostics.rerun")) { Task { await model.runDiagnostics() } }
                    // Кнопка говорит, что снимает, а что нет — до нажатия, а не
                    // после. Так её и «поймали» 13.12: сброс считался безобидным,
                    // а унёс 64 ГиБ контейнеров, образов и томов.
                    Button {
                        showingResetConfirmation = true
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("logs.reset.title"))
                            Text(L("logs.reset.hint"))
                                .font(.caption2)
                                .foregroundStyle(SteadTheme.secondaryText)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .foregroundStyle(SteadTheme.failed)
                    if showingDetails {
                        let qemu = model.engineLogTail()
                        if !qemu.isEmpty {
                            Text("— qemu.log —")
                                .font(.caption2)
                                .foregroundStyle(SteadTheme.secondaryText)
                            ForEach(Array(qemu.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                        let console = model.guestConsoleTail()
                        if !console.isEmpty {
                            Text(L("logs.section.guest.console"))
                                .font(.caption2)
                                .foregroundStyle(SteadTheme.secondaryText)
                            ForEach(Array(console.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    if !model.diagnostics.isEmpty {
                        ForEach(Array(model.diagnostics.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    if !model.dockerAPILog.isEmpty {
                        Text(L("logs.section.docker.requests"))
                            .font(.caption2)
                            .foregroundStyle(SteadTheme.secondaryText)
                        ForEach(Array(model.dockerAPILog.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    if !model.running.isEmpty {
                        Text(L("logs.section.services"))
                            .font(.caption2)
                            .foregroundStyle(SteadTheme.secondaryText)
                        ForEach(model.running) { item in
                            Text(L("logs.service.row", item.title, item.shortContainerID, item.url?.absoluteString ?? L("logs.port.not.published")))
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }
            } footer: {
                // Футер отвечает на вопрос «что от этого останется» рядом с самой
                // кнопкой: день потери данных начался с того, что последствия
                // сброса нигде не были написаны.
                Text(L("logs.reset.keeps"))
            }
        }
        .navigationTitle(L("common.state"))
        .confirmationDialog(
            L("logs.reset.confirm"),
            isPresented: $showingResetConfirmation,
            titleVisibility: .visible
        ) {
            Button(L("logs.reset.title"), role: .destructive) { model.resetGuest() }
            Button(L("common.cancel"), role: .cancel) {}
        } message: {
            Text(L("logs.reset.explain"))
        }
        .confirmationDialog(
            L("containers.disk.reset.confirm"),
            isPresented: $showingResetContainersConfirmation,
            titleVisibility: .visible
        ) {
            Button(L("containers.disk.reset.button"), role: .destructive) {
                Task { await model.resetContainers() }
            }
            Button(L("common.cancel"), role: .cancel) {}
        } message: {
            Text(model.resetContainersWarning)
        }
        .confirmationDialog(
            L("state.snapshots.reset.temps.confirm"),
            isPresented: $showingResetTempsConfirmation,
            titleVisibility: .visible
        ) {
            Button(L("state.snapshots.reset.temps"), role: .destructive) {
                Task { await model.resetTemporarySnapshots() }
            }
            Button(L("common.cancel"), role: .cancel) {}
        } message: {
            Text(L("state.snapshots.reset.temps.message"))
        }
        .confirmationDialog(
            L("state.snapshots.reset.all.confirm"),
            isPresented: $showingResetAllConfirmation,
            titleVisibility: .visible
        ) {
            Button(L("state.snapshots.reset.all"), role: .destructive) {
                Task { await model.resetAllAndCreateGolden() }
            }
            Button(L("common.cancel"), role: .cancel) {}
        } message: {
            Text(L("state.snapshots.reset.all.message"))
        }
        .task {
            // Замеры обновляются раз в секунду, пока экран открыт: окно замера
            // фиксированное (секунда), поэтому цифра не прыгает «0 % → 900 %».
            // Первую секунду данных нет — на экране «—», а не 0 %.
            _ = load.sample() // базовая точка: сравнивать пока не с чем
            memoryUsedMB = GuestLoad.residentMemoryMB()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { break }
                cpuLoad = load.sample()
                memoryUsedMB = GuestLoad.residentMemoryMB()
                thermal = ProcessInfo.processInfo.thermalState
            }
        }
        .onAppear {
            model.refreshDockerLog()
            model.refreshSnapshots()
            if model.diagnostics.isEmpty { Task { await model.runDiagnostics() } }
        }
    }
}
