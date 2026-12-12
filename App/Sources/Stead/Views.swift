// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Главный экран: карточки контейнеров, по две в ряд.
///
/// Одна карточка = один сервис и его контейнер. Отдельного списка «мои сервисы»
/// больше нет: это был тот же объект, показанный дважды, и понять, что где,
/// было нельзя.
struct ContainersView: View {
    @Environment(AppModel.self) private var model
    @State private var showingAdd = false
    @State private var editing: CatalogService?
    @State private var opened: AppModel.ServiceCard?
    /// Сервис, открытый во встроенном браузере: среда при этом не теряет
    /// страницу и продолжает работать.
    @State private var browsing: BrowserTarget?
    @State private var logsFor: AppModel.ServiceCard?
    @State private var pendingDelete: AppModel.ServiceCard?
    @State private var pendingBatchDelete: [AppModel.ServiceCard] = []
    @State private var pendingCancelStart: AppModel.ServiceCard?
    @State private var pendingReset: AppModel.ServiceCard?
    @State private var showingOrphanCleanup = false
    @State private var pendingRemove: AppModel.ServiceCard?
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var cloneError: String?
    @State private var searchText = ""
    @State private var filter: CardFilter = .all
    @State private var showingGroupPicker = false
    @State private var renamingGroup: ServiceGroup?
    @State private var renameText = ""
    @State private var deletingGroup: ServiceGroup?
    @State private var groupError: String?

