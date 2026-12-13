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
        .navigationTitle("Логи")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("Обновить логи")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(role: .destructive) {
                        showingClearConfirmation = true
                    } label: {
                        Label("Очистить все логи…", systemImage: "trash")
                    }
                    .disabled(model.runLog.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Ещё")
            }
        }
        .confirmationDialog(
            "Очистить все логи?",
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("Очистить все логи", role: .destructive) {
                model.clearAllLogs()
                selectedRun = nil
                lines = []
                refresh()
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Будут удалены логи всех запусков. Контейнеры, образы и папки с данными не затрагиваются.")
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
                        Text("Текущий · №\(id) · \(Self.time(run.startedAt))")
                    }
                }
                ForEach(previousRuns) { run in
                    Button {
                        selectedRun = run.id
                        follow = true
                    } label: {
                        Text("#\(run.id) · \(Self.time(run.startedAt)) · \(Self.duration(run.duration())) · \(run.end?.label ?? "не закрыт") · \(run.lines) стр.")
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                    Text(pickerTitle)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                }
                .font(.footnote)
            }
            .accessibilityLabel("Запуск Docker: \(pickerTitle)")

            Spacer()

            if let run = shownRun, let end = run.end {
                Text(end.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let run = shownRun {
                Text("идёт · \(Self.duration(run.duration()))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private var pickerTitle: String {
        guard let run = shownRun else { return "логов нет" }
        let number = "№\(run.id)"
        if run.id == model.runLog.currentRunID { return "Текущий запуск \(number)" }
        return "Запуск \(number)"
    }

    // MARK: - Фильтр

    private var filterBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("поиск по запуску", text: $filter.query)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityLabel("Поиск по журналу")
                if !filter.query.isEmpty {
                    Button {
                        filter.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Сбросить поиск")
                }
            }
            HStack {
                Toggle("Только ошибки", isOn: $filter.onlyErrors)
                    .toggleStyle(.switch)
                    .font(.footnote)
                Spacer()
                Text(counter)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private var counter: String {
        if filter.isActive { return "\(visible.count) из \(lines.count) строк" }
        return "\(lines.count) строк"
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
                            .foregroundStyle(.secondary)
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
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } label: {
            Text("Подробности · \(split.details.count)")
                .font(.caption)
        }
        .tint(.secondary)
        .padding(.top, 8)
        .id(bottomID)
    }

    /// Строка-заголовок записи журнала («итог: …»): её человек ищет глазами.
    static func isHeadline(_ line: String) -> Bool {
        RunLogLine.text(of: line).hasPrefix("итог:")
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
                Label("В начало", systemImage: "arrow.up.to.line")
            }
            .accessibilityLabel("В начало")

            Button {
                follow = true
                if bottomID >= 0 { proxy.scrollTo(bottomID, anchor: .bottom) }
            } label: {
                Label("В конец", systemImage: "arrow.down.to.line")
            }
            .accessibilityLabel("В конец")

            Spacer()

            Button {
                UIPasteboard.general.string = copiedText
                copied = true
            } label: {
                Label(copied ? "Скопировано" : "Копировать", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .accessibilityLabel("Копировать")
        }
        .font(.footnote)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    /// Что попадает в буфер: показанные строки целиком, с номером запуска в
    /// каждой — вставка в чат или в отчёт остаётся читаемой.
    private var copiedText: String {
        visible.joined(separator: "\n")
    }

    private var visibleEmptyText: String {
        // Совпадение только в коде: поиск «BOOT-EXIT» не должен выглядеть как
        // «ничего не найдено» — строки есть, они под раскрытием.
        if !split.details.isEmpty { return "Совпадения — в «Подробностях» ниже." }
        if filter.onlyErrors && !filter.query.isEmpty {
            return "Ни ошибок, ни совпадений с «\(filter.query)» в этом запуске нет."
        }
        if filter.onlyErrors { return "В этом запуске ошибок нет." }
        return "По запросу «\(filter.query)» ничего нет."
    }

    // MARK: - Пустое состояние

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Логов нет")
                .font(.headline)
            Text("Чистить больше нечего: журналы всех запусков удалены. Новые появятся при следующем запуске Docker.")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            NavigationLink {
                StateFactsView()
            } label: {
                Label("Состояние", systemImage: "gauge.with.dots.needle.bottom.50percent")
                    .font(.footnote)
            }
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Данные

    private func refresh() {
        guard let id = shownRunID else {
            lines = []
            return
        }
        lines = model.runLog.tail(of: id, limit: 500)
    }

    static func time(_ date: Date) -> String {
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        if calendar.isDateInToday(date) {
            formatter.dateFormat = "сегодня HH:mm:ss"
        } else if calendar.isDateInYesterday(date) {
            formatter.dateFormat = "вчера HH:mm:ss"
        } else {
            formatter.dateFormat = "dd.MM HH:mm:ss"
        }
        return formatter.string(from: date)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        // Формат один на всё приложение: «40 с», «1 мин 05 с». Ширина подписи
        // не скачет от смены значения — см. `Elapsed`.
        Elapsed.text(Int(seconds.rounded()))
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

    private var engineText: String {
        switch model.engineState {
        case .stopped: return "остановлен"
        case .preparing: return "подготовка"
        case .booting: return "загружается"
        case .ready: return "работает"
        case .paused: return "на паузе"
        case .failed: return "не поднялась"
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
                    "№\(id) · идёт \(Elapsed.text(Int(run.duration(now: now))))"
                }
                .monospacedDigit()
            } else {
                Text(verbatim: "№\(id) · длился \(LogsScreen.duration(run.duration()))")
            }
        } else {
            Text("запуска не было")
        }
    }

    private var guestText: String {
        // «Процессор» и «память» вместо «CPU»: словарь ADR 0006 — понятно
        // всем, а техническое имя остаётся в Подробнее (журнал запросов).
        // Процессор — доля всех ядер телефона (0–100 %), память — «занято из
        // бюджета»: абсолют без базы ничего не говорит.
        let cpu = LoadText.cpu(cpuLoad)
        let memory = LoadText.memory(usedMB: memoryUsedMB, totalMB: model.budget.guestMemoryMB)
        return "\(cpu) · \(memory) · нагрев: \(ThermalText.label(thermal))"
    }

    private var spaceText: String {
        guard let space = model.imageFreeSpace() else { return "неизвестно" }
        let free = Double(space.free) / 1_000_000_000
        let total = Double(space.total) / 1_000_000_000
        return String(format: "свободно %.1f из %.0f ГБ", free, total)
    }

    private var daemonText: String {
        guard let version = model.dockerVersion else { return "не отвечает" }
        return "отвечает · версия \(version)"
    }

    /// Когда Docker последний раз ответил: для первого взгляда это лишнее,
    /// но в «Подробнее» помогает отличить «работает» от «завис минуту назад».
    private var lastAnswerText: String {
        guard let at = model.dockerLastOKAt else { return "ответов ещё не было" }
        return LogsScreen.time(at)
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Состояние") {
                    EngineBadge(state: model.engineState, ticker: model.bootTicker)
                }
                LabeledContent("Текущий запуск") { runRow }
                LabeledContent("Нагрузка", value: guestText)
                LabeledContent("Место на телефоне", value: spaceText)
                LabeledContent("Ответ Docker", value: daemonText)
                if let error = model.lastErrorLine {
                    LabeledContent("Последняя ошибка") {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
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
                Text("Docker запускает контейнеры. Нагрузка — сколько процессора и памяти он занял на телефоне; процессор показан долей всех ядер, память — сколько занято из бюджета. Место — сколько осталось под образы и данные.")
            }

            // Действия — рядом с фактами, а не в глубине меню: из «не отвечает»
            // человек сразу идёт перезапускать или читать логи.
            Section {
                Button("Перезапустить Docker") {
                    Task { await model.restart() }
                }
                .disabled(model.isPreparingGuest)
                NavigationLink {
                    LogsScreen()
                } label: {
                    Label("Открыть логи", systemImage: "doc.text.magnifyingglass")
                }
            }

            Section {
                DisclosureGroup("Подробнее", isExpanded: $showingDetails) {
                    LabeledContent("Распаковка Docker", value: model.guestStatus)
                    LabeledContent("Последний ответ Docker", value: lastAnswerText)
                    // Процент в «Нагрузке» — доля всех ядер; сколько это ядер —
                    // здесь, чтобы 33 % не приходилось пересчитывать в уме.
                    LabeledContent("Процессор", value: LoadText.cores(cpuLoad))
                    Button("Собрать заново") { Task { await model.runDiagnostics() } }
                    // Кнопка говорит, что снимает, а что нет — до нажатия, а не
                    // после. Так её и «поймали» 13.12: сброс считался безобидным,
                    // а унёс 64 ГиБ контейнеров, образов и томов.
                    Button {
                        showingResetConfirmation = true
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Удалить распакованное")
                            Text("Удалит системный образ Docker (guest.img) — распакуется заново. Контейнеры, образы и данные останутся.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .foregroundStyle(.red)
                    if showingDetails {
                        let qemu = model.engineLogTail()
                        if !qemu.isEmpty {
                            Text("— qemu.log —")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            ForEach(Array(qemu.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                        let console = model.guestConsoleTail()
                        if !console.isEmpty {
                            Text("— консоль гостя —")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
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
                        Text("— запросы к Docker —")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        ForEach(Array(model.dockerAPILog.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    if !model.running.isEmpty {
                        Text("— запущенные сервисы —")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        ForEach(model.running) { item in
                            Text("\(item.title)  \(item.shortContainerID)  \(item.url?.absoluteString ?? "порт не опубликован")")
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }
            } footer: {
                // Футер отвечает на вопрос «что от этого останется» рядом с самой
                // кнопкой: день потери данных начался с того, что последствия
                // сброса нигде не были написаны.
                Text("Останется: docker-data.img (контейнеры, образы, папки с данными), журналы запусков, настройки.")
            }
        }
        .navigationTitle("Состояние")
        .confirmationDialog(
            "Удалить распакованное?",
            isPresented: $showingResetConfirmation,
            titleVisibility: .visible
        ) {
            Button("Удалить распакованное", role: .destructive) { model.resetGuest() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Удалится системный образ Docker guest.img и отметка сборки — приложение распакует их из бандла заново. Диск данных docker-data.img не тронут: контейнеры, образы и папки с данными останутся. Лучше делать это при остановленной Docker.")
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
            if model.diagnostics.isEmpty { Task { await model.runDiagnostics() } }
        }
    }
}