    /// Сетка подстраивается под ширину: на телефоне одна карточка в строку,
    /// на iPad — столько, сколько влезет. Адрес сервиса иначе не помещается.
    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 12)]

    enum CardFilter: String, CaseIterable {
        case all = "Все"
        case running = "Работают"
        case stopped = "Остановлены"
    }

    /// Что показываем: поиск по имени и образу плюс фильтр по состоянию.
    /// Порядок фиксирован: работающие сверху, внутри — по имени. Меню
    /// сортировки у контейнеров нет: у карточки важнее состояние, чем алфавит.
    private var visibleCards: [AppModel.ServiceCard] {
        let needle = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        var cards = model.cards
        if !needle.isEmpty {
            cards = cards.filter {
                $0.title.lowercased().contains(needle)
                    || $0.name.lowercased().contains(needle)
                    || $0.subtitle.lowercased().contains(needle)
            }
        }
        switch filter {
        case .all: break
        case .running: cards = cards.filter { $0.isRunning }
        case .stopped: cards = cards.filter { !$0.isRunning }
        }
        return cards.sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// Карточки, не входящие ни в одну группу: они и образуют общий список.
    private var ungroupedCards: [AppModel.ServiceCard] {
        visibleCards.filter { $0.groupID == nil }
    }

    /// Участники группы в порядке добавления, прошедшие поиск и фильтр.
    private func groupCards(_ group: ServiceGroup) -> [AppModel.ServiceCard] {
        let byID = Dictionary(visibleCards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return group.memberIDs.compactMap { byID[$0] }
    }

    /// Группа показывается, только если после поиска и фильтра у неё есть хоть
    /// один участник: пустое облачко в списке — шум.
    private var visibleGroups: [ServiceGroup] {
        model.groups.filter { !groupCards($0).isEmpty }
    }

    /// Отмеченные карточки: и сервисы, и контейнеры без сервиса.
    private var selectedCards: [AppModel.ServiceCard] {
        model.cards.filter { selected.contains($0.id) }
    }

    /// Отмеченные сервисы: в группу попадают только они — у контейнера без
    /// сервиса нет стабильного id, и участник исчезал бы при пересоздании.
    private var selectedServices: [CatalogService] {
        selectedCards.compactMap { $0.service }
    }

    private func deleteCards(_ cards: [AppModel.ServiceCard]) async {
        for card in cards {
            if let service = card.service {
                model.deleteCustomService(id: service.id)
            } else if let id = card.containerID {
                await model.removeContainer(id: id)
            }
        }
        await model.refreshEngineState()
    }

    @ViewBuilder
    private func cardView(_ card: AppModel.ServiceCard) -> some View {
        ServiceCardView(
            card: card,
            busy: model.isBusy(serviceID: card.id) || model.isStopping(serviceID: card.id),
            phase: model.phase(for: card.id)
                ?? (model.isBusy(serviceID: card.id) ? "запуск…" : nil)
                ?? (model.isStopping(serviceID: card.id) ? "останавливаю…" : nil),
            engineLoading: model.engineLoadingLabel,
            onStart: {
                if let service = card.service { model.start(service) }
            },
            onStop: {
                guard let service = card.service else { return }
                // Пока идёт запуск, кнопка означает «отменить запуск» — и это
                // только через подтверждение: раньше второе нажатие молча
                // убирало контейнер вместе с томами.
                if model.isBusy(serviceID: service.id) {
                    pendingCancelStart = card
                } else {
                    Task { await model.stopService(service) }
                }
            },
            onLogs: { logsFor = card },
            onOpen: { opened = card },
            onOpenBrowser: { browsing = model.browserTarget(for: card) },
            onEdit: {
                if let service = card.service { editing = service }
            },
            onClone: {
                guard let service = card.service else { return }
                do {
                    try model.cloneService(service)
                } catch {
                    cloneError = "\(error)"
                }
            },
            onResetData: { pendingReset = card },
            onRemove: { pendingRemove = card },
            onDelete: { pendingDelete = card },
            selectionTick: selecting ? selected.contains(card.id) : nil,
            onToggleSelect: {
                if selected.contains(card.id) { selected.remove(card.id) } else { selected.insert(card.id) }
            }
        )
    }

    var body: some View {
        ScrollView {
            if model.cards.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "shippingbox")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("Пока пусто. Нажми «+» и введи имя образа — например nginx:alpine.")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 60)
                .padding(.horizontal, 32)
            } else if visibleCards.isEmpty {
                SearchEmptyView(query: searchText, filter: filter.rawValue) {
                    searchText = ""
                    filter = .all
                }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    // Группы — облачка над общим списком: у набора своя рамка,
                    // поэтому состояние участников видно и без заголовков зон.
                    ForEach(visibleGroups) { group in
                        GroupBlockView(
                            group: group,
                            cards: groupCards(group),
                            engineReady: model.engineState == .ready,
                            onStart: { model.startGroup(group) },
                            onRename: {
                                renameText = group.name
                                renamingGroup = group
                            },
                            onColor: { model.setColor($0, forGroup: group.id) },
                            onDelete: { deletingGroup = group },
                            card: { cardView($0) }
                        )
                    }

                    // Общий список: работающие карточки стоят первыми и
                    // переезжают сами — заголовков «Работают»/«Остановленные»
                    // больше нет.
                    if !ungroupedCards.isEmpty {
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(ungroupedCards) { card in
                                cardView(card)
                            }
                        }
                    }
                }
                .padding(12)
            }
        }
        .navigationTitle("Контейнеры")
        .safeAreaInset(edge: .top) {
            // Среда не поднялась: причина словами и выход — «Перезапустить».
            // Баннер, а не алерт: экран остаётся доступным, карточки видны.
            if model.engineState == .failed {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text("Среда не запустилась")
                            .font(.subheadline.weight(.semibold))
                    }
                    Text(model.loadError ?? "Загрузка остановилась. Попробуй перезапустить движок.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Перезапустить движок") {
                        Task { await model.restart() }
                    }
                    .font(.footnote)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.red, lineWidth: 2))
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }
        }
        .searchable(text: $searchText, prompt: "Имя или образ")
        .task {
            // Опрос, пока вкладка открыта: контейнер может упасть сам, и без
            // этого карточка продолжала показывать «работает» и ссылку.
            while !Task.isCancelled {
                await model.refreshEngineState()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .toolbar {
            if !selecting {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingAdd = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Добавить сервис")
                }
            }
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(selected.count == model.cards.count ? "Снять все" : "Выбрать все") {
                        if selected.count == model.cards.count {
                            selected.removeAll()
                        } else {
                            selected = Set(model.cards.map { $0.id })
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingOrphanCleanup = true
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel("Убрать контейнеры без сервиса")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") {
                        selecting = false
                        selected.removeAll()
                    }
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            Task { await model.refreshEngineState() }
                        } label: {
                            Label("Обновить", systemImage: "arrow.clockwise")
                        }
                        Button {
                            selecting = true
                        } label: {
                            Label("Выбрать несколько", systemImage: "checkmark.circle")
                        }
                        Divider()
                        Picker("Показывать", selection: $filter) {
                            ForEach(CardFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Настройки контейнеров")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                HStack(spacing: 8) {
                    Button {
                        model.startBatch(selectedServices)
                    } label: {
                        Label("Запустить выбранное", systemImage: "play.fill")
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityLabel("Запустить выбранное")

                    Button {
                        showingGroupPicker = true
                    } label: {
                        Label("В группу", systemImage: "rectangle.3.group")
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityLabel("Добавить выбранные в группу")

                    Button(role: .destructive) {
                        // Массовое удаление — только через подтверждение с
                        // числом и списком: отмена ничего не удаляет.
                        pendingBatchDelete = selectedCards
                    } label: {
                        Label("Удалить", systemImage: "trash")
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityLabel("Удалить выбранные")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                .background(.bar)
            }
        }
        .sheet(isPresented: $showingGroupPicker) {
            GroupPickerView(
                serviceIDs: selectedServices.map { $0.id },
                skippedCount: selectedCards.count - selectedServices.count
            ) {
                selected.removeAll()
                selecting = false
            }
        }
        .alert(
            "Переименовать группу",
            isPresented: Binding(
                get: { renamingGroup != nil },
                set: { if !$0 { renamingGroup = nil } }
            ),
            presenting: renamingGroup
        ) { group in
            TextField("Название", text: $renameText)
            Button("Сохранить") {
                do {
                    try model.renameGroup(group.id, to: renameText)
                } catch {
                    groupError = "\(error)"
                }
                renamingGroup = nil
            }
            Button("Отмена", role: .cancel) { renamingGroup = nil }
        } message: { group in
            Text("Новое имя для группы «\(group.name)»")
        }
        .alert(
            "Не удалось изменить группу",
            isPresented: Binding(
                get: { groupError != nil },
                set: { if !$0 { groupError = nil } }
            )
        ) {
            Button("Понятно", role: .cancel) { groupError = nil }
        } message: {
            Text(groupError ?? "")
        }
        .confirmationDialog(
            "Удалить группу?",
            isPresented: Binding(
                get: { deletingGroup != nil },
                set: { if !$0 { deletingGroup = nil } }
            ),
            titleVisibility: .visible,
            presenting: deletingGroup
        ) { group in
            Button("Удалить группу", role: .destructive) {
                model.deleteGroup(group.id)
                deletingGroup = nil
            }
            Button("Отмена", role: .cancel) { deletingGroup = nil }
        } message: { group in
            Text("Контейнеры группы «\(group.name)» продолжат работать и вернутся в общий список.")
        }
        .confirmationDialog(
            "Удалить контейнер?",
            isPresented: Binding(
                get: { pendingRemove != nil },
                set: { if !$0 { pendingRemove = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingRemove
        ) { card in
            Button("Удалить", role: .destructive) {
                let id = card.containerID
                pendingRemove = nil
                if let id { Task { await model.removeContainer(id: id) } }
            }
            Button("Отмена", role: .cancel) { pendingRemove = nil }
        } message: { card in
            Text("Контейнер \(card.name) будет остановлен и удалён. Данные внутри него пропадут.")
        }
        .confirmationDialog(
            "Убрать контейнеры без сервиса?",
            isPresented: $showingOrphanCleanup,
            titleVisibility: .visible
        ) {
            Button("Убрать", role: .destructive) {
                Task { await model.removeContainersWithoutService() }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Останутся только контейнеры, у которых есть запись сервиса. Данные в томах не трогаем.")
        }
        .sheet(isPresented: $showingAdd) {
            ServiceFormView()
        }
        .sheet(item: $editing) { service in
            ServiceFormView(editing: service)
        }
        .sheet(item: $opened) { card in
            ContainerDetailView(card: card)
        }
        .fullScreenCover(item: $browsing) { target in
            BrowserView(target: target)
        }
        .confirmationDialog(
            "Удалить?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { card in
            Button("Удалить", role: .destructive) {
                if let service = card.service {
                    model.deleteCustomService(id: service.id)
                }
                pendingDelete = nil
            }
            Button("Отмена", role: .cancel) { pendingDelete = nil }
        } message: { card in
            Text("\(card.title) исчезнет из списка, контейнер будет удалён. Данные в томах останутся в госте.")
        }
        .confirmationDialog(
            "Удалить \(pendingBatchDelete.count) \(RussianPlural.form(pendingBatchDelete.count, one: "контейнер", few: "контейнера", many: "контейнеров"))?",
            isPresented: Binding(
                get: { !pendingBatchDelete.isEmpty },
                set: { if !$0 { pendingBatchDelete = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) {
                let cards = pendingBatchDelete
                pendingBatchDelete = []
                selected.removeAll()
                selecting = false
                Task { await deleteCards(cards) }
            }
            Button("Отмена", role: .cancel) { pendingBatchDelete = [] }
        } message: {
            Text("Будут остановлены и удалены: \(pendingBatchDelete.map(\.name).joined(separator: ", ")). Данные в томах останутся в госте.")
        }
        .confirmationDialog(
            "Отменить запуск?",
            isPresented: Binding(
                get: { pendingCancelStart != nil },
                set: { if !$0 { pendingCancelStart = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingCancelStart
        ) { card in
            Button("Отменить запуск", role: .destructive) {
                guard let service = card.service else { return }
                pendingCancelStart = nil
                model.cancelStart(service)
            }
            Button("Продолжить", role: .cancel) { pendingCancelStart = nil }
        } message: { _ in
            Text("Скачивание и создание остановятся. Уже созданный контейнер и его тома останутся в госте — убрать их можно отдельно.")
        }
        .confirmationDialog(
            "Сбросить данные?",
            isPresented: Binding(
                get: { pendingReset != nil },
                set: { if !$0 { pendingReset = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingReset
        ) { card in
            Button("Сбросить", role: .destructive) {
                guard let service = card.service else { return }
                let target = service
                pendingReset = nil
                Task { await model.resetData(for: target) }
            }
            Button("Отмена", role: .cancel) { pendingReset = nil }
        } message: { card in
            Text("Контейнер \(card.name) будет удалён вместе с данными внутри — аккаунты, настройки, файлы. Сервис останется в списке.")
        }
        .alert(
            "Не удалось клонировать",
            isPresented: Binding(
                get: { cloneError != nil },
                set: { if !$0 { cloneError = nil } }
            )
        ) {
            Button("Понятно", role: .cancel) { cloneError = nil }
        } message: {
            Text(cloneError ?? "")
        }
    }
}

/// Карточка контейнера: статус, образ, адрес и иконки действий без текста.
struct ServiceCardView: View {
    /// Одна высота на все карточки — и контейнеры, и образы: сетки выглядят
    /// ровно, даже когда содержимого разное.
    static let cardHeight: CGFloat = 120

    let card: AppModel.ServiceCard
    let busy: Bool
    let phase: String?
    /// Строка «среда загружается · 42 с»: секунды берутся из модели, чтобы
    /// карточка и бейдж не расходились.
    let engineLoading: String
    let onStart: () -> Void
    let onStop: () -> Void
    let onLogs: () -> Void
    let onOpen: () -> Void
    /// Открыть сервис во встроенном браузере: приложение остаётся на переднем
    /// плане, поэтому среда продолжает работать.
    let onOpenBrowser: () -> Void
    let onEdit: () -> Void
    let onClone: () -> Void
    let onResetData: () -> Void
    let onRemove: () -> Void
    let onDelete: () -> Void
    /// nil — обычный режим; true/false — режим выбора и признак выбранности.
    let selectionTick: Bool?
    let onToggleSelect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(card.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }

            Text(card.subtitle)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .lineLimit(1)


            Spacer(minLength: 0)

            HStack(spacing: 8) {
                // Пока идёт запуск, кнопка тоже «остановить»: пользователь
                // может передумать, пока качается образ или создаётся контейнер.
                if card.service == nil, card.containerID != nil {
                    // Контейнер без сервиса: остаётся только убрать его.
                    Button {
                        onRemove()
                    } label: {
                        Image(systemName: "trash.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Удалить контейнер")
                } else if card.isRunning || busy {
                    Button(action: onStop) {
                        Image(systemName: busy ? "xmark.circle.fill" : "stop.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!card.engineReady && !busy)
                    .accessibilityLabel(busy ? "Отменить запуск" : "Остановить")

                    // Пока идёт остановка, кнопка меняется на «добить»: второе
                    // нажатие убивает контейнер, не дожидаясь SIGTERM.
                    if card.stopping {
                        Button(action: onStop) {
                            Image(systemName: "bolt.circle.fill")
                                .font(.title3)
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Добить контейнер")
                    }
                } else {
                    Button(action: onStart) {
                        Image(systemName: "play.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.green)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!card.engineReady || card.service == nil)
                    .accessibilityLabel("Запустить")
                }

                // Статус — словами и в две строки: «останавливаю…» и подсказка
                // «ещё раз — добить» больше не сжимаются в одну строку с
                // уменьшением шрифта, а слово не красится в цвет с контрастом
                // 2:1 (цвет остаётся в точке и рамке).
                VStack(alignment: .leading, spacing: 1) {
                    Text(statusText)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if let hint = statusHint {
                        Text(hint)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)

                // Открытие идёт внутри приложения: системный браузер свернул бы
                // Stead, а вместе с ним остановился бы и сервис.
                if card.isServing {
                    Button {
                        onOpenBrowser()
                    } label: {
                        Image(systemName: "globe")
                            .font(.footnote)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Открыть сервис в приложении")
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: Self.cardHeight, alignment: .topLeading)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(stateFrameColor, lineWidth: 2)
        )
        .overlay(alignment: .topTrailing) {
            if let tick = selectionTick {
                Image(systemName: tick ? "checkmark.circle.fill" : "circle")
                    .font(.footnote)
                    .foregroundStyle(tick ? Color.accentColor : Color.secondary)
                    .padding(6)
            }
        }
        .onTapGesture {
            if selectionTick == nil { onOpen() } else { onToggleSelect() }
        }
        .contextMenu {
            if card.service != nil {
                Button {
                    onEdit()
                } label: {
                    Label("Изменить", systemImage: "square.and.pencil")
                }
                .disabled(card.isRunning)
                Button {
                    onClone()
                } label: {
                    Label("Клонировать", systemImage: "doc.on.doc")
                }
                // Диалог D09 и `resetData` были, а пункта меню не было: действие
                // существовало только в коде.
                Button {
                    onResetData()
                } label: {
                    Label("Сбросить данные", systemImage: "arrow.counterclockwise")
                }
                if card.isServing, let url = card.url {
                    Button {
                        onOpenBrowser()
                    } label: {
                        Label("Открыть в приложении", systemImage: "globe")
                    }
                    Link(destination: url) {
                        Label("Открыть в Safari", systemImage: "safari")
                    }
                    ShareLink(item: url) {
                        Label("Поделиться", systemImage: "square.and.arrow.up")
                    }
                }
            }
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("Удалить", systemImage: "trash")
            }
        }
    }

    private var statusColor: Color {
        if phase != nil { return .orange }
        if !card.engineReady { return .orange }
        return card.isRunning ? .green : Color.secondary.opacity(0.35)
    }

    /// Рамка состояния: зелёная у работающего, оранжевая, пока идёт запуск или
    /// остановка. Остановленный — без рамки: точку и текст уже видно.
    private var stateFrameColor: Color {
        if phase != nil || busy || card.stopping { return .orange }
        return card.isRunning ? .green : .clear
    }

    /// Вторая строка под статусом: что сделает второе нажатие.
    private var statusHint: String? {
        card.stopping ? "ещё раз — добить" : nil
    }

    private var statusText: String {
        if card.service == nil { return card.state?.isRunning == true ? "работает без сервиса" : "остановлен" }
        if card.stopping { return "останавливаю…" }
        if let phase { return phase }
        if card.suspended { return "среда на паузе" }
        if !card.engineReady { return engineLoading }
        if card.isRunning, !card.reachable { return "запускается…" }
        guard let state = card.state else { return "остановлен" }
        switch state {
        case .running: return card.hostPort.map { "\($0) · работает" } ?? "работает"
        case .restarting: return "перезапускается"
        case .paused: return "на паузе"
        case .created: return "остановлен"
        case .exited: return "остановлен"
        case .removing: return "удаляется"
        case .dead: return "упал"
        }
    }
}

/// Экран контейнера: логи и, если контейнер интерактивный, терминал.
///
/// Терминал — не полноценный TTY: транспорт Docker у нас обычный HTTP, а
/// интерактивный шелл требует hijack-соединения. Поэтому одна команда за раз
/// через `/bin/sh -c`, с выводом и кодом возврата.
struct ContainerDetailView: View {
    let card: AppModel.ServiceCard
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var tab: Tab
    @State private var output = "загружаю…"
    @State private var events: [String] = []
    @State private var dockerLines: [String] = []
    @State private var command = ""
    @State private var terminal = ""
    @State private var running = false

    enum Tab: String, CaseIterable {
        case logs = "Логи"
        case terminal = "Терминал"
    }

    init(card: AppModel.ServiceCard) {
        self.card = card
        _tab = State(initialValue: card.service?.interactive == true ? .terminal : .logs)
    }

    private var supportsTerminal: Bool { card.service?.interactive == true }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if supportsTerminal {
                    Picker("Раздел", selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }

                if tab == .logs || !supportsTerminal {
                    logsList
                } else {
                    terminalView
                }
            }
            .navigationTitle(card.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Обновить")
                }
            }
            .task { reload() }
        }
    }

    private var logsList: some View {
        List {
            Section("События") {
                if events.isEmpty {
                    Text("пока ничего не происходило").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(events.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
            }
            Section("Запросы к Docker") {
                if dockerLines.isEmpty {
                    Text("нет подходящих записей").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(Array(dockerLines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
            }
            Section("Вывод контейнера") {
                Text(output).font(.caption2.monospaced()).textSelection(.enabled)
            }
        }
    }

    private var terminalView: some View {
        VStack(spacing: 0) {
            ScrollView {
                if !card.isRunning {
                    Text("Контейнер не запущен")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                } else if !terminal.isEmpty {
                    Text(terminal)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
            }
            Divider()
            HStack(spacing: 8) {
                TextField("ls /", text: $command)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.callout.monospaced())
                    .onSubmit { send() }
                Button {
                    send()
                } label: {
                    if running {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up.circle.fill").font(.title2)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(!card.isRunning
                          || running
                          || command.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel("Выполнить")
            }
            .padding(12)
        }
    }

    private func send() {
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, let id = card.containerID else { return }
        command = ""
        running = true
        let prompt = "\(card.service?.resolvedShell ?? "/bin/sh") $ \(line)\n"
        Task {
            let result = await model.runCommand(
                containerID: id,
                command: line,
                shell: card.service?.resolvedShell ?? "/bin/sh"
            )
            terminal += prompt + result + "\n"
            running = false
        }
    }

    private func reload() {
        events = card.service.flatMap { model.activity[$0.id] } ?? []
        dockerLines = model.dockerActivity(for: card.containerID, name: card.name)
        Task {
            guard let id = card.containerID else {
                output = "контейнера нет — сервис не запущен"
                return
            }
            output = await model.loadLogs(containerID: id)
        }
    }
}

/// Логи контейнера: что делало приложение, что отвечал демон и что печатал
/// сам процесс. Раньше был только третий пункт, и пустой вывод выглядел как
/// «логи не работают».
struct ContainerLogsSheet: View {
    let card: AppModel.ServiceCard
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var output = "загружаю…"
    @State private var dockerLines: [String] = []

    var body: some View {
        NavigationStack {
            List {
                Section("События") {
                    let events = card.service.flatMap { model.activity[$0.id] } ?? []
                    if events.isEmpty {
                        Text("пока ничего не происходило").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(events.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }

                Section("Запросы к Docker") {
                    if dockerLines.isEmpty {
                        Text("нет подходящих записей").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(dockerLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }

                Section("Вывод контейнера") {
                    Text(output)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                }
            }
            .navigationTitle(card.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .task { reload() }
        }
    }

    private func reload() {
        dockerLines = model.dockerActivity(for: card.containerID, name: card.name)
        Task {
            guard let id = card.containerID else {
                output = "контейнера нет — сервис не запущен"
                return
            }
            output = await model.loadLogs(containerID: id)
        }
    }
}

/// Образы: что скачано, сколько занимает, можно удалить.
struct ImagesView: View {
    @Environment(AppModel.self) private var model
    @State private var pendingDelete: ImageSummary?
    @State private var showingDownload = false
    @State private var referenceToDownload = ""
    @State private var showingCreateContainer = false
    @State private var createContainerImage = ""
    @State private var showingUnusedCleanup = false
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var pendingBatchImages: [ImageSummary] = []
    @State private var searchText = ""
    @State private var filter: ImageFilter = .all
    @State private var sortKey = ImageSort.name

    enum ImageFilter: String, CaseIterable {
        case all = "Все"
        case used = "Нужны сервисам"
        case unused = "Не используются"
    }

    /// Ключ сортировки образов: подпись и сравнение.
    ///
    /// Таблица, а не `switch` по всему экрану: новый ключ (дата скачивания,
    /// использование, размер в слоях) — одна запись здесь, остальной экран не
    /// трогается.
    struct ImageSort: Identifiable, Hashable {
        let id: String
        let title: String
        let compare: @Sendable (ImageSummary, ImageSummary) -> Bool

        static let name = ImageSort(id: "name", title: "По имени") { lhs, rhs in
            (lhs.repoTags.first ?? "").localizedCaseInsensitiveCompare(rhs.repoTags.first ?? "") == .orderedAscending
        }
        static let size = ImageSort(id: "size", title: "По размеру") { lhs, rhs in
            lhs.sizeBytes > rhs.sizeBytes
        }

        static let all: [ImageSort] = [.name, .size]

        static func == (lhs: ImageSort, rhs: ImageSort) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    private var visibleImages: [ImageSummary] {
        let needle = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        let wanted = Set(model.allServices.map { $0.imageReference })
        let inUse = Set(model.containers.map { $0.image })
        var items = model.images
        if !needle.isEmpty {
            items = items.filter { image in
                image.repoTags.contains { $0.lowercased().contains(needle) }
                    || image.id.lowercased().contains(needle)
            }
        }
        switch filter {
        case .all:
            break
        case .used:
            items = items.filter { image in
                !Set(image.repoTags).isDisjoint(with: wanted) || !Set(image.repoTags).isDisjoint(with: inUse)
            }
        case .unused:
            items = items.filter { image in
                Set(image.repoTags).isDisjoint(with: wanted) && Set(image.repoTags).isDisjoint(with: inUse)
            }
        }
        return items.sorted(by: sortKey.compare)
    }

    /// Сетка подстраивается под ширину: на телефоне одна карточка в строку,
    /// на iPad — столько, сколько влезет. Адрес сервиса иначе не помещается.
    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 12)]

    var body: some View {
        ScrollView {
            if !model.downloading.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(model.downloading.keys.sorted()), id: \.self) { reference in
                        if let download = model.downloading[reference] {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.down.circle")
                                        .font(.footnote)
                                        .foregroundStyle(.tint)
                                    Text(shortReference(reference))
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                }
                                HStack(spacing: 8) {
                                    // Время — всегда: по нему видно, что скачивание
                                    // идёт, даже когда размер слоёв ещё неизвестен.
                                    TimelineView(.periodic(from: download.started, by: 1)) { context in
                                        let seconds = Int(context.date.timeIntervalSince(download.started))
                                        Text(verbatim: "скачивается · \(Self.clock(seconds)) · \(download.sourceLabel)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                    Button {
                                        model.cancelDownload(reference)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("Отменить скачивание")
                                }
                                if let fraction = download.progress {
                                    ProgressView(value: fraction)
                                    Text(verbatim: "\(Int(fraction * 100)) %")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                } else {
                                    ProgressView()
                                    Text("размер неизвестен")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(uiColor: .tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
                .padding([.horizontal, .top], 12)
            }

            if !model.missingImages.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Нужно скачать")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                    ForEach(model.missingImages) { missing in
                        missingImageRow(missing)
                    }
                }
                .padding([.horizontal, .top], 12)
            }

            if model.images.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("Образов нет. Они появятся после первого запуска сервиса.")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 60)
                .padding(.horizontal, 32)
            } else if visibleImages.isEmpty {
                SearchEmptyView(query: searchText, filter: filter.rawValue) {
                    searchText = ""
                    filter = .all
                }
            } else {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(visibleImages, id: \.id) { image in
                        imageCard(image)
                    }
                }
                .padding(12)
            }
        }
        .navigationTitle("Образы")
        .searchable(text: $searchText, prompt: "Имя образа")
        .toolbar {
            if !selecting {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        referenceToDownload = ""
                        showingDownload = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Скачать образ")
                }
            }
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(selected.count == model.images.count ? "Снять все" : "Выбрать все") {
                        if selected.count == model.images.count {
                            selected.removeAll()
                        } else {
                            selected = Set(model.images.map { $0.id })
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        // Число и список — в подтверждении, а не после удаления.
                        pendingBatchImages = model.images.filter { selected.contains($0.id) }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityLabel("Удалить выбранные")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingUnusedCleanup = true
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel("Убрать неиспользуемые")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") {
                        selecting = false
                        selected.removeAll()
                    }
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            Task { await model.refreshEngineState() }
                        } label: {
                            Label("Обновить", systemImage: "arrow.clockwise")
                        }
                        Button {
                            selecting = true
                        } label: {
                            Label("Выбрать несколько", systemImage: "checkmark.circle")
                        }
                        Divider()
                        Picker("Показывать", selection: $filter) {
                            ForEach(ImageFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        Picker("Сортировка", selection: $sortKey) {
                            ForEach(ImageSort.all) { key in
                                Text(key.title).tag(key)
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Настройки образов")
                }
            }
        }
        .confirmationDialog(
            "Убрать неиспользуемые образы?",
            isPresented: $showingUnusedCleanup,
            titleVisibility: .visible
        ) {
            Button("Убрать", role: .destructive) {
                Task { await model.removeUnusedImages() }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Будут удалены образы, которые не нужны ни одному сервису и не используются контейнерами.")
        }
        .confirmationDialog(
            "Удалить \(pendingBatchImages.count) \(RussianPlural.form(pendingBatchImages.count, one: "образ", few: "образа", many: "образов"))?",
            isPresented: Binding(
                get: { !pendingBatchImages.isEmpty },
                set: { if !$0 { pendingBatchImages = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) {
                let targets = pendingBatchImages
                pendingBatchImages = []
                Task { await deleteSelected(targets) }
            }
            Button("Отмена", role: .cancel) { pendingBatchImages = [] }
        } message: {
            Text("Образы исчезнут из гостя. Контейнеры на них доработают до перезапуска.")
        }
        .sheet(isPresented: $showingDownload) {
            DownloadImageView()
        }
        .sheet(isPresented: $showingCreateContainer) {
            ServiceFormView(initialImage: createContainerImage)
        }
        .task {
            // Размеры приходят из демона с задержкой: опрос обновляет их сам.
            while !Task.isCancelled {
                await model.refreshEngineState()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .confirmationDialog(
            deleteTitle,
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { image in
            Button(deleteConfirmTitle(for: image), role: .destructive) {
                let target = image
                pendingDelete = nil
                Task { await model.deleteImage(target) }
            }
            Button("Отмена", role: .cancel) { pendingDelete = nil }
        } message: { image in
            Text(deleteMessage(for: image))
        }
    }

    /// Заголовок диалога удаления: занятость образа — в заголовке, а не в
    /// мелком тексте, иначе её не видно.
    private var deleteTitle: String {
        guard let image = pendingDelete else { return "Удалить образ?" }
        let used = model.containerNames(using: image).count
        guard used > 0 else { return "Удалить образ?" }
        return "Образ используют \(used) \(RussianPlural.form(used, one: "контейнер", few: "контейнера", many: "контейнеров"))"
    }

    private func deleteConfirmTitle(for image: ImageSummary) -> String {
        model.containerNames(using: image).isEmpty ? "Удалить" : "Всё равно удалить"
    }

    private func deleteMessage(for image: ImageSummary) -> String {
        let names = model.containerNames(using: image)
        let reference = image.repoTags.first.map(shortReference) ?? image.id
        guard !names.isEmpty else {
            return "\(reference) будет удалён из гостя. Понадобится — скачается заново."
        }
        return "\(names.joined(separator: ", ")). Они продолжат работать, но перезапустить их без образа не получится — образ скачается заново."
    }

    private func toggleSelection(_ image: ImageSummary) {
        if selected.contains(image.id) {
            selected.remove(image.id)
        } else {
            selected.insert(image.id)
        }
    }

    private func deleteSelected(_ targets: [ImageSummary]) async {
        selected.removeAll()
        selecting = false
        for image in targets {
            await model.deleteImage(image)
        }
    }

    private func imageCard(_ image: ImageSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(image.repoTags.first.map(shortReference) ?? "<none>")
                    .font(.caption.monospaced())
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            if image.id.hasPrefix("downloading-") {
                Text("скачивается…")
                    .font(.caption2)
                    .foregroundStyle(.tint)
            } else {
                Text(image.sizeBytes > 0
                     ? ByteCountFormatter.string(fromByteCount: image.sizeBytes, countStyle: .file)
                     : "? Б")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if !image.id.hasPrefix("pending-"), !image.id.hasPrefix("downloading-") {
                Text(String(image.id.replacingOccurrences(of: "sha256:", with: "").prefix(12)))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: ServiceCardView.cardHeight, alignment: .topLeading)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .topTrailing) {
            if selecting {
                Image(systemName: selected.contains(image.id) ? "checkmark.circle.fill" : "circle")
                    .font(.footnote)
                    .foregroundStyle(selected.contains(image.id) ? Color.accentColor : Color.secondary)
                    .padding(6)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture {
            if selecting { toggleSelection(image) }
        }
        .contextMenu {
            if !selecting {
                // «Создать контейнер» из образа: имя уже известно, набирать его
                // руками незачем.
                Button {
                    createContainerImage = image.repoTags.first.map(shortReference) ?? image.id
                    showingCreateContainer = true
                } label: {
                    Label("Создать контейнер", systemImage: "shippingbox")
                }
                Button(role: .destructive) {
                    pendingDelete = image
                } label: {
                    Label("Удалить", systemImage: "trash")
                }
            }
        }
    }

    /// Время скачивания как `0:35`: секунды на глазах растут, а «35 с» в
    /// баннере читается как «осталось».
    private static func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func shortReference(_ tag: String) -> String {
        tag
            .replacingOccurrences(of: "docker.io/library/", with: "")
            .replacingOccurrences(of: "docker.io/", with: "")
    }

    /// Строка «Нужно скачать»: вынесена из `body`, иначе проверка типов на
    /// большом теле экрана упирается в таймаут компилятора.
    @ViewBuilder
    private func missingImageRow(_ missing: AppModel.MissingImage) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle")
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(shortReference(missing.reference))
                    .font(.caption.monospaced())
                    .lineLimit(1)
                Text(missing.serviceTitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Скачать") {
                model.downloadImage(image: missing.reference)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(10)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Скачивание образа: имя и сервер, с которого брать. Раньше это было полем в
/// настройках контейнера, но скачивание — отдельное действие.
struct DownloadImageView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var image = ""
    @State private var registry = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Образ") {
                    TextField("nginx:alpine", text: $image, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(1...3)
                        .font(.body.monospaced())
                }
                Section("Сервер") {
                    TextField("docker.io, mirror.gcr.io", text: $registry, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(1...3)
                        .font(.body.monospaced())
                }
            }
            .navigationTitle("Скачать образ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Скачать") {
                        let name = image
                        let host = registry
                        dismiss()
                        model.downloadImage(image: name, registry: host)
                    }
                    .disabled(image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

/// Тома: именованное хранилище для данных, которые должны пережить контейнер.
struct VolumesView: View {
    @Environment(AppModel.self) private var model
    @State private var searchText = ""
    @State private var filter: VolumeFilter = .all
    @State private var showingCreate = false
    @State private var newName = ""
    @State private var pendingDelete: VolumeSummary?
    @State private var pendingReset: VolumeSummary?
    @State private var showingUnusedCleanup = false
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var pendingBatchVolumes: [String] = []

    enum VolumeFilter: String, CaseIterable {
        case all = "Все"
        case used = "Нужны сервисам"
        case unused = "Не используются"
    }

    /// Сетка подстраивается под ширину — та же, что у контейнеров и образов.
    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 12)]

    /// Сколько сервисов ссылается на каждый том. Считаем один раз на отрисовку:
    /// тома и сервисы меняются только при обновлении состояния.
    private var usage: [String: Int] {
        var counts: [String: Int] = [:]
        for service in model.allServices {
            for raw in service.volumes {
                let name = raw.split(separator: ":", maxSplits: 1).first.map(String.init) ?? raw
                guard !name.isEmpty else { continue }
                counts[name, default: 0] += 1
            }
        }
        return counts
    }

    private var usedNames: Set<String> { Set(usage.keys) }

    private var visibleVolumes: [VolumeSummary] {
        let needle = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        var items = model.volumes
        if !needle.isEmpty {
            items = items.filter { $0.name.lowercased().contains(needle) }
        }
        switch filter {
        case .all: break
        case .used: items = items.filter { usedNames.contains($0.name) }
        case .unused: items = items.filter { !usedNames.contains($0.name) }
        }
        // Тома идут по имени: единственный ключ, по которому их ищут, — имя,
        // и отдельное меню сортировки было лишним нажатием.
        return items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        ScrollView {
            if model.volumes.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "externaldrive")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("Томов нет. Нажми «+» и создай том — данные в нём останутся, даже если контейнер пересоздать.")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 60)
                .padding(.horizontal, 32)
            } else if visibleVolumes.isEmpty {
                SearchEmptyView(query: searchText, filter: filter.rawValue) {
                    searchText = ""
                    filter = .all
                }
            } else {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(visibleVolumes) { volume in
                        volumeCard(volume)
                    }
                }
                .padding(12)
            }
        }
        .navigationTitle("Тома")
        .searchable(text: $searchText, prompt: "Имя тома")
        .refreshable { await model.refreshEngineState() }
        .task {
            while !Task.isCancelled {
                await model.refreshEngineState()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .toolbar {
            if !selecting {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        newName = ""
                        showingCreate = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Создать том")
                }
            }
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(selected.count == model.volumes.count ? "Снять все" : "Выбрать все") {
                        if selected.count == model.volumes.count {
                            selected.removeAll()
                        } else {
                            selected = Set(model.volumes.map { $0.id })
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        // Данные в томах пропадают навсегда: сначала число и
                        // список, потом удаление.
                        pendingBatchVolumes = model.volumes
                            .filter { selected.contains($0.id) }
                            .map { $0.name }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityLabel("Удалить выбранные")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingUnusedCleanup = true
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel("Убрать неиспользуемые")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") {
                        selecting = false
                        selected.removeAll()
                    }
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            Task { await model.refreshEngineState() }
                        } label: {
                            Label("Обновить", systemImage: "arrow.clockwise")
                        }
                        Button {
                            selecting = true
                        } label: {
                            Label("Выбрать несколько", systemImage: "checkmark.circle")
                        }
                        Divider()
                        Picker("Показывать", selection: $filter) {
                            ForEach(VolumeFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Настройки томов")
                }
            }
        }
        .confirmationDialog(
            "Убрать неиспользуемые тома?",
            isPresented: $showingUnusedCleanup,
            titleVisibility: .visible
        ) {
            Button("Убрать", role: .destructive) {
                Task { await model.removeUnusedVolumes() }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Будут удалены тома, которые не указаны ни в одном сервисе. Данные в них пропадут.")
        }
        .confirmationDialog(
            "Удалить \(pendingBatchVolumes.count) \(RussianPlural.form(pendingBatchVolumes.count, one: "том", few: "тома", many: "томов"))?",
            isPresented: Binding(
                get: { !pendingBatchVolumes.isEmpty },
                set: { if !$0 { pendingBatchVolumes = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) {
                let names = pendingBatchVolumes
                pendingBatchVolumes = []
                selected.removeAll()
                selecting = false
                Task { await model.deleteVolumes(names: names) }
            }
            Button("Отмена", role: .cancel) { pendingBatchVolumes = [] }
        } message: {
            Text("Данные в томах будут удалены навсегда. Контейнеры, которые их используют, потеряют файлы: \(pendingBatchVolumes.joined(separator: ", ")).")
        }
        .sheet(isPresented: $showingCreate) {
            NavigationStack {
                Form {
                    Section("Имя тома") {
                        TextField("data", text: $newName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.body.monospaced())
                    }
                }
                .navigationTitle("Новый том")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Отмена") { showingCreate = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Создать") {
                            let name = newName
                            showingCreate = false
                            Task { await model.createVolume(name: name) }
                        }
                        .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .confirmationDialog(
            "Удалить том?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { volume in
            Button("Удалить", role: .destructive) {
                let target = volume
                pendingDelete = nil
                Task { await model.deleteVolume(target) }
            }
            Button("Отмена", role: .cancel) { pendingDelete = nil }
        } message: { volume in
            Text("Данные в томе \(volume.name) будут удалены навсегда.")
        }
        .confirmationDialog(
            "Сбросить данные?",
            isPresented: Binding(
                get: { pendingReset != nil },
                set: { if !$0 { pendingReset = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingReset
        ) { volume in
            Button("Сбросить", role: .destructive) {
                let name = volume.name
                pendingReset = nil
                Task { await model.resetVolume(name: name) }
            }
            Button("Отмена", role: .cancel) { pendingReset = nil }
        } message: { volume in
            Text("Том \(volume.name) будет удалён и создан пустым. Данные внутри пропадут.")
        }
    }

    private func toggleSelection(_ volume: VolumeSummary) {
        if selected.contains(volume.id) {
            selected.remove(volume.id)
        } else {
            selected.insert(volume.id)
        }
    }

    /// «не используется» или «используется в 2 сервисах» — тома занимают место,
    /// и видно, чем именно: так понятно, что попадёт под чистку.
    private func usageLabel(_ volume: VolumeSummary) -> String {
        let count = usage[volume.name] ?? 0
        guard count > 0 else { return "не используется" }
        return "используется в \(count) сервисах"
    }

    private func volumeCard(_ volume: VolumeSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(volume.name)
                .font(.caption.monospaced())
                .lineLimit(2)
            Spacer(minLength: 0)
            Text(usageLabel(volume))
                .font(.caption2)
                .foregroundStyle(usedNames.contains(volume.name) ? .secondary : .tertiary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: ServiceCardView.cardHeight, alignment: .topLeading)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .topTrailing) {
            if selecting {
                Image(systemName: selected.contains(volume.id) ? "checkmark.circle.fill" : "circle")
                    .font(.footnote)
                    .foregroundStyle(selected.contains(volume.id) ? Color.accentColor : Color.secondary)
                    .padding(6)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture {
            if selecting { toggleSelection(volume) }
        }
        .contextMenu {
            if !selecting {
                Button {
                    pendingReset = volume
                } label: {
                    Label("Сбросить данные", systemImage: "arrow.counterclockwise")
                }
                Button(role: .destructive) {
                    pendingDelete = volume
                } label: {
                    Label("Удалить", systemImage: "trash")
                }
            }
        }
    }
}

/// Настройки приложения: среда, логи, диагностика, очистка — по разделам.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var address = LocalNetwork.address()
    @State private var notifyOnPause = PauseNotifier.isEnabled

    var body: some View {
        List {
            Section("Адрес телефона") {
                if let address {
                    LabeledContent("IP") {
                        Text(address)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                } else {
                    Text("нет сети")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button("Обновить") { address = LocalNetwork.address() }
            }

            Section("Среда") {
                HStack {
                    Text("Движок")
                    Spacer()
                    EngineBadge(state: model.engineState, phase: model.enginePhase)
                }
                NavigationLink("Ресурсы") { ResourcesView() }
                Button("Перезапустить движок") {
                    Task { await model.restart() }
                }
                .disabled(model.isPreparingGuest)
            }

            Section("Фон") {
                // Прямо говорим, что среда не переживает сворачивание: обещать
                // фоновую работу нельзя, iOS приостановит приложение.
                Text("Сервисы работают, пока Stead открыт. При сворачивании система приостанавливает приложение вместе со средой, поэтому открывай сервисы в самом Stead, а не в Safari.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Toggle("Уведомлять о приостановке", isOn: $notifyOnPause)
                    .onChange(of: notifyOnPause) { _, value in
                        Task {
                            await model.setNotifyOnPause(value)
                            notifyOnPause = model.notifyOnPause
                        }
                    }
            }

            Section("Диагностика") {
                NavigationLink("Состояние и логи") { DiagnosticsHubView() }
            }

        }
        .navigationTitle("Настройки")
    }
}

struct DiagnosticsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            Section("Что видит приложение") {
                if model.diagnostics.isEmpty {
                    Text("ещё не собиралось")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(model.diagnostics.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }

            Section {
                Button("Собрать заново") { model.runDiagnostics() }
                Button("Удалить распакованное", role: .destructive) { model.resetGuest() }
            } footer: {
                Text("Удаление заставляет приложение распаковать образ среды с нуля — это и есть повторная попытка.")
            }

            // Один источник правды на все три вопроса: работает ли движок,
            // ответил ли демон, распаковалась ли среда. Раньше единственная
            // строка «Среда» отвечала на второй вопрос словами третьего.
            Section("Среда") {
                LabeledContent("Движок") {
                    EngineBadge(state: model.engineState, phase: model.enginePhase)
                }
                LabeledContent("Docker") {
                    Text(model.dockerVersion.map { "отвечает, API \($0)" } ?? "не отвечает")
                        .font(.callout.monospaced())
                        .foregroundStyle(model.dockerVersion == nil ? .secondary : .primary)
                }
                LabeledContent("Распаковка среды", value: model.guestStatus)
            }

            if !model.running.isEmpty {
                Section("Запущенные сервисы") {
                    ForEach(model.running) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(item.title)  \(item.shortContainerID)")
                                .font(.callout.monospaced())
                            Text(item.url?.absoluteString ?? "порт не опубликован")
                                .font(.caption.monospaced())
                                .foregroundStyle(item.url == nil ? .secondary : .primary)
                        }
                    }
                }
            }

            Section("Docker API") {
                if model.dockerAPILog.isEmpty {
                    Text("пока пусто: запросов к демону не было")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(model.dockerAPILog.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                }
                Button("Обновить лог") { model.refreshDockerLog() }
            }
        }
        .navigationTitle("Диагностика")
        .onAppear {
            model.runDiagnostics()
            model.refreshDockerLog()
        }
    }
}

struct ServiceDetailView: View {
    let service: CatalogService
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var showingDelete = false
    @State private var showingEdit = false
    @State private var browsing: BrowserTarget?
    @State private var confirmingSafari = false

    var body: some View {
        List {
            Section("Образ") {
                LabeledContent("Имя", value: service.imageReference)
                LabeledContent("Память", value: "\(service.memoryLimitMB) МБ")
                LabeledContent("Порты", value: service.ports.joined(separator: ", "))
            }

            Section("Запуск") {
                if let running = model.runningService(for: service) {
                    LabeledContent("Контейнер", value: running.shortContainerID)
                    // Открываем внутри приложения: Safari свернул бы Stead и
                    // остановил бы среду вместе с сервисом.
                    if let target = model.browserTarget(for: service) {
                        Button {
                            browsing = target
                        } label: {
                            Label("Открыть в приложении", systemImage: "globe")
                        }
                    }
                    if let url = running.url {
                        Button {
                            confirmingSafari = true
                        } label: {
                            Label("Открыть в Safari", systemImage: "safari")
                        }
                    }
                    Button(role: .destructive) {
                        Task { await model.stopService(service) }
                    } label: {
                        HStack(spacing: 8) {
                            Text(model.isStopping(serviceID: service.id) ? "Останавливаю…" : "Остановить")
                            if model.isStopping(serviceID: service.id) {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(model.isStopping(serviceID: service.id))
                } else {
                    Button {
                        model.start(service)
                    } label: {
                        HStack(spacing: 8) {
                            Text("Запустить")
                            if model.isBusy(serviceID: service.id) {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(model.isBusy(serviceID: service.id) || model.isStopping(serviceID: service.id) || model.engineState != .ready)
                }

                if let error = model.serviceError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            if !service.volumes.isEmpty {
                Section("Тома") {
                    ForEach(service.volumes, id: \.self) { volume in
                        Text(volume).font(.callout.monospaced())
                    }
                }
            }

            if model.runningService(for: service) != nil {
                Section("Логи") {
                    NavigationLink("Логи сервиса") { ServiceLogsView(service: service) }
                }
            }

            if service.origin == .custom {
                Section {
                    Button {
                        showingEdit = true
                    } label: {
                        Label("Изменить настройки", systemImage: "square.and.pencil")
                    }
                    .disabled(model.isRunning(serviceID: service.id))
                } footer: {
                    if model.isRunning(serviceID: service.id) {
                        Text("Пока контейнер запущен, настройки не меняются: останови его, чтобы отредактировать.")
                    }
                }
            }

            if service.origin == .custom {
                Section {
                    Button(role: .destructive) {
                        showingDelete = true
                    } label: {
                        Label("Удалить сервис", systemImage: "trash")
                    }
                } footer: {
                    Text("Удаляется только запись о сервисе, данные в томах остаются в госте.")
                }
            }

        }
        .navigationTitle(service.title)
        .alert("Удалить сервис?", isPresented: $showingDelete) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                model.deleteCustomService(id: service.id)
                dismiss()
            }
        } message: {
            Text("Запись исчезнет из списка. Данные в томах останутся в госте.")
        }
        .sheet(isPresented: $showingEdit) {
            ServiceFormView(editing: service)
        }
        .fullScreenCover(item: $browsing) { target in
            BrowserView(target: target)
        }
        .confirmationDialog(
            "Открыть в Safari?",
            isPresented: $confirmingSafari,
            titleVisibility: .visible
        ) {
            Button("Открыть в Safari") {
                if let url = model.url(for: service) {
                    UIApplication.shared.open(url)
                }
            }
            Button("Остаться", role: .cancel) {}
        } message: {
            Text("Safari вытеснит приложение из памяти: сервис остановится, пока ты не вернёшься.")
        }
    }

}

struct ResourcesView: View {
    @Environment(AppModel.self) private var model
    @State private var memoryMB: Double = 2048
    @State private var cpus: Double = 2
    @State private var showingWarning = false

    var body: some View {
        Form {
            Section("Память среды") {
                Slider(value: $memoryMB, in: 1024...3072, step: 256) {
                    Text("Память")
                } minimumValueLabel: {
                    Text("1 ГБ").font(.caption2)
                } maximumValueLabel: {
                    Text("3 ГБ").font(.caption2)
                }
                LabeledContent("Выбрано", value: "\(Int(memoryMB)) МБ")
            }

            Section("Ядра") {
                Stepper("\(Int(cpus)) ядра", value: $cpus, in: 1...4)
            }

            Section {
                Text("Изменение ресурсов пересоздаёт среду: повторный запуск займёт около двух минут, данные сервисов сохранятся.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Применить") {
                    showingWarning = true
                }
            }
        }
        .navigationTitle("Ресурсы")
        .alert("Перезапустить среду?", isPresented: $showingWarning) {
            Button("Отмена", role: .cancel) {}
            Button("Перезапустить", role: .destructive) {
                model.changeResources(memoryMB: Int(memoryMB), cpus: Int(cpus))
            }
        } message: {
            Text("Среда загрузится заново. Запущенные сервисы будут перезапущены, тома и образы останутся на месте.")
        }
    }
}

/// Подменю «Диагностика»: состояние среды и логи рядом, но не в одной куче.
struct DiagnosticsHubView: View {
    var body: some View {
        List {
            NavigationLink {
                DiagnosticsView()
            } label: {
                Label("Состояние", systemImage: "gauge.with.dots.needle.bottom.50percent")
            }
            NavigationLink {
                LogsView()
            } label: {
                Label("Логи", systemImage: "doc.text.magnifyingglass")
            }
        }
        .navigationTitle("Диагностика")
    }
}

/// Логи движка и Docker — отдельный экран, а не главный список.
///
/// Разделены намеренно: «Движок» отвечает на вопрос «как загружаются QEMU,
/// Alpine и dockerd», «Docker» — «что приложение просит у демона и что он
/// отвечает». Смешивать их в одном потоке бесполезно: у них разный ритм и
/// разный адресат.
struct LogsView: View {
    @Environment(AppModel.self) private var model
    @State private var tab = Tab.engine
    @State private var engineLines: [String] = []
    @State private var consoleLines: [String] = []
    @State private var qemuLines: [String] = []
    @State private var dockerLines: [String] = []
    @State private var guestDockerLines: [String] = []
    @State private var apiLines: [String] = []
    @State private var showingClearConfirmation = false

    enum Tab: String, CaseIterable {
        case engine = "Движок"
        case docker = "Docker"
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Раздел", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)

            List {
                switch tab {
                case .engine:
                    section("Шаги запуска", engineLines)
                    section("QEMU (stderr)", qemuLines)
                    section("Консоль гостя", consoleLines)
                case .docker:
                    section("Запросы приложения к Docker", apiLines)
                    section("dockerd в госте", guestDockerLines)
                }
            }
            .listStyle(.plain)
        }
        .navigationTitle("Логи")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("Обновить")
            }
            ToolbarItem(placement: .topBarTrailing) {
                // Очистка журнала — в меню, а не иконкой рядом с «Обновить»:
                // одно случайное нажатие стирало журнал, по которому разбираются
                // с остальными проблемами.
                Menu {
                    Button(role: .destructive) {
                        showingClearConfirmation = true
                    } label: {
                        Label("Очистить логи…", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Ещё")
            }
        }
        .confirmationDialog(
            "Очистить логи?",
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("Очистить", role: .destructive) {
                model.clearLogs()
                refresh()
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Журнал QEMU, консоли гостя и запросов к Docker будет стёрт. Восстановить его нельзя.")
        }
        .task { refresh() }
    }

    @ViewBuilder
    private func section(_ title: String, _ lines: [String]) -> some View {
        Section(title) {
            if lines.isEmpty {
                Text("пусто")
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            } else {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func refresh() {
        engineLines = Array(model.launchLog.suffix(200))
        qemuLines = model.engineLogTail()
        consoleLines = model.guestConsoleTail()
        model.refreshDockerLog()
        apiLines = model.dockerAPILog
        guestDockerLines = model.guestDockerLogTail()
    }
}

/// Логи одного сервиса: то, что контейнер печатает в stdout/stderr.
struct ServiceLogsView: View {
    let service: CatalogService
    @Environment(AppModel.self) private var model
    @State private var text = "загружаю…"

    var body: some View {
        ScrollView {
            Text(text)
                .font(.caption2.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle(service.title)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await reload() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("Обновить")
            }
        }
        .task { await reload() }
    }

    private func reload() async {
        text = await model.loadServiceLogs(for: service)
    }
}
/// Сырой текст ошибки: домен, код, адрес демона.
///
/// Отдельный экран, а не текст в алерте: в алерте важен ответ «что делать», а
/// код нужен редко и мешает. Здесь его можно выделить и скопировать.
struct ErrorDetailsView: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("Подробности")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
    }
}

/// «Ничего не найдено»: поиск или фильтр скрыли всё содержимое.
///
/// Раньше ветка была только для «объектов нет вообще», и на пустом результате
/// поиска под строкой оставался чёрный экран без выхода.
struct SearchEmptyView: View {
    let query: String
    let filter: String
    let onReset: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Ничего не найдено")
                .font(.footnote)
                .foregroundStyle(.primary)
            Text(message)
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("Сбросить поиск", action: onReset)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
        .padding(.horizontal, 32)
    }

    private var message: String {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            return "По запросу «\(trimmed)» ничего нет."
        }
        return "В фильтре «\(filter)» пусто."
    }
}
