// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore
import UIKit

/// Булево «показано ли» для диалогов и шторок.
///
/// Inline `Binding(get:set:)` внутри цепочки модификаторов стоит компилятору
/// слишком дорого: на большом экране он уходит в type-check timeout. Одна
/// функция на весь файл убирает эти замыкания из выражений.
private func isPresent<Value>(_ value: Value?, clearing clear: @escaping () -> Void) -> Binding<Bool> {
    Binding(get: { value != nil }, set: { if !$0 { clear() } })
}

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
    /// Карточка, для которой открыли «Открыть на другом устройстве»: адрес и
    /// QR-код нужны и работающему сервису с опубликованным портом.
    @State private var elsewhere: AppModel.ServiceCard?
    @State private var logsFor: AppModel.ServiceCard?
    @State private var pendingDelete: AppModel.ServiceCard?
    @State private var pendingBatchDelete: [AppModel.ServiceCard] = []
    @State private var pendingReset: AppModel.ServiceCard?
    @State private var showingOrphanCleanup = false
    /// Импорт настроек сервиса из файла: разбор, показ «что будет создано» и
    /// отчёт живут на одном экране.
    @State private var showingImport = false
    @State private var pendingRemove: AppModel.ServiceCard?
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var cloneError: String?
    @State private var searchText = ""
    @State private var filter: CardFilter = .all
    @State private var showingGroupPicker = false
    @State private var showingFailureLogs = false
    @State private var failureDetail: String?
    /// «Подробности» неудачного запуска: причина, совет и журнал попытки.
    @State private var startFailureText: String?
    @State private var renamingGroup: ServiceGroup?
    @State private var renameText = ""
    /// id карточки, у которой правят пользовательское имя: правится **только**
    /// оно, docker-имя контейнера не меняется.
    @State private var renamingCardID: String?
    @State private var cardRenameText = ""
    @State private var cardRenameError: String?
    @State private var deletingGroup: ServiceGroup?
    @State private var groupError: String?

    /// Сетка подстраивается под ширину: на телефоне одна карточка в строку,
    /// на iPad — столько, сколько влезет. Адрес сервиса иначе не помещается.
    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 12)]

    enum CardFilter: String, CaseIterable {
        case all, running, stopped

        /// Подпись пункта — из каталога: `rawValue` остаётся кодом фильтра,
        /// а не текстом на экране, иначе язык бы не менялся.
        var title: String {
            switch self {
            case .all: return L("containers.filter.all")
            case .running: return L("containers.filter.running")
            case .stopped: return L("containers.filter.stopped")
            }
        }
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
        // Порядок — из ядра и полный: при равных имени и состоянии решает id.
        // Раньше сравнение было неполным, порядок выходил произвольным, и строки
        // переезжали под открытым меню (владелец: «зажал excalidraw — открылись
        // настройки memos»). Дубли id невозможны: `CardOrdering.unique` оставляет
        // по одной карточке на id.
        return CardOrdering.sorted(
            CardOrdering.unique(cards, id: { $0.id }),
            running: { $0.isRunning },
            name: { $0.name },
            id: { $0.id }
        )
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
    /// Отметки — id, поэтому после удаления соседа они остаются на тех же
    /// контейнерах, а не съезжают на освободившееся место.
    private var selectedCards: [AppModel.ServiceCard] {
        CardSelection.selected(selected, from: model.cards, id: { $0.id })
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

    /// Карточка по её id **в момент действия**.
    ///
    /// Меню и свайпы держат не снимок карточки и не её позицию, а id: строку
    /// могли пересортировать или список обновился за те секунды, что меню
    /// открыто. Действие берёт сервис заново по id — и попадает в тот
    /// контейнер, на который нажали, даже если карточка успела переехать.
    /// Карточки нет — делать нечего, меню просто закрывается: к соседу,
    /// занявшему её место, действие не применяется (`CardSelectionTests`).
    private func liveCard(_ id: String) -> AppModel.ServiceCard? {
        CardSelection.resolve(id, in: model.cards, id: { $0.id })
    }

    /// Возвращает конкретный тип, а не `some View`: в `GroupBlockView` эта
    /// функция передаётся замыканием, и с непрозрачным типом компилятор
    /// уходил в type-check timeout на большом view-builder'е.
    private func cardView(_ card: AppModel.ServiceCard) -> ServiceCardView {
        let cardID = card.id
        return ServiceCardView(
            card: card,
            busy: model.isBusy(serviceID: card.id),
            recovering: model.isRecovering(serviceID: card.id),
            phase: model.phase(for: card.id)
                ?? model.importPhaseTitle(for: card.subtitle).map(coreText)
                ?? downloadPhase(for: card)
                ?? (model.isBusy(serviceID: card.id) ? L("containers.phase.starting") : nil),
            start: model.startButton(serviceID: card.id),
            importStatus: model.isImportingImage(card.subtitle)
                ? model.imageStatus(for: card.subtitle)
                : nil,
            stop: model.stopButton(serviceID: card.id),
            onStart: {
                if let service = liveCard(cardID)?.service { model.start(service) }
            },
            onCancelStart: {
                if let service = liveCard(cardID)?.service { model.cancelStart(service) }
            },
            onStop: {
                guard let live = liveCard(cardID), let service = live.service else { return }
                // Пока идёт запуск, кнопка означает «отменить запуск».
                if model.isBusy(serviceID: service.id) {
                    model.cancelStart(service)
                } else {
                    Task { await model.stopService(service) }
                }
            },
            onForceStop: {
                guard let service = liveCard(cardID)?.service else { return }
                Task { await model.forceStopService(service) }
            },
            onLogs: { logsFor = liveCard(cardID) ?? card },
            onOpen: { opened = liveCard(cardID) ?? card },
            onOpenBrowser: {
                if let live = liveCard(cardID) { browsing = model.browserTarget(for: live) }
            },
            onOpenElsewhere: { elsewhere = liveCard(cardID) ?? card },
            onEdit: {
                if let service = liveCard(cardID)?.service { editing = service }
            },
            onRename: {
                // Имя берём из живого списка: шторка должна открыться с тем,
                // что видно сейчас.
                cardRenameText = liveCard(cardID)?.name ?? ""
                renamingCardID = cardID
            },
            onClone: {
                guard let service = liveCard(cardID)?.service else { return }
                // Клон создаётся сразу: имя приложение выдаёт само
                // (`<имя>-<id4>-copy`), шторки с предзаполненным именем нет.
                // Переименовать копию можно потом, в настройках.
                do {
                    try model.cloneService(service)
                } catch {
                    cloneError = "\(error)"
                }
            },
            onResetData: { if let live = liveCard(cardID) { pendingReset = live } },
            onRecreate: {
                guard let service = liveCard(cardID)?.service else { return }
                Task { await model.recreateService(service) }
            },
            onResetState: {
                guard let service = liveCard(cardID)?.service else { return }
                Task { await model.resetServiceState(service) }
            },
            onShowFailure: { startFailureText = model.startFailureDetails(for: cardID) },
            onRemove: { if let live = liveCard(cardID) { pendingRemove = live } },
            onDelete: { if let live = liveCard(cardID) { pendingDelete = live } },
            selectionTick: selecting ? selected.contains(cardID) : nil,
            onToggleSelect: {
                if selected.contains(cardID) { selected.remove(cardID) } else { selected.insert(cardID) }
            }
        )
    }

    /// Состояние загрузки образа, который нужен карточке: то же самое, что
    /// показывает вкладка «Образы» — из одной модели загрузок.
    private func downloadPhase(for card: AppModel.ServiceCard) -> String? {
        guard let download = model.download(for: card.subtitle) else { return nil }
        return coreText(DownloadStatus.short(download))
    }

    var body: some View {
        presentations(chrome)
    }

    /// Экран без шторок и диалогов: цепочку презентаций держим отдельно —
    /// одно выражение на полтораста строк компилятор Xcode не берёт
    /// (type-check timeout), локальный SwiftPM-тулчейн берёт.
    private var chrome: some View {
        content
        .navigationTitle(L("tab.containers"))
        .safeAreaInset(edge: .top) {
            VStack(spacing: 0) {
                engineBootingBanner
                engineFailedBanner
                snapshotUnavailableBanner
            }
        }
        .searchable(text: $searchText, prompt: L("containers.search.prompt"))
        .task {
            // Опрос, пока вкладка открыта: контейнер может упасть сам, и без
            // этого карточка продолжала показывать «работает» и ссылку.
            while !Task.isCancelled {
                await model.refreshEngineState()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .toolbar { containerToolbar }
    }

    /// Шторки, диалоги и алерты экрана.
    private func presentations<Base: View>(_ base: Base) -> some View {
        base
        .sheet(isPresented: $showingImport) {
            ImportServiceConfigView()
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
            L("containers.rename.title"),
            isPresented: isPresent(renamingCardID, clearing: { renamingCardID = nil }),
            presenting: renamingCardID
        ) { cardID in
            TextField(L("common.name"), text: $cardRenameText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                // Лишнее не набирается: предел виден в подписи, а отказ после
                // нажатия «Сохранить» здесь показать негде — это диалог.
                .onChange(of: cardRenameText) { _, value in
                    let limited = DisplayNameRule.limited(value)
                    if limited.truncated { cardRenameText = limited.value }
                }
            Button(L("common.save")) {
                // Меняется только имя на экране: движок не нужен, поэтому
                // переименование работает и при выключенном Docker.
                do {
                    let warning = try model.renameService(id: cardID, to: cardRenameText)
                    if let warning { model.flash(warning) }
                } catch {
                    cardRenameError = "\(error)"
                }
                renamingCardID = nil
            }
            Button(L("common.cancel"), role: .cancel) { renamingCardID = nil }
        } message: { _ in
            Text(L("containers.rename.message", DisplayNameRule.maxLength))
        }
        .alert(
            L("containers.rename.failed"),
            isPresented: isPresent(cardRenameError, clearing: { cardRenameError = nil }),
        ) {
            Button(L("common.ok"), role: .cancel) { cardRenameError = nil }
        } message: {
            Text(cardRenameError ?? "")
        }
        .alert(
            L("containers.group.rename.title"),
            isPresented: isPresent(renamingGroup, clearing: { renamingGroup = nil }),
            presenting: renamingGroup
        ) { group in
            TextField(L("common.groupName"), text: $renameText)
            Button(L("common.save")) {
                do {
                    try model.renameGroup(group.id, to: renameText)
                } catch {
                    groupError = "\(error)"
                }
                renamingGroup = nil
            }
            Button(L("common.cancel"), role: .cancel) { renamingGroup = nil }
        } message: { group in
            Text(L("containers.group.rename.message", group.name))
        }
        .alert(
            L("containers.group.rename.failed"),
            isPresented: isPresent(groupError, clearing: { groupError = nil }),
        ) {
            Button(L("common.ok"), role: .cancel) { groupError = nil }
        } message: {
            Text(groupError ?? "")
        }
        .confirmationDialog(
            L("containers.group.delete.title"),
            isPresented: isPresent(deletingGroup, clearing: { deletingGroup = nil }),
            titleVisibility: .visible,
            presenting: deletingGroup
        ) { group in
            Button(L("containers.group.delete.confirm"), role: .destructive) {
                model.deleteGroup(group.id)
                deletingGroup = nil
            }
            Button(L("common.cancel"), role: .cancel) { deletingGroup = nil }
        } message: { group in
            Text(L("containers.group.delete.message", group.name))
        }
        .confirmationDialog(
            L("containers.remove.title"),
            isPresented: isPresent(pendingRemove, clearing: { pendingRemove = nil }),
            titleVisibility: .visible,
            presenting: pendingRemove
        ) { card in
            Button(L("common.delete"), role: .destructive) {
                let id = card.containerID
                pendingRemove = nil
                if let id { Task { await model.removeContainer(id: id) } }
            }
            Button(L("common.cancel"), role: .cancel) { pendingRemove = nil }
        } message: { card in
            Text(L("containers.remove.message", card.name))
        }
        .confirmationDialog(
            L("containers.orphans.title"),
            isPresented: $showingOrphanCleanup,
            titleVisibility: .visible
        ) {
            Button(L("common.remove"), role: .destructive) {
                Task { await model.removeContainersWithoutService() }
            }
            Button(L("common.cancel"), role: .cancel) {}
        } message: {
            Text(L("containers.orphans.message"))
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
        .sheet(item: $elsewhere) { card in
            OpenElsewhereView(
                title: card.name,
                port: card.hostPort ?? 0,
                deviceName: model.deviceDisplayName
            )
        }
        // Один путь открытия сервиса — системный Safari внутри приложения.
        // Своего окна с адресной строкой и кнопками больше нет (`SafariView`):
        // подменять поведение Safari нечем и не нужно.
        .fullScreenCover(item: $browsing, onDismiss: { browsing = nil }) { target in
            SafariView(url: target.url)
                .ignoresSafeArea()
                .accessibilityIdentifier("browser")
        }
        .confirmationDialog(
            L("containers.delete.title"),
            isPresented: isPresent(pendingDelete, clearing: { pendingDelete = nil }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { card in
            Button(L("common.delete"), role: .destructive) {
                if let service = card.service {
                    model.deleteCustomService(id: service.id)
                } else if let id = card.containerID {
                    // Контейнер без сервиса («работает без сервиса») — осиротевшая
                    // запись: удаление обязано работать и для неё, иначе карточка
                    // остаётся с красной корзиной без объяснений.
                    Task { await model.removeContainer(id: id, title: card.name) }
                }
                pendingDelete = nil
            }
            Button(L("common.cancel"), role: .cancel) { pendingDelete = nil }
        } message: { card in
            Text(L("containers.delete.message", card.title))
        }
        .confirmationDialog(
            batchDeleteTitle,
            isPresented: showingBatchDelete,
            titleVisibility: .visible
        ) {
            Button(L("common.delete"), role: .destructive) {
                let cards = pendingBatchDelete
                pendingBatchDelete = []
                selected.removeAll()
                selecting = false
                Task { await deleteCards(cards) }
            }
            Button(L("common.cancel"), role: .cancel) { pendingBatchDelete = [] }
        } message: {
            Text(L("containers.delete.batch.message", pendingBatchDelete.map(\.name).joined(separator: ", ")))
        }
        .confirmationDialog(
            L("common.resetData.confirm"),
            isPresented: isPresent(pendingReset, clearing: { pendingReset = nil }),
            titleVisibility: .visible,
            presenting: pendingReset
        ) { card in
            Button(L("common.reset"), role: .destructive) {
                guard let service = card.service else { return }
                let target = service
                pendingReset = nil
                Task { await model.resetData(for: target) }
            }
            Button(L("common.cancel"), role: .cancel) { pendingReset = nil }
        } message: { card in
            Text(L("containers.reset.message", card.name))
        }
        .alert(
            L("containers.clone.failed"),
            isPresented: isPresent(cloneError, clearing: { cloneError = nil }),
        ) {
            Button(L("common.ok"), role: .cancel) { cloneError = nil }
        } message: {
            Text(cloneError ?? "")
        }
        .sheet(isPresented: isPresent(startFailureText, clearing: { startFailureText = nil })) {
            ErrorDetailsView(text: startFailureText ?? "")
        }
    }

    /// Содержимое вкладки отдельной функцией: одно выражение body на 370
    /// строк не проходит тайпчек компилятора (type-check timeout в CI).
    @ViewBuilder
    private var content: some View {
        ScrollView {
            if model.cards.isEmpty {
                ContentUnavailableView {
                    Label(L("containers.empty.title"), systemImage: "shippingbox")
                } description: {
                    Text(L("containers.empty.message"))
                }
                .padding(.top, 40)
            } else if visibleCards.isEmpty {
                SearchEmptyView(query: searchText, filter: filter.title) {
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
                            onToggleNetwork: {
                                model.setGroupNetwork(group.id, enabled: !group.sharesNetwork)
                            },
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
    }

    /// Среда поднимается: экран живой, и это надо сказать словами.
    ///
    /// Замер 13.12 (`scripts/measure/boot-ui.py`, `docs/ui-during-boot.md`):
    /// вкладки и настройки отвечают на `t+10 с`, пока гость грузится, — мёртв
    /// не интерфейс, а только содержимое, которое спрашивает демона. Баннер
    /// говорит две вещи, которых не хватало: сколько уже ждём и что остальным
    /// пользоваться можно.
    ///
    /// Это единственное место на экране, где видно время подъёма среды: в
    /// карточках контейнеров секунд загрузки нет — среда одна на приложение, и
    /// к карточке сервиса её время отношения не имеет (`t_c2846e49`).
    ///
    /// Пока Docker ни разу не настраивался, прогресс показывает баннер настройки
    /// (`SetupBannerView`) — второй такой же блок здесь был бы тем самым
    /// «вторым окном» (владелец, 14.12).
    @ViewBuilder
    private var engineBootingBanner: some View {
        // Пока шлюз готовности закрыт — «Получаю состояние…» с этапом, а не
        // обычный баннер загрузки: операции в это время недоступны.
        if let phase = model.syncPhaseTitle {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(coreText(LocalizedMessage("engine.status.collecting.phase", .message(phase))))
                        .font(.footnote.weight(.semibold))
                    Text(L("containers.booting.hint"))
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(SteadTheme.surface, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .accessibilityIdentifier("stateSyncBanner")
        } else if model.engineProgressVisible, !model.showsSetupBanner {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    // Цифра тикает раз в секунду независимо от опроса: подпись
                    // считает значение от метки на момент кадра, а опрос только
                    // сдвигает метки. Перерисовывается ровно эта строка.
                    if let anchor = model.bootTickAnchor {
                        TickingText(anchor: anchor) { model.engineLoadingLabel(at: $0) }
                            .font(.footnote.weight(.semibold).monospacedDigit())
                    } else {
                        Text(model.engineLoadingLabel(at: Date()))
                            .font(.footnote.weight(.semibold))
                    }
                    Text(L("containers.booting.hint"))
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(SteadTheme.surface, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }

    /// Среда не поднялась: причина словами и два выхода — «Перезапустить» и
    /// «Показать логи». Баннер, а не алерт: экран остаётся доступным, карточки видны.
    ///
    /// Текст разделён на три уровня, как просил владелец: заголовок одной строкой
    /// (что случилось), совет (что сделать) и техническая деталь за
    /// «Подробнее» — она же всегда лежит в журнале запуска, поэтому её можно
    /// показать и скопировать.
    @ViewBuilder
    private var engineFailedBanner: some View {
        // Пока настройки не было, отказ называет баннер настройки — он уже
        // стоит вверху и умеет и причину, и «Повторить» (``EngineTopNotice``).
        if model.engineState == .failed, !model.showsSetupBanner {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(SteadTheme.failed)
                    Text(L("containers.failed.title"))
                        .font(.subheadline.weight(.semibold))
                }
                Text(model.bootFailure.map { coreText($0.headline) } ?? L("containers.failed.headlineFallback"))
                    .font(.footnote.weight(.medium))
                Text(model.bootFailure.map { coreText($0.advice) } ?? L("containers.failed.adviceFallback"))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Button(L("containers.failed.restart")) {
                        Task { await model.restart() }
                    }
                    .font(.footnote.weight(.semibold))
                    .accessibilityIdentifier("restartEnvironment")
                    Button(L("containers.failed.showLogs")) {
                        showingFailureLogs = true
                    }
                    .font(.footnote)
                    .accessibilityIdentifier("showBootLogs")
                    if let detail = model.bootFailure?.detail {
                        Button(L("containers.failed.details")) { failureDetail = detail }
                            .font(.footnote)
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(SteadTheme.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.red, lineWidth: 2))
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .sheet(isPresented: $showingFailureLogs) {
                BootFailureLogView()
            }
            .sheet(
                isPresented: Binding(
                    get: { failureDetail != nil },
                    set: { if !$0 { failureDetail = nil } }
                )
            ) {
                ErrorDetailsView(text: failureDetail ?? "")
            }
        }
    }

    /// Восстановление после закрытия не состоится — причина словами на экране.
    ///
    /// Владелец: «система молча уходит в холодный старт». Здесь причина названа
    /// до ожидания, а не после: слова человеческие, машинные детали (формат
    /// дисков, файл, байты) остаются в журнале и «Диагностике»
    /// (`openspec/specs/ui-terminology/spec.md`).
    @ViewBuilder
    private var snapshotUnavailableBanner: some View {
        if model.showsSnapshotNotice, let notice = model.snapshotNotice {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(SteadTheme.secondaryText)
                VStack(alignment: .leading, spacing: 2) {
                    Text(notice)
                        .font(.footnote.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(L("containers.snapshot.hint"))
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(SteadTheme.surface, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .accessibilityIdentifier("snapshotUnavailable")
        }
    }

    /// Кнопки в панели навигации — отдельным `ToolbarContent`: длинная цепочка
    /// модификаторов в одном выражении не проходит тайпчек компилятора.
    @ToolbarContentBuilder
    private var containerToolbar: some ToolbarContent {
        if !selecting {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingAdd = true
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(model.isSyncingState)
                .accessibilityLabel(L("containers.add"))
            }
        }
        if selecting {
            ToolbarItem(placement: .topBarLeading) {
                Button(selected.count == model.cards.count ? L("common.deselectAll") : L("common.selectAll")) {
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
                .accessibilityLabel(L("containers.orphans.action"))
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(L("common.done")) {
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
                        Label(L("common.refresh"), systemImage: "arrow.clockwise")
                    }
                    Button {
                        selecting = true
                    } label: {
                        Label(L("common.selectMultiple"), systemImage: "checkmark.circle")
                    }
                    Button {
                        showingImport = true
                    } label: {
                        Label(L("config.import.action"), systemImage: "square.and.arrow.down")
                    }
                    Divider()
                    Picker(L("common.filter"), selection: $filter) {
                        ForEach(CardFilter.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel(L("containers.menu"))
            }
        }
        if selecting {
            selectionToolbar
        }
    }

    /// Нижняя панель выбранных карточек — системная (`bottomBar`), а не свой
    /// ряд кнопок с фоном `.bar`: панель сама держит высоту, отступы и вид над
    /// вкладками, как в остальных iOS-приложениях.
    @ToolbarContentBuilder
    private var selectionToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .bottomBar) {
            Button {
                model.startBatch(selectedServices)
            } label: {
                Label(L("containers.selection.start"), systemImage: "play.fill")
            }
            .disabled(selected.isEmpty || model.isSyncingState)
            .accessibilityLabel(L("containers.selection.start"))

            Spacer()

            Button {
                showingGroupPicker = true
            } label: {
                Label(L("containers.selection.group"), systemImage: "rectangle.3.group")
            }
            .disabled(selected.isEmpty)
            .accessibilityLabel(L("containers.selection.group.a11y"))

            Spacer()

            Button(role: .destructive) {
                // Массовое удаление — только через подтверждение с
                // числом и списком: отмена ничего не удаляет.
                pendingBatchDelete = selectedCards
            } label: {
                Label(L("common.delete"), systemImage: "trash")
            }
            .disabled(selected.isEmpty || model.isSyncingState)
            .accessibilityLabel(L("common.deleteSelected"))
        }
    }

    /// Заголовок диалога отдельным свойством: интерполяция с вызовом
    /// `RussianPlural.form` внутри view-builder'а — отдельный type-check timeout.
    private var showingBatchDelete: Binding<Bool> {
        Binding(get: { !pendingBatchDelete.isEmpty }, set: { if !$0 { pendingBatchDelete = [] } })
    }

    private var batchDeleteTitle: String {
        LP("containers.delete.title", count: pendingBatchDelete.count)
    }
}

/// Карточка контейнера: статус, образ, адрес и иконки действий без текста.
struct ServiceCardView: View {
    /// Одна высота на все карточки — и контейнеры, и образы: сетки выглядят
    /// ровно, даже когда содержимого разное.
    static let cardHeight: CGFloat = 120

    let card: AppModel.ServiceCard
    let busy: Bool
    /// Идёт лечение: «Пересоздать» или «Сбросить состояние». Кнопок в этом
    /// состоянии нет — только прогресс и фаза, иначе второе нажатие выглядело
    /// бы как «отменить запуск».
    let recovering: Bool
    let phase: String?
    /// Идёт операция запуска: та же кнопка — «Отменить» с секундомером, рядом
    /// этап. `nil` — операции нет.
    let start: StartButton?
    /// Живой импорт образа этой карточки — для тикающего секундомера той же
    /// подписи, что в разделе «Образы» (`ImageStatus`).
    let importStatus: ImageStatus?
    /// Идёт остановка: одна кнопка превращается из «Остановить» в
    /// «Остановить принудительно». `nil` — остановки нет.
    let stop: StopButton?
    let onStart: () -> Void
    /// Отменить запуск на любом этапе — от подъёма движка до старта контейнера.
    let onCancelStart: () -> Void
    let onStop: () -> Void
    /// Принудительная остановка: SIGKILL после того, как мягкая не уложилась
    /// в 10 секунд.
    let onForceStop: () -> Void
    let onLogs: () -> Void
    let onOpen: () -> Void
    /// Открыть сервис во встроенном браузере: это системный
    /// `SFSafariViewController` внутри приложения, поэтому Stead остаётся на
    /// переднем плане и среда продолжает работать.
    let onOpenBrowser: () -> Void
    /// «Открыть на другом устройстве»: адрес, QR-код и имя сервиса в сети.
    let onOpenElsewhere: () -> Void
    let onEdit: () -> Void
    /// Переименовать: меняется только имя на экране, docker-имя не трогаем —
    /// поэтому пункт доступен и у запущенного контейнера.
    let onRename: () -> Void
    let onClone: () -> Void
    let onResetData: () -> Void
    /// «Пересоздать»: тот же конфиг, новый контейнер.
    let onRecreate: () -> Void
    /// «Сбросить состояние»: убрать застрявшее состояние и запустить снова.
    let onResetState: () -> Void
    /// «Подробности»: причина словами и журнал попытки.
    let onShowFailure: () -> Void
    let onRemove: () -> Void
    let onDelete: () -> Void
    /// nil — обычный режим; true/false — режим выбора и признак выбранности.
    let selectionTick: Bool?
    let onToggleSelect: () -> Void

    /// Почему «Запустить» сейчас не запускает: тап по серой кнопке обязан
    /// ответить словом, а не промолчать. Живёт пару секунд — это подсказка, а не
    /// новое состояние карточки; причина приходит из ``StartBlock``.
    @State private var blockedHint: String?
    @State private var blockedHintTask: Task<Void, Never>?
    /// Открыт экран экспорта настроек: файл пишет модель, экран только
    /// переключает секреты.
    @State private var showingExport = false

    /// «Увеличить контраст» — из системных настроек: человек включает его один
    /// раз для всей системы и ждёт, что приложение послушается.
    @Environment(\.colorSchemeContrast) private var contrast
    /// Файл настроек пишет модель: каталог обмена и политика секретов живут
    /// в ней, а не в карточке.
    @Environment(AppModel.self) private var model

    private var increasedContrast: Bool { contrast == .increased }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                    // Точка — только для глаз: состояние сказано словом ниже и
                    // в подписи карточки. Иначе VoiceOver читает «Круг» перед
                    // каждым именем.
                    .accessibilityHidden(true)
                Text(card.name)
                    .font(.subheadline.weight(.semibold))
                    .adaptiveLineLimit()
                Spacer(minLength: 0)
            }

            Text(card.subtitle)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .adaptiveLineLimit()

            // Заданные расширенные параметры — одной строкой и только они:
            // «задано: DNS 1.1.1.1 · ещё 2». Пустые место не занимают.
            if let summary = card.optionsSummary {
                Text(summary)
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
                    .adaptiveLineLimit()
            }

            if let network = card.network {
                // Только когда общая сеть группы включена: иначе имён между
                // контейнерами нет, и подсказка была бы ложью.
                Text(network.note)
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
                    .adaptiveLineLimit()
                    .accessibilityLabel(
                        L("containers.network.a11y", network.groupTitle,
                          network.internalAddress ?? L("containers.network.noAddress"))
                    )
            }

            Spacer(minLength: 0)

            // Статус — словами: что с контейнером сейчас. Под ним одна строка
            // подсказки: причина отказа, лечение или предупреждение о данных.
            VStack(alignment: .leading, spacing: 1) {
                statusLine
                if let hint = statusHint {
                    Text(hint)
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                        .accessibilityHidden(true)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            // Состояние словами уже в подписи карточки: второй раз VoiceOver его
            // не читает, иначе обход карточки — «статус, статус, статус».
            .accessibilityHidden(true)

            // Кнопка действия одна: «Остановить» → «Останавливается… N с» →
            // «Остановить принудительно». Второй кнопки остановки рядом нет —
            // раньше «стоп» и «молния» стояли вместе, и было непонятно, какая
            // за что (владелец).
            HStack(spacing: 6) {
                actionControl
                Spacer(minLength: 0)

                // Открытие идёт системным Safari поверх приложения: свернувшийся
                // Stead остановил бы и сервис. Своего окна на `WKWebView` больше
                // нет — поведение Safari не повторяется руками.
                // Иконка только там, где есть что открывать: контейнер работает
                // и порт опубликован. Раньше она появлялась у работающего
                // контейнера без порта — нажатие не делало ничего.
                if card.canOpenBrowser {
                    // Открыть на другом устройстве: QR-код и адрес для ноутбука.
                    Button {
                        onOpenElsewhere()
                    } label: {
                        Image(systemName: "qrcode")
                            .font(.footnote)
                    }
                    .buttonStyle(.borderless)
                    .tapTarget()
                    .accessibilityLabel(L("card.openElsewhere"))
                    Button {
                        onOpenBrowser()
                    } label: {
                        Image(systemName: "safari")
                            .font(.footnote)
                    }
                    .buttonStyle(.borderless)
                    .tapTarget()
                    .accessibilityLabel(L("card.openSafari"))
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: Self.cardHeight, alignment: .topLeading)
        .background(SteadTheme.surface, in: RoundedRectangle(cornerRadius: 12))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(stateFrameColor, lineWidth: SteadTheme.frameWidth(increasedContrast: increasedContrast))
        )
        .overlay(alignment: .topTrailing) {
            if let tick = selectionTick {
                Image(systemName: tick ? "checkmark.circle.fill" : "circle")
                    .font(.footnote)
                    .foregroundStyle(tick ? Color.accentColor : Color.secondary)
                    .padding(6)
                    // Выбранность сказана в подписи карточки словами.
                    .accessibilityHidden(true)
            }
        }
        .onTapGesture {
            if selectionTick == nil { onOpen() } else { onToggleSelect() }
        }
        // Карточка — один элемент для VoiceOver: «nginx, остановлен,
        // nginx:1.27». Иначе незрячий слышит три безымянные кнопки и не знает,
        // к какому контейнеру они относятся, а сама карточка (она открывается
        // касанием) вообще не попадала в обход.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(cardAccessibilityLabel)
        .accessibilityHint(cardAccessibilityHint)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            if selectionTick == nil { onOpen() } else { onToggleSelect() }
        }
        // Кастомные свайпы VoiceOver не читает: действия живут в роторе
        // «Действия», а не только в иконках и долгом нажатии. Пункт появляется
        // только тогда, когда действие действительно доступно.
        .accessibilityActionIf(canStartFromCard, named: L("card.start"), startTap)
        .accessibilityActionIf(canStopFromCard, named: L("card.stop"), stopTap)
        .accessibilityActionIf(canForceStop, named: L("card.forceStop"), onForceStop)
        .accessibilityActionIf(canCancelStartFromCard, named: L("start.title.cancel"), onCancelStart)
        .accessibilityActionIf(startBlockHint != nil, named: L("card.a11y.whyBlocked")) {
            showBlocked(startBlockHint ?? "")
        }
        .accessibilityActionIf(card.hasFailed && card.offersRetry, named: L("common.retry"), onStart)
        .accessibilityActionIf(card.hasFailed && !card.offersRetry, named: L("card.recreate"), onRecreate)
        .accessibilityActionIf(card.hasFailed && !card.offersRetry, named: L("card.resetState"), onResetState)
        .accessibilityActionIf(card.hasFailed, named: L("common.details"), onShowFailure)
        .accessibilityActionIf(card.service != nil, named: L("card.logs"), onLogs)
        .accessibilityActionIf(card.canOpenBrowser, named: L("card.openSafari"), onOpenBrowser)
        .accessibilityActionIf(card.canOpenBrowser, named: L("card.openElsewhere"), onOpenElsewhere)
        .accessibilityActionIf(card.service?.origin == .custom, named: L("card.rename"), onRename)
        .accessibilityActionIf(card.service != nil && !card.isRunning, named: L("card.edit"), onEdit)
        .accessibilityActionIf(card.service != nil, named: L("card.clone"), onClone)
        .accessibilityActionIf(card.service != nil, named: L("common.resetData"), onResetData)
        .accessibilityActionIf(
            card.service == nil && card.startBlock != .restoring,
            named: L("common.remove"),
            onRemove
        )
        .accessibilityActionIf(
            card.service != nil && card.startBlock != .restoring,
            named: L("common.delete"),
            onDelete
        )
        .contextMenu {
            if card.service != nil {
                // Переименовать можно только своё: у поставляемого каталога
                // записи не сохраняются, и новое имя жило бы до перезапуска.
                if card.service?.origin == .custom {
                    Button {
                        onRename()
                    } label: {
                        Label(L("card.rename"), systemImage: "character.cursor.ibeam")
                    }
                }
                Button {
                    onEdit()
                } label: {
                    Label(L("card.edit"), systemImage: "square.and.pencil")
                }
                .disabled(card.isRunning)
                Button {
                    onClone()
                } label: {
                    Label(L("card.clone"), systemImage: "doc.on.doc")
                }
                // Диалог D09 и `resetData` были, а пункта меню не было: действие
                // существовало только в коде.
                Button {
                    onResetData()
                } label: {
                    Label(L("common.resetData"), systemImage: "arrow.counterclockwise")
                }
                if card.canOpenBrowser {
                    Button {
                        onOpenBrowser()
                    } label: {
                        Label(L("card.openInSafari"), systemImage: "safari")
                    }
                    Button {
                        onOpenElsewhere()
                    } label: {
                        Label(L("card.openElsewhere"), systemImage: "qrcode")
                    }
                }
                if card.service != nil {
                    // «Поделиться» есть всегда, когда есть сервис: без
                    // опубликованного порта или на остановленном контейнере
                    // пункт не исчезает, а называет причину.
                    shareControl
                    Button {
                        showingExport = true
                    } label: {
                        Label(L("card.exportConfig"), systemImage: "doc.badge.arrow.up")
                    }
                }
            }
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label(L("common.delete"), systemImage: "trash")
            }
            .disabled(card.startBlock == .restoring)
        }
        // Экспорт настроек: файл отдаёт системный лист, второго экрана
        // «поделиться» нет.
        .sheet(isPresented: $showingExport) {
            if let service = card.service {
                ExportServiceConfigView(service: service) { includeSecrets in
                    model.writeConfigFile(for: service, includeSecrets: includeSecrets)
                }
            }
        }
    }

    /// Пункт «Поделиться»: текст со ссылкой и предупреждением — или причина,
    /// по которой поделиться нечем.
    ///
    /// Текст собирает ядро (`ShareText`): там же правила — предупреждение о
    /// доступе есть всегда, а пометка «только в вашей сети» только для
    /// адреса, который не loopback.
    @ViewBuilder
    private var shareControl: some View {
        switch card.share {
        case let .ready(text, _):
            let store = LocalizationStore.shared
            ShareLink(item: text.text(using: store.strings, language: store.currentLanguage)) {
                Label(L("card.share"), systemImage: "square.and.arrow.up")
            }
        case let availability:
            if let reason = availability.reason {
                // Недоступный пункт остаётся в меню и говорит причину: пустое
                // место человек читал как поломку.
                Button {} label: {
                    Label(coreText(reason), systemImage: "square.and.arrow.up")
                }
                .disabled(true)
            }
        }
    }

    /// Единственная кнопка действия карточки.
    ///
    /// Состояния перечислены явно, чтобы на экране всегда была ровно одна
    /// кнопка действия: запуск/остановка, отмена запуска, принудительная
    /// остановка — или лечение ошибки, когда запуск не удался.
    @ViewBuilder
    private var actionControl: some View {
        if recovering {
            // Идёт пересоздание или сброс: прогресс, а не кнопка, которую можно
            // нажать второй раз.
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(L("card.recreating"))
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
            .accessibilityLabel(L("card.recreating.a11y"))
        } else if card.service == nil, card.containerID != nil {
            // Контейнер без сервиса: остаётся только убрать его.
            actionLabel(L("common.delete"), symbol: "trash", tint: SteadTheme.failedText, action: onRemove)
        } else if card.hasFailed, card.service != nil {
            // «Не удалось запустить»: лечение на месте кнопки запуска.
            // Удаления здесь нет и не будет — оно остаётся обычным пунктом
            // меню, а не лекарством от ошибки.
            //
            // Отказ среды (`offersRetry`) лечится подъёмом Docker, а не
            // пересозданием контейнера: «Пересоздать» на лежащей среде — это
            // второй отказ подряд. У такого отказа один выход.
            if card.offersRetry {
                Button(action: onStart) {
                    Text(L("common.retry"))
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(busy)
                .accessibilityIdentifier("containerRetryStart")
                .accessibilityLabel(L("common.retry"))
                .accessibilityHint(L("card.retry.hint"))
            } else {
                HStack(spacing: 6) {
                    Button(action: onRecreate) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.attentionText)
                    }
                    .buttonStyle(.borderless)
                    .tapTarget()
                    .accessibilityLabel(L("card.recreate"))

                    Button(action: onResetState) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.attentionText)
                    }
                    .buttonStyle(.borderless)
                    .tapTarget()
                    .accessibilityLabel(L("card.resetState"))

                    Button(action: onShowFailure) {
                        Image(systemName: "info.circle")
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                    }
                    .buttonStyle(.borderless)
                    .tapTarget()
                    .accessibilityLabel(L("common.details"))
                }
                .disabled(busy)
            }
        } else if let stop {
            // Остановка идёт: та же кнопка тикает секундами и на десятой
            // секунде становится принудительной — второй кнопки не появляется.
            // Отказ остановки делает её «Пересоздать»: удалить контейнер и
            // собрать заново из настроек сервиса (`t_94b07ddc`).
            StopActionButton(
                state: stop,
                onStop: stopTap,
                onForce: onForceStop,
                onRecreate: onRecreate
            )
        } else if let start {
            // Любая операция запуска (движок, скачивание, проверка, импорт,
            // создание, старт) — та же кнопка «Отменить» с секундомером.
            StartActionButton(
                state: start,
                startHint: startBlockHint,
                startTint: card.startBlock.isAllowed
                    ? SteadTheme.runningText
                    : SteadTheme.secondaryText,
                onStart: startTap,
                onCancel: onCancelStart
            )
        } else if card.isRunning {
            // Остановить можно только у готовой среды: пока гость поднимается,
            // демон не ответит и кнопке нечего делать. Серая, но не мёртвая —
            // тап называет причину.
            actionLabel(L("card.stop"), symbol: "stop.circle.fill",
                        tint: stopBlockedHint == nil ? SteadTheme.failedText : SteadTheme.secondaryText,
                        hint: stopBlockedHint,
                        action: stopTap)
        } else {
            // «Запустить»: активна только у готовой среды. До неё — серая и с
            // подсказкой по тапу: неактивность видно, а причина сказана
            // словами (``StartBlock``).
            actionLabel(L("card.start"), symbol: "play.circle.fill",
                        tint: card.startBlock.isAllowed ? SteadTheme.runningText : SteadTheme.secondaryText,
                        hint: startBlockHint,
                        action: startTap)
        }
    }

    /// Подпись кнопки действия: значок и слово в одной капсуле. Слово важнее
    /// значка — по нему видно, что произойдёт, не вспоминая иконки.
    private func actionLabel(
        _ title: String,
        symbol: String,
        tint: Color,
        hint: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.caption)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint(hint ?? "")
    }

    private var statusColor: Color {
        if card.hasFailed { return SteadTheme.failed }
        if card.stopping || phase != nil { return SteadTheme.attention }
        if !card.startBlock.isAllowed { return SteadTheme.attention }
        return card.isRunning ? SteadTheme.running : SteadTheme.stoppedDot
    }

    /// Рамка состояния: зелёная у работающего, оранжевая, пока идёт запуск или
    /// остановка. Остановленный — без рамки: точку и текст уже видно.
    private var stateFrameColor: Color {
        if card.hasFailed { return SteadTheme.failed }
        if phase != nil || busy || card.stopping { return SteadTheme.attention }
        return card.isRunning ? SteadTheme.running : .clear
    }

    /// «Запустить» есть в меню действий только там, где она доступна и на
    /// экране: пункт, который молча ничего не делает, хуже его отсутствия.
    private var canStartFromCard: Bool {
        card.service != nil && !card.isRunning && !busy && !card.hasFailed
            && !recovering && stop == nil && card.startBlock.isAllowed
    }

    private var canStopFromCard: Bool {
        card.isRunning && !busy && !recovering && stop == nil && card.startBlock != .restoring
    }

    /// «Отменить» в роторе действий: только пока операция идёт и кнопка
    /// действительно нажимается (во время «Отменяется…» второй сигнал не шлём).
    private var canCancelStartFromCard: Bool {
        guard let start, start.isEnabled, !recovering else { return false }
        return start.action == .cancel
    }

    /// Мягкая остановка не уложилась в срок — доступна принудительная.
    private var canForceStop: Bool {
        guard let stop else { return false }
        if case .forceReady = stop { return true }
        return false
    }

    /// Подпись карточки для VoiceOver: имя, состояние словами, образ, заданные
    /// параметры, выбранность. Причина, по которой запуск недоступен, тоже
    /// здесь: незрячий не видит серую кнопку и не догадается спросить.
    private var cardAccessibilityLabel: String {
        var label = ContainerStatusSpeech.cardLabel(
            name: card.name,
            status: statusText,
            detail: card.subtitle,
            options: card.optionsSummary,
            selectedWord: selectionTick.map { $0 ? L("card.a11y.selected") : L("card.a11y.notSelected") }
        )
        if let network = card.network {
            label += ". " + L(
                "card.a11y.networkSuffix",
                network.groupTitle,
                network.internalAddress ?? L("containers.network.noAddress")
            )
        }
        if let hint = startBlockHint, !card.isRunning, !busy {
            label += ". " + L("card.a11y.startBlocked", hint)
        }
        return label
    }

    private var cardAccessibilityHint: String {
        selectionTick == nil ? L("card.a11y.hint") : L("card.a11y.selectHint")
    }

    /// Вторая строка под статусом: тап по серой кнопке сказал причину — она
    /// стоит пару секунд и гаснет. Иначе — предупреждение принудительной
    /// остановки («данные внутри могут не сохраниться») или почему контейнер не
    /// работает («завершился, код 0», «упал, код 1»). У неудачного запуска
    /// причина стоит постоянно: её лечат с карточки.
    private var statusHint: String? {
        if let failure = card.failure { return failure }
        if let blockedHint { return blockedHint }
        if let hint = stop?.hint { return coreText(hint) }
        if let reason = card.stoppedReason { return coreText(reason) }
        return nil
    }

    /// Почему «Запустить» не запускает. `nil` — среда готова, кнопка активна и
    /// объяснять нечего.
    private var startBlockHint: String? {
        card.startBlock.hint
    }

    /// Почему «Остановить» не останавливает. Отмена запуска (`busy`) доступна
    /// всегда: это уже начатая работа, её надо уметь прервать.
    private var stopBlockedHint: String? {
        busy ? nil : card.startBlock.hint
    }

    private func startTap() {
        if model.isSyncingState {
            // Шлюз готовности закрыт: событие игнорируется (второй подъём не
            // начинается), в журнал идёт «запуск отложен: идёт восстановление»,
            // на экране — подсказка «идёт восстановление, подождите».
            model.noteStartAttemptWhileSyncing()
            showBlocked(L("start.blocked.restoring"))
            return
        }
        guard let hint = startBlockHint else {
            onStart()
            return
        }
        showBlocked(hint)
    }

    private func stopTap() {
        guard let hint = stopBlockedHint else {
            onStop()
            return
        }
        showBlocked(hint)
    }

    /// Короткая подсказка вместо молчания: тап по серой кнопке называет причину
    /// на пару секунд. Модальных окон не открываем — экран остаётся экраном.
    ///
    /// Подсказка ещё и проговаривается: строка статуса скрыта от дерева
    /// доступности (состояние сказано в подписи карточки), поэтому без явного
    /// объявления нажатие серой кнопки дало бы незрячему тишину.
    private func showBlocked(_ hint: String) {
        blockedHintTask?.cancel()
        blockedHint = hint
        AccessibilityNotification.Announcement(hint).post()
        blockedHintTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            blockedHint = nil
        }
    }

    /// Текст карточки — только про сам контейнер. Состояния среды здесь нет:
    /// среда одна на приложение, её время и фазу показывает баннер над списком
    /// (дефект: «среда загружается · 42 с» в каждой карточке).
    /// Слова состояния живут в ``ContainerStatusSpeech``: их проверяет тест, а
    /// не глаз на телефоне. Здесь только то, что знает экран, — подпись ступени
    /// остановки («не остановился за 10 с»).
    /// Строка статуса карточки: во время импорта тикает тем же секундомером,
    /// что и раздел «Образы» (`ImageStatus`).
    @ViewBuilder
    private var statusLine: some View {
        if let importStatus, importStatus.isImporting, let anchor = importStatus.timerAnchor {
            TickingText(anchor: anchor) { date in
                liveImportStatusText(importStatus, at: date)
            }
            .font(.footnote)
            .foregroundStyle(.primary)
            .lineLimit(2)
        } else {
            Text(statusText)
                .font(.footnote)
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
    }

    private func liveImportStatusText(_ status: ImageStatus, at date: Date) -> String {
        let live = model.imageStatus(for: card.subtitle, at: date)
        guard let title = live.title(at: date) ?? status.title else { return "" }
        return coreText(title)
    }

    private var statusText: String {
        if let startPhase { return startPhase }
        if let stopPhase { return stopPhase }
        if recovering { return phase ?? L("card.recreating") }
        if let phase { return phase }
        return coreText(
            ContainerStatusSpeech.message(
                .init(
                    state: card.state,
                    hasService: card.service != nil,
                    stopping: card.stopping,
                    suspended: card.suspended,
                    reachable: card.reachable,
                    hostPort: card.hostPort,
                    failed: card.hasFailed
                )
            )
        )
    }

    /// Этап запуска, ход отмены или итог «Запуск отменён».
    private var startPhase: String? {
        guard let start else { return nil }
        return start.status(at: Date()).map(coreText)
    }

    /// Ступень остановки словами: подпись кнопки — секунды, строка статуса —
    /// что именно происходит, чтобы «останавливаю…» не висело без объяснения.
    private var stopPhase: String? {
        guard let stop else { return nil }
        switch stop {
        case .stopping: return L("card.status.stopping")
        case .forceReady: return L("card.status.forceReady", Int(StopButton.softGrace))
        case .forcing: return L("card.status.forcing")
        case .failed(let refusal):
            return coreText(LocalizedMessage("stop.status.failed", .message(refusal.message)))
        case .stopped: return L("card.status.stopped")
        case .stop: return nil
        }
    }
}

/// Одна кнопка остановки: подпись и доступность меняются по её ходу.
///
/// `TimelineView` тикает раз в секунду, поэтому «Останавливается… 7 с» идёт
/// само, а на десятой секунде та же кнопка становится «Остановить
/// принудительно» — без второй кнопки и без ожидания опроса модели.
private struct StopActionButton: View {
    let state: StopButton
    let onStop: () -> Void
    let onForce: () -> Void
    let onRecreate: () -> Void

    var body: some View {
        TimelineView(.periodic(from: anchor, by: 1)) { context in
            let current = state.advanced(at: context.date)
            Button {
                switch current.action {
                case .force: onForce()
                case .recreate: onRecreate()
                case .stop, .start: onStop()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: current.symbol)
                        .font(.caption)
                    Text(coreText(current.title(at: context.date)))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(tint(current).opacity(0.14), in: Capsule())
                .foregroundStyle(tint(current))
            }
            .buttonStyle(.plain)
            .disabled(!current.isEnabled)
            .accessibilityLabel(coreText(current.title(at: context.date)))
            .accessibilityHint(current.hint.map(coreText) ?? "")
        }
    }

    /// Метка тиков — начало остановки: на десятой секунде подпись меняется
    /// ровно один раз, а не «от последнего опроса».
    private var anchor: Date {
        switch state {
        case .stopping(let since), .forceReady(let since): return since
        case .stop, .forcing, .stopped, .failed: return Date()
        }
    }

    private func tint(_ current: StopButton) -> Color {
        switch current {
        case .forceReady, .forcing, .failed: return SteadTheme.attentionText
        case .stopped: return SteadTheme.runningText
        case .stop, .stopping: return SteadTheme.failedText
        }
    }
}

/// Одна кнопка запуска: покой — «Запустить», любая операция — «Отменить» с
/// секундомером (`Отменить · 2:14`), запрос отмены — «Отменяется…».
///
/// `TimelineView` тикает раз в секунду, поэтому секундомер идёт сам, а итог
/// «Запуск отменён» сменяется обычным «Запустить» без опроса модели. Второй
/// кнопки и скрытого меню нет: пока операция идёт, это та же кнопка.
private struct StartActionButton: View {
    let state: StartButton
    /// Подсказка «почему запуск недоступен» — нужна только в покое.
    let startHint: String?
    let startTint: Color
    let onStart: () -> Void
    let onCancel: () -> Void

    var body: some View {
        TimelineView(.periodic(from: anchor, by: 1)) { context in
            let current = state.advanced(at: context.date)
            Button {
                switch current.action {
                case .start: onStart()
                case .cancel: onCancel()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: current.symbol)
                        .font(.caption)
                    Text(coreText(current.title(at: context.date)))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(tint(current).opacity(0.14), in: Capsule())
                .foregroundStyle(tint(current))
            }
            .buttonStyle(.plain)
            .disabled(!current.isEnabled)
            .accessibilityLabel(coreText(current.title(at: context.date)))
            .accessibilityHint(current.action == .start ? (startHint ?? "") : "")
        }
    }

    /// Метка тиков — начало операции или момент итога: секунда не съезжает от
    /// перерисовки карточки.
    private var anchor: Date {
        switch state {
        case .running(_, let since), .cancelling(let since): return since
        case .cancelled(let at): return at
        case .start: return Date()
        }
    }

    private func tint(_ current: StartButton) -> Color {
        switch current {
        case .start: return startTint
        case .running, .cancelling: return SteadTheme.failedText
        case .cancelled: return SteadTheme.secondaryText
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
    @State private var output = L("detail.loading")
    @State private var follower = LogFollower()
    @State private var events: [String] = []
    @State private var dockerLines: [String] = []
    @State private var command = ""
    @State private var terminal = ""
    @State private var running = false

    enum Tab: String, CaseIterable {
        case logs, terminal

        var title: String {
            switch self {
            case .logs: return L("detail.tab.logs")
            case .terminal: return L("detail.tab.terminal")
            }
        }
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
                    Picker(L("detail.tab.picker"), selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }

                // Docker-имя видно здесь, а не на карточке: в `docker ps` ищут
                // именно его, и без этой строки пользователь видит в приложении
                // одно имя, а в консоли — другое.
                if let dockerName = card.dockerName, dockerName != card.name {
                    Text(L("detail.dockerName", dockerName))
                        .font(.caption2.monospaced())
                        .foregroundStyle(SteadTheme.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.bottom, 6)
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
                    Button(L("common.done")) { dismiss() }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel(L("common.refresh"))
                }
                // Журнал и вывод терминала нужны вне приложения: отправить
                // коллеге, приложить к отчёту. У незрячего это ещё и способ
                // прочитать вывод диктовкой и нормальным шрифтом, а не
                // построчно в маленьком окне.
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        ShareLink(item: shareText) {
                            Label(L("common.share"), systemImage: "square.and.arrow.up")
                        }
                        Button {
                            UIPasteboard.general.string = shareText
                        } label: {
                            Label(L("common.copy"), systemImage: "doc.on.doc")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel(L("detail.a11y.shareMenu"))
                }
            }
            // Лог не читается один раз: пока экран открыт, строки идут, и
            // человек ждёт их в реальном времени, а не по кнопке «обновить».
            // Следим только на вкладке «Логи»: терминалу опрос лога не нужен.
            .task(id: tab) {
                reload()
                guard tab == .logs else { return }
                await followLogs()
            }
        }
    }

    private var logsList: some View {
        List {
            // Адреса контейнера — подписями: где он на этом iPhone и где его
            // увидят другие устройства. Копируются оба, loopback нигде, кроме
            // строки «на этом iPhone», не появляется.
            Section(L("detail.addresses.section")) {
                if let endpoints = model.endpoints(for: card) {
                    CopyableAddressRow(
                        title: L("detail.address.local"),
                        value: endpoints.localLabel
                    )
                    CopyableAddressRow(
                        title: L("detail.address.network"),
                        value: endpoints.shareLabel ?? L("detail.address.none"),
                        copyable: endpoints.shareLabel != nil
                    )
                } else {
                    Text(L("detail.address.none"))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
            }
            // Причина вместо «мёртвой» кнопки: у завершившегося контейнера
            // первым делом видно, почему он встал, а не пустой лог.
            if let failure = failureText {
                Section(L("detail.failure.section")) {
                    Text(failure)
                        .font(.footnote.monospaced())
                        .foregroundStyle(SteadTheme.failed)
                        .textSelection(.enabled)
                }
            } else if let note = architectureNote {
                Section(L("detail.failure.section")) {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.failed)
                        .textSelection(.enabled)
                }
            }
            Section(L("detail.events.section")) {
                if events.isEmpty {
                    Text(L("detail.events.empty")).font(.footnote).foregroundStyle(SteadTheme.secondaryText)
                } else {
                    ForEach(Array(events.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
            }
            Section(L("detail.docker.section")) {
                if dockerLines.isEmpty {
                    Text(L("detail.docker.empty")).font(.footnote).foregroundStyle(SteadTheme.secondaryText)
                } else {
                    ForEach(Array(dockerLines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
            }
            Section(L("detail.output.section")) {
                if outputLines.isEmpty {
                    Text(L("detail.output.empty")).font(.footnote).foregroundStyle(SteadTheme.secondaryText)
                } else {
                    // Построчно: VoiceOver читает строку за строкой, а не
                    // проглатывает весь вывод одним куском. Визуально то же
                    // самое — каждая строка уже была отдельной.
                    ForEach(Array(outputLines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private var terminalView: some View {
        VStack(spacing: 0) {
            ScrollView {
                if !card.isRunning {
                    // Не просто «не запущен»: завершившийся busybox честно
                    // говорит «завершился, код 0», а упавший — код и причину.
                    Text(stopReasonText)
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                } else if !terminal.isEmpty {
                    // Построчно — по той же причине, что и вывод в журнале:
                    // незрячий читает вывод строкой за строкой.
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(terminalLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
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
                    .accessibilityLabel(L("detail.a11y.command"))
                    .accessibilityHint(L("detail.a11y.terminalHint"))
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
                .tapTarget()
                .disabled(!card.isRunning
                          || running
                          || command.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel(L("detail.terminal.run"))
            }
            .padding(12)
        }
    }

    /// То, что уходит в «Поделиться» и «Копировать»: журнал текущей вкладки.
    private var shareText: String {
        if tab == .terminal, supportsTerminal {
            return terminal.isEmpty ? L("detail.terminal.empty") : terminal
        }
        var parts: [String] = [L("detail.events.section")]
        parts.append(contentsOf: events.isEmpty ? ["—"] : events)
        parts.append("")
        parts.append(L("detail.docker.section"))
        parts.append(contentsOf: dockerLines.isEmpty ? ["—"] : dockerLines)
        parts.append("")
        parts.append(L("detail.output.section"))
        parts.append(contentsOf: outputLines.isEmpty ? ["—"] : outputLines)
        return parts.joined(separator: "\n")
    }

    private var outputLines: [String] {
        output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private var terminalLines: [String] {
        terminal.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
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
        Task { await refreshLog() }
    }

    /// Слежение за логом: новый снимок хвоста раз в `LogFollower.intervalSeconds`
    /// (быстрее секунды), склейка без повторов и сохранением уже показанного.
    private func followLogs() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(LogFollower.intervalSeconds))
            guard !Task.isCancelled else { return }
            await refreshLog()
        }
    }

    /// Один снимок лога. Ошибка чтения ничего не стирает: следующий опрос
    /// догонит, а экран не мигает пустотой.
    private func refreshLog() async {
        guard let id = card.containerID else {
            output = L("detail.log.noContainer")
            return
        }
        guard let lines = await model.containerLog(containerID: id) else { return }
        if follower.apply(lines) {
            output = follower.shown.joined(separator: "\n")
        } else if follower.shown.isEmpty {
            // Контейнер молчит: «загружаю…» навсегда — не ответ.
            output = L("detail.log.silent")
        }
    }

    /// Свежий контейнер из модели: в шторке лежит снимок карточки, а состояние
    /// могло измениться, пока она открыта.
    private var liveContainer: ContainerSummary? {
        guard let id = card.containerID else { return nil }
        return model.containers.first { $0.id == id }
    }

    private var liveState: ContainerStatus? { liveContainer?.state ?? card.state }

    private var liveStatus: String? { liveContainer?.status ?? card.status }

    /// Почему контейнер не работает: код выхода, объяснение архитектуры и
    /// последние строки лога. nil — работает.
    private var failureText: String? {
        guard let detail = ContainerDiagnosis.failureDetails(
            state: liveState,
            status: liveStatus,
            log: output,
            image: card.subtitle
        ) else { return nil }
        // Причина — словами ядра, объяснение и лог — как есть: «Подробности»
        // показывают и техническую строку, её не переводят.
        var lines = [coreText(detail.reason)]
        if let explanation = detail.explanation { lines.append(coreText(explanation)) }
        if !detail.log.isEmpty { lines.append(detail.log) }
        return lines.joined(separator: "\n")
    }

    /// Объяснение сырого `exec format error`: контейнер может перезапускаться,
    /// и тогда «завершился» ещё не наступило, а причина уже известна.
    private var architectureNote: String? {
        ContainerDiagnosis.explain(log: output, image: card.subtitle).map(coreText)
    }

    /// Строка о контейнере, которого нет среди живых: причина вместо «не запущен».
    private var stopReasonText: String {
        ContainerDiagnosis.stoppedReason(state: liveState, status: liveStatus)
            .map(coreText)
            ?? L("detail.notRunning")
    }
}


/// Строка адреса с копированием: подпись, значение моноширинным и кнопка.
///
/// Одна строка на адрес — «на этом iPhone: 127.0.0.1:8080» и «для других
/// устройств: 192.168.1.7:8080». Копировать нужно оба: первый — для браузера
/// на телефоне, второй — чтобы продиктовать или отправить.
private struct CopyableAddressRow: View {
    let title: String
    let value: String
    var copyable: Bool = true

    @State private var copied = false

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Text(value)
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
                if copyable {
                    Button {
                        UIPasteboard.general.string = value
                        copied = true
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.footnote)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(
                        copied ? L("common.copied") : L("open.elsewhere.address.copy")
                    )
                }
            }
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
        case all, used, unused

        var title: String {
            switch self {
            case .all: return L("images.filter.all")
            case .used: return L("images.filter.used")
            case .unused: return L("images.filter.unused")
            }
        }
    }

    /// Ключ сортировки образов: подпись и сравнение.
    ///
    /// Таблица, а не `switch` по всему экрану: новый ключ (дата скачивания,
    /// использование, размер в слоях) — одна запись здесь, остальной экран не
    /// трогается.
    struct ImageSort: Identifiable, Hashable {
        let id: String
        let titleKey: String
        let compare: @Sendable (ImageSummary, ImageSummary) -> Bool

        static let name = ImageSort(id: "name", titleKey: "images.sort.name") { lhs, rhs in
            (lhs.repoTags.first ?? "").localizedCaseInsensitiveCompare(rhs.repoTags.first ?? "") == .orderedAscending
        }
        static let size = ImageSort(id: "size", titleKey: "images.sort.size") { lhs, rhs in
            lhs.sizeBytes > rhs.sizeBytes
        }

        static let all: [ImageSort] = [.name, .size]

        static func == (lhs: ImageSort, rhs: ImageSort) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    private var visibleImages: [ImageSummary] {
        let needle = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        // Сравнение по канонической ссылке: `nginx` у сервиса и `nginx:latest`
        // в строке образа — один образ (`t_322a4e89`).
        let wanted = Set(model.allServices.map(\.imageCanonical))
        let inUse = Set(model.containers.map { ImageName.key($0.image) })
        // Строки идущих загрузок — производная от модели загрузок: они на месте
        // при любом обновлении списка и любой смене вкладки.
        var items = model.imageRows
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
                let keys = Set(image.repoTags.map(ImageName.key))
                return !keys.isDisjoint(with: wanted) || !keys.isDisjoint(with: inUse)
            }
        case .unused:
            items = items.filter { image in
                let keys = Set(image.repoTags.map(ImageName.key))
                return keys.isDisjoint(with: wanted) && keys.isDisjoint(with: inUse)
            }
        }
        return items.sorted(by: sortKey.compare)
    }

    /// Сетка подстраивается под ширину: на телефоне одна карточка в строку,
    /// на iPad — столько, сколько влезет. Адрес сервиса иначе не помещается.
    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 12)]

    /// Заголовок диалога отдельным свойством: см. комментарий в ContainersView.
    private var showingBatchImagesDelete: Binding<Bool> {
        Binding(get: { !pendingBatchImages.isEmpty }, set: { if !$0 { pendingBatchImages = [] } })
    }

    private var batchImagesDeleteTitle: String {
        LP("images.delete.title", count: pendingBatchImages.count)
    }

    var body: some View {
        ScrollView {
            // Прогресс скачивания — отдельным блоком сверху вкладки, а не окном
            // поверх других экранов (`t_9f343b4c`, замечание владельца).
            DownloadStrip()
                .padding([.horizontal, .top], 12)

            if !model.missingImages.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("images.missing.section"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(SteadTheme.secondaryText)
                        .padding(.horizontal, 4)
                    ForEach(model.missingImages) { missing in
                        missingImageRow(missing)
                    }
                }
                .padding([.horizontal, .top], 12)
            }

            if model.imageRows.contains(where: { ImageCatalog.isStoredID($0.id) }) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "iphone")
                        .foregroundStyle(.tint)
                    Text(L("images.stored.hint"))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.footnote)
                .foregroundStyle(SteadTheme.secondaryText)
                .padding(.horizontal, 16)
                .padding(.top, 12)
            }

            if model.imageRows.isEmpty {
                ContentUnavailableView {
                    Label(L("images.empty.title"), systemImage: "square.stack.3d.up")
                } description: {
                    Text(L("images.empty.message"))
                }
                .padding(.top, 40)
            } else if visibleImages.isEmpty {
                SearchEmptyView(query: searchText, filter: filter.title) {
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
        .navigationTitle(L("tab.images"))
        // Список предложений — производная от состояния, поэтому при каждом
        // входе во вкладку он пересчитывается вместе с образами: «скачал и
        // снова удалил образ» не должен оставлять список без предложения.
        .task { await model.refreshEngineState() }
        .refreshable { await model.refreshEngineState() }
        .searchable(text: $searchText, prompt: L("images.search.prompt"))
        .toolbar {
            if !selecting {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        referenceToDownload = ""
                        showingDownload = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(L("images.download.title"))
                }
            }
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(selected.count == model.imageRows.count ? L("common.deselectAll") : L("common.selectAll")) {
                        if selected.count == model.imageRows.count {
                            selected.removeAll()
                        } else {
                            selected = Set(model.imageRows.map { $0.id })
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        // Число и список — в подтверждении, а не после удаления.
                        pendingBatchImages = model.imageRows.filter { selected.contains($0.id) }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityLabel(L("common.deleteSelected"))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingUnusedCleanup = true
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel(L("common.removeUnused"))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("common.done")) {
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
                            Label(L("common.refresh"), systemImage: "arrow.clockwise")
                        }
                        Button {
                            selecting = true
                        } label: {
                            Label(L("common.selectMultiple"), systemImage: "checkmark.circle")
                        }
                        Divider()
                        Picker(L("common.filter"), selection: $filter) {
                            ForEach(ImageFilter.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        Picker(L("images.sort.picker"), selection: $sortKey) {
                            ForEach(ImageSort.all) { key in
                                Text(L(key.titleKey)).tag(key)
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel(L("images.menu"))
                }
            }
        }
        .confirmationDialog(
            L("images.unused.title"),
            isPresented: $showingUnusedCleanup,
            titleVisibility: .visible
        ) {
            Button(L("common.remove"), role: .destructive) {
                Task { await model.removeUnusedImages() }
            }
            Button(L("common.cancel"), role: .cancel) {}
        } message: {
            Text(L("images.unused.message"))
        }
        .confirmationDialog(
            batchImagesDeleteTitle,
            isPresented: showingBatchImagesDelete,
            titleVisibility: .visible
        ) {
            Button(L("common.delete"), role: .destructive) {
                let targets = pendingBatchImages
                pendingBatchImages = []
                Task { await deleteSelected(targets) }
            }
            Button(L("common.cancel"), role: .cancel) { pendingBatchImages = [] }
        } message: {
            Text(L("images.delete.batch.message"))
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
            isPresented: isPresent(pendingDelete, clearing: { pendingDelete = nil }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { image in
            Button(deleteConfirmTitle(for: image), role: .destructive) {
                let target = image
                pendingDelete = nil
                Task { await model.deleteImage(target) }
            }
            Button(L("common.cancel"), role: .cancel) { pendingDelete = nil }
        } message: { image in
            Text(deleteMessage(for: image))
        }
    }

    /// Заголовок диалога удаления: занятость образа — в заголовке, а не в
    /// мелком тексте, иначе её не видно.
    private var deleteTitle: String {
        guard let image = pendingDelete else { return L("images.delete.title") }
        let used = model.containerNames(using: image).count
        guard used > 0 else { return L("images.delete.title") }
        return LP("images.delete.usedBy", count: used)
    }

    private func deleteConfirmTitle(for image: ImageSummary) -> String {
        model.containerNames(using: image).isEmpty ? L("common.delete") : L("common.deleteAnyway")
    }

    private func deleteMessage(for image: ImageSummary) -> String {
        let names = model.containerNames(using: image)
        let reference = image.repoTags.first.map(shortReference) ?? image.id
        if image.inStore && image.inDocker {
            // Образ лежит в двух местах сразу: молча удалять половину — врать
            // «удалено», поэтому говорим прямо, что уйдёт и то и другое.
            return L("images.delete.both", reference)
        }
        if image.inStore || ImageCatalog.isStoredID(image.id) {
            return L("images.delete.store", reference)
        }
        guard !names.isEmpty else {
            return L("images.delete.docker", reference)
        }
        return L("images.delete.inUse", names.joined(separator: ", "))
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

    /// Подпись карточки образа для VoiceOver: имя, размер или ход загрузки,
    /// статус места и выбранность. Собирается словами, а не из иконок.
    private func imageAccessibilityLabel(_ image: ImageSummary) -> String {
        var parts = [image.repoTags.first.map(shortReference) ?? L("images.a11y.noTag")]
        if let download = model.download(rowID: image.id) {
            parts.append(coreText(DownloadStatus.short(download)))
        } else if image.sizeBytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: image.sizeBytes, countStyle: .file))
        } else {
            parts.append(L("images.size.unknown"))
        }
        if let title = model.imageStatus(for: image).title { parts.append(coreText(title)) }
        if selecting {
            parts.append(selected.contains(image.id) ? L("card.a11y.selected") : L("card.a11y.notSelected"))
        }
        return parts.joined(separator: ", ")
    }

    private func imageCard(_ image: ImageSummary) -> some View {
        let reference = image.repoTags.first ?? ""
        let status = model.imageStatus(for: image)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(image.repoTags.first.map(shortReference) ?? "<none>")
                    .font(.caption.monospaced())
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            if let download = model.download(rowID: image.id) {
                // Проценты и состояние — из общей модели загрузок: та же
                // правда, что в блоке прогресса и на карточке контейнера.
                Text(verbatim: coreText(DownloadStatus.short(download)))
                    .font(.caption2)
                    .foregroundStyle(download.state == .running ? AnyShapeStyle(.tint) : AnyShapeStyle(SteadTheme.attention))
                    .accessibilityIdentifier("image-download-\(download.reference)")
            } else {
                Text(image.sizeBytes > 0
                     ? ByteCountFormatter.string(fromByteCount: image.sizeBytes, countStyle: .file)
                     : L("images.size.unknown"))
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
            // Статус образа — одной строкой из одной модели (`ImageStatus`):
            // «в хранилище», «в Docker», «в хранилище · в Docker», «импортирую
            // образ…», «ошибка импорта: …». Признак места и состояние импорта
            // не рисуются двумя разными строками.
            if let title = status.title {
                HStack(spacing: 8) {
                    if status.isImporting, let anchor = status.timerAnchor {
                        TickingText(anchor: anchor) { date in
                            coreText(model.imageStatus(for: image, at: date).title(at: date) ?? title)
                        }
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                        .lineLimit(2)
                        .accessibilityIdentifier("image-status-\(image.id)")
                    } else {
                        Text(coreText(title))
                            .font(.caption2)
                            .foregroundStyle(status.canRetryImport ? AnyShapeStyle(SteadTheme.attention) : AnyShapeStyle(.secondary))
                            .lineLimit(2)
                            .accessibilityIdentifier("image-status-\(image.id)")
                    }
                    if status.canCancel {
                        Button(L("images.import.cancel")) {
                            model.cancelImport(reference)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .accessibilityIdentifier("image-import-cancel-\(image.id)")
                    }
                    if status.canRetryImport {
                        Button(L("images.import.retry")) {
                            model.retryImport(reference)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            } else if !image.id.hasPrefix("pending-"), !image.id.hasPrefix("downloading-") {
                Text(String(image.id.replacingOccurrences(of: "sha256:", with: "").prefix(12)))
                    .font(.caption2.monospaced())
                    .foregroundStyle(SteadTheme.secondaryText)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: ServiceCardView.cardHeight, alignment: .topLeading)
        .background(SteadTheme.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .topTrailing) {
            if selecting {
                Image(systemName: selected.contains(image.id) ? "checkmark.circle.fill" : "circle")
                    .font(.footnote)
                    .foregroundStyle(selected.contains(image.id) ? Color.accentColor : Color.secondary)
                    .padding(6)
                    // Выбранность сказана в подписи карточки словами.
                    .accessibilityHidden(true)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture {
            if selecting { toggleSelection(image) }
        }
        // Карточка образа — тоже один элемент: имя, размер, статус и то, выбран
        // ли он. Действия дублируются в меню действий: до контекстного меню
        // долгого нажатия незрячий на элементе, которого нет в обходе, не
        // доберётся.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(imageAccessibilityLabel(image))
        .accessibilityAddTraits(selecting ? .isButton : AccessibilityTraits())
        .accessibilityHint(selecting ? L("card.a11y.selectHint") : L("common.a11y.actionsHint"))
        .accessibilityAction {
            if selecting { toggleSelection(image) }
        }
        .accessibilityActionIf(!selecting, named: L("images.createContainer")) {
            createContainerImage = image.repoTags.first.map(shortReference) ?? image.id
            showingCreateContainer = true
        }
        .accessibilityActionIf(!selecting && model.imageStatus(for: image).canRetryImport, named: L("images.import.retry")) {
            model.retryImport(reference)
        }
        .accessibilityActionIf(!selecting, named: L("common.delete")) {
            pendingDelete = image
        }
        .contextMenu {
            if !selecting {
                // «Создать контейнер» из образа: имя уже известно, набирать его
                // руками незачем.
                Button {
                    createContainerImage = image.repoTags.first.map(shortReference) ?? image.id
                    showingCreateContainer = true
                } label: {
                    Label(L("images.createContainer"), systemImage: "shippingbox")
                }
                Button(role: .destructive) {
                    pendingDelete = image
                } label: {
                    Label(L("common.delete"), systemImage: "trash")
                }
            }
        }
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
                    .foregroundStyle(SteadTheme.secondaryText)
            }
            Spacer(minLength: 0)
            Button(L("common.download")) {
                model.downloadImage(image: missing.reference)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(10)
        .background(SteadTheme.surface, in: RoundedRectangle(cornerRadius: 12))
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
                Section(L("download.image.section")) {
                    TextField("nginx:alpine", text: $image, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(1...3)
                        .font(.body.monospaced())
                }
                Section(L("download.registry.section")) {
                    TextField("docker.io, mirror.gcr.io", text: $registry, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(1...3)
                        .font(.body.monospaced())
                }
            }
            .navigationTitle(L("images.download.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("common.cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("common.download")) {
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
        case all, used, unused

        var title: String {
            switch self {
            case .all: return L("volumes.filter.all")
            case .used: return L("volumes.filter.used")
            case .unused: return L("volumes.filter.unused")
            }
        }
    }

    /// Сетка подстраивается под ширину — та же, что у контейнеров и образов.
    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 12)]

    /// Строки и происхождение собирает ядро (`VolumeInventory`): экран не
    /// угадывает, чья это папка, и не показывает человеку имя-хеш.
    private var inventory: VolumeInventory { model.volumeInventory }

    /// Основной список: у каждой папки есть хозяин (человек, контейнер или
    /// сервис). Остатки и безымянные живут отдельной группой ниже.
    private var namedRows: [VolumeRow] {
        let needle = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        var items = inventory.named
        if !needle.isEmpty {
            items = items.filter { $0.volume.name.lowercased().contains(needle) }
        }
        switch filter {
        case .all: break
        case .used: items = items.filter { !$0.owners.isEmpty }
        case .unused: items = items.filter { $0.owners.isEmpty }
        }
        return items
    }

    /// Остатки: контейнера-хозяина нет, либо имя придумал Docker.
    private var unnamedRows: [VolumeRow] {
        let needle = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return inventory.unnamed }
        return inventory.unnamed.filter { row in
            row.volume.name.lowercased().contains(needle)
                || coreText(row.originText).lowercased().contains(needle)
        }
    }

    /// Заголовок диалога отдельным свойством: см. комментарий в ContainersView.
    private var showingBatchVolumesDelete: Binding<Bool> {
        Binding(get: { !pendingBatchVolumes.isEmpty }, set: { if !$0 { pendingBatchVolumes = [] } })
    }

    private var batchVolumesDeleteTitle: String {
        LP("volumes.delete.title", count: pendingBatchVolumes.count)
    }

    var body: some View {
        ScrollView {
            if model.volumes.isEmpty {
                // Docker не запускается сам (`EngineDemand`): пустой список без
                // объяснения читался бы как «папок нет».
                if model.engineState != .ready {
                    ContentUnavailableView {
                        Label(L("volumes.engineOff.title"), systemImage: "externaldrive")
                    } description: {
                        Text(L("volumes.engineOff.message"))
                    }
                    .accessibilityIdentifier("volumesEngineOff")
                    .padding(.top, 40)
                } else {
                    ContentUnavailableView {
                        Label(L("volumes.empty.title"), systemImage: "externaldrive")
                    } description: {
                        Text(L("volumes.empty.message"))
                    }
                    .padding(.top, 40)
                }
            } else if namedRows.isEmpty && unnamedRows.isEmpty {
                SearchEmptyView(query: searchText, filter: filter.title) {
                    searchText = ""
                    filter = .all
                }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    if namedRows.isEmpty {
                        Text(L("volumes.filter.empty"))
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                    } else {
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(namedRows) { row in
                                volumeCard(row)
                            }
                        }
                    }
                    if !unnamedRows.isEmpty {
                        unnamedSection
                    }
                }
                .padding(12)
            }
        }
        .navigationTitle(L("tab.volumes"))
        .searchable(text: $searchText, prompt: L("volumes.name"))
        .refreshable {
            await model.refreshEngineState()
            await model.refreshVolumeSizes()
        }
        .task {
            // Размеры папок — отдельный дорогой запрос: спрашиваем при заходе на
            // экран и по «потянуть вниз», а не в каждом обновлении списка.
            await model.refreshVolumeSizes()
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
                    .accessibilityLabel(L("volumes.create"))
                }
            }
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(selected.count == namedRows.count ? L("common.deselectAll") : L("common.selectAll")) {
                        if selected.count == namedRows.count {
                            selected.removeAll()
                        } else {
                            selected = Set(namedRows.map(\.id))
                        }
                    }
                    .disabled(namedRows.isEmpty)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        // Данные в папках пропадают навсегда: сначала число и
                        // список, потом удаление.
                        pendingBatchVolumes = inventory.named
                            .filter { selected.contains($0.id) }
                            .map { $0.volume.name }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityLabel(L("common.deleteSelected"))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingUnusedCleanup = true
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel(L("common.removeUnused"))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("common.done")) {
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
                            Label(L("common.refresh"), systemImage: "arrow.clockwise")
                        }
                        Button {
                            selecting = true
                        } label: {
                            Label(L("common.selectMultiple"), systemImage: "checkmark.circle")
                        }
                        Divider()
                        Picker(L("common.filter"), selection: $filter) {
                            ForEach(VolumeFilter.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel(L("volumes.menu"))
                }
            }
        }
        .confirmationDialog(
            L("volumes.unused.title"),
            isPresented: $showingUnusedCleanup,
            titleVisibility: .visible
        ) {
            Button(L("common.remove"), role: .destructive) {
                Task { await model.removeUnusedVolumes() }
            }
            Button(L("common.cancel"), role: .cancel) {}
        } message: {
            Text(L("volumes.unused.message"))
        }
        .confirmationDialog(
            batchVolumesDeleteTitle,
            isPresented: showingBatchVolumesDelete,
            titleVisibility: .visible
        ) {
            Button(L("common.delete"), role: .destructive) {
                let names = pendingBatchVolumes
                pendingBatchVolumes = []
                selected.removeAll()
                selecting = false
                Task { await model.deleteVolumes(names: names) }
            }
            Button(L("common.cancel"), role: .cancel) { pendingBatchVolumes = [] }
        } message: {
            Text(L("volumes.delete.batch.message", pendingBatchVolumes.joined(separator: ", ")))
        }
        .sheet(isPresented: $showingCreate) {
            NavigationStack {
                Form {
                    Section(L("volumes.name")) {
                        TextField("data", text: $newName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.body.monospaced())
                    }
                }
                .navigationTitle(L("volumes.create.title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L("common.cancel")) { showingCreate = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L("common.create")) {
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
            L("volumes.delete.title"),
            isPresented: isPresent(pendingDelete, clearing: { pendingDelete = nil }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { volume in
            Button(L("common.delete"), role: .destructive) {
                let target = volume
                pendingDelete = nil
                Task { await model.deleteVolume(target) }
            }
            Button(L("common.cancel"), role: .cancel) { pendingDelete = nil }
        } message: { volume in
            Text(L("volumes.delete.message", volume.name))
        }
        .confirmationDialog(
            L("common.resetData.confirm"),
            isPresented: isPresent(pendingReset, clearing: { pendingReset = nil }),
            titleVisibility: .visible,
            presenting: pendingReset
        ) { volume in
            Button(L("common.reset"), role: .destructive) {
                let name = volume.name
                pendingReset = nil
                Task { await model.resetVolume(name: name) }
            }
            Button(L("common.cancel"), role: .cancel) { pendingReset = nil }
        } message: { volume in
            Text(L("volumes.reset.message", volume.name))
        }
    }

    private func toggleSelection(_ volume: VolumeSummary) {
        if selected.contains(volume.id) {
            selected.remove(volume.id)
        } else {
            selected.insert(volume.id)
        }
    }

    /// Группа папок без хозяина: остатки от удалённых контейнеров и безымянные
    /// папки Docker. Здесь же кнопка «Удалить все» — иначе человек искал бы
    /// каждую из них в общем списке (`t_68dbd0bf`).
    private var unnamedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(L("volumes.orphans.title"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button(L("common.deleteAll"), role: .destructive) {
                    pendingBatchVolumes = unnamedRows.map { $0.volume.name }
                }
                .font(.footnote)
            }
            Text(L("volumes.orphans.message"))
                .font(.caption)
                .foregroundStyle(SteadTheme.secondaryText)
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(unnamedRows) { row in
                    volumeCard(row)
                }
            }
        }
        .padding(.top, 4)
    }

    /// Карточка папки: имя, происхождение (кто создал и чей контейнер),
    /// размер. У папок без хозяина — кнопка удаления прямо на карточке.
    /// Подпись карточки папки для VoiceOver: имя, кто создал, размер.
    private func volumeAccessibilityLabel(_ row: VolumeRow) -> String {
        var parts = [L("volumes.a11y.folder", coreText(row.title)), coreText(row.originText), coreText(row.sizeText)]
        if selecting {
            parts.append(selected.contains(row.id) ? L("card.a11y.selected") : L("card.a11y.notSelected"))
        }
        return parts.joined(separator: ", ")
    }

    private func volumeCard(_ row: VolumeRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(coreText(row.title))
                .font(.caption.monospaced())
                .lineLimit(2)
            Text(coreText(row.originText))
                .font(.caption2)
                .foregroundStyle(SteadTheme.secondaryText)
                .lineLimit(3)
            Text(coreText(row.sizeText))
                .font(.caption2)
                .foregroundStyle(SteadTheme.secondaryText)
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: ServiceCardView.cardHeight, alignment: .topLeading)
        .background(SteadTheme.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .topTrailing) {
            if selecting {
                Image(systemName: selected.contains(row.id) ? "checkmark.circle.fill" : "circle")
                    .font(.footnote)
                    .foregroundStyle(selected.contains(row.id) ? Color.accentColor : Color.secondary)
                    .padding(6)
                    // Выбранность сказана в подписи карточки словами.
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if row.isUnnamed && !selecting {
                Button {
                    pendingDelete = row.volume
                } label: {
                    Image(systemName: "trash")
                        .font(.footnote)
                        .padding(8)
                }
                .buttonStyle(.plain)
                            .foregroundStyle(SteadTheme.secondaryText)
                            .tapTarget()
                            .accessibilityLabel(L("volumes.delete.a11y", coreText(row.title)))
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture {
            if selecting { toggleSelection(row.volume) }
        }
        // Папка — один элемент обхода: имя, происхождение, размер и то, выбран
        // ли он. Кнопка удаления внутри карточки для VoiceOver становится
        // действием: у элемента с `children: .ignore` своих кнопок нет.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(volumeAccessibilityLabel(row))
        .accessibilityAddTraits(selecting ? .isButton : AccessibilityTraits())
        .accessibilityHint(selecting ? L("card.a11y.selectHint") : L("common.a11y.actionsHint"))
        .accessibilityAction {
            if selecting { toggleSelection(row.volume) }
        }
        .accessibilityActionIf(!selecting && row.isUnnamed, named: L("common.delete")) {
            pendingDelete = row.volume
        }
        .accessibilityActionIf(!selecting, named: L("common.resetData")) {
            pendingReset = row.volume
        }
        .accessibilityActionIf(!selecting, named: L("common.delete")) {
            pendingDelete = row.volume
        }
        .contextMenu {
            if !selecting {
                Button {
                    pendingReset = row.volume
                } label: {
                    Label(L("common.resetData"), systemImage: "arrow.counterclockwise")
                }
                Button(role: .destructive) {
                    pendingDelete = row.volume
                } label: {
                    Label(L("common.delete"), systemImage: "trash")
                }
            }
        }
    }
}

/// Настройки приложения: среда, логи, диагностика, очистка — по разделам.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(Localization.self) private var localization
    @State private var presence = LocalNetwork.presence()

    var body: some View {
        // `@Bindable` — чтобы переключатель писал прямо в модель: только так
        // его состояние и экран идут от одного значения. Своя копия (@State или
        // замыкание `get` от модели) отставала, и тумблер выглядел мёртвым.
        @Bindable var model = model
        @Bindable var localization = localization
        List {
            // Язык — первым: это единственная настройка, которая меняет весь
            // остальной экран, и искать её в конце списка незачем.
            Section {
                Picker(L("settings.language.section"), selection: $localization.preference) {
                    ForEach(localization.options) { option in
                        Text(localization.title(for: option)).tag(option)
                    }
                }
                Text(L("settings.language.hint"))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
            }

            Section(L("settings.address.section")) {
                if let wifi = presence.wifiAddress {
                    LabeledContent(L("address.kind.wifi")) {
                        Text(wifi)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                }
                if let hotspot = presence.hotspotAddress {
                    LabeledContent(L("address.kind.hotspot")) {
                        Text(hotspot)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                }
                // Мобильный IP не показывается: по нему другое устройство до
                // телефона не дотянется, и «адресом телефона» он не является
                // (владелец: «Почему в адресе телефона указано 2 IP?»).
                if !presence.canBeReached {
                    Text(L("settings.address.none"))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                if presence.cellularAddress != nil, !presence.canBeReached {
                    // Честно: адрес оператора другому устройству не виден.
                    Text(L("settings.address.cellularHint"))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                Button(L("settings.address.refresh")) { presence = LocalNetwork.presence() }
                if let port = model.servicePorts.values.sorted().first {
                    NavigationLink(L("settings.address.openFromLaptop")) {
                        OpenFromLaptopView(
                            port: port,
                            deviceName: model.deviceDisplayName,
                            presence: presence
                        )
                    }
                }
            }

            Section("Docker") {
                LabeledContent("Docker") {
                    EngineBadge(state: model.engineState, ticker: model.bootTicker)
                }
                NavigationLink(L("settings.resources")) { ResourcesView() }
                // Вход в реестр: без него Docker Hub ограничивает анонимные
                // загрузки, и «нужны учётные данные» не вылечить на месте.
                NavigationLink {
                    RegistryAccountsView()
                } label: {
                    LabeledContent(L("settings.registries")) {
                        Text(
                            model.registryAccounts.isEmpty
                                ? L("settings.registries.anonymous")
                                : "\(model.registryAccounts.count)"
                        )
                    }
                }
                .accessibilityIdentifier("settings-registries")
                Button(L("settings.restartDocker")) {
                    Task { await model.restart() }
                }
                .disabled(model.isPreparingGuest)
            }

            Section(L("settings.background.section")) {
                // Прямо говорим, что среда не переживает сворачивание: обещать
                // фоновую работу нельзя, iOS приостановит приложение.
                Text(L("settings.background.hint"))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
                // Чтение в теле — это подписка экрана на изменение значения.
                let notifyOn = model.notifyOnPause
                Toggle(L("settings.background.notify"), isOn: $model.notifyOnPause)
                    .onChange(of: notifyOn) { _, value in
                        // Разрешение спрашиваем после того, как тумблер уже
                        // сдвинулся: диалог системы не должен подвешивать экран.
                        notifyLog.notice("toggle tapped → \(value, privacy: .public)")
                        Task { await model.setNotifyOnPause(value) }
                    }
                if let explanation = model.notifyExplanation {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(coreText(explanation))
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                        Button(L("settings.background.openSystemSettings")) {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .font(.footnote)
                    }
                }
            }

            Section(L("settings.diagnostics.section")) {
                NavigationLink(L("settings.diagnostics.hub")) { DiagnosticsHubView() }
            }

            Section("HTTPS") {
                // Переключатель живёт на своём экране: включать HTTPS молча
                // нельзя, сначала профиль и «Полное доверие».
                NavigationLink(L("settings.https.link")) { HttpsSettingsView() }
                Text(model.https.enabled ? L("common.enabled") : L("common.disabled"))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
            }

            Section {
                NavigationLink(L("settings.about")) { AboutView() }
                    .accessibilityIdentifier("settings-about")
            }

        }
        .navigationTitle(L("settings.title"))
        // Разрешение могли поменять в «Настройках» iOS, пока Stead был свёрнут:
        // текст под тумблером обязан это учитывать.
        .task { await model.refreshNotifyExplanation() }
    }
}

struct ResourcesView: View {
    @Environment(AppModel.self) private var model
    @State private var memoryMB: Double = 768
    @State private var cpus: Double = 2

    /// Границы ползунка — бюджет устройства, а не «на глаз»: открытый экран
    /// раньше показывал 2048 МБ при фактических 1024 и при применении отдавал
    /// гостю больше, чем помещается под jetsam.
    private var lowerMB: Double { Double(min(model.minGuestMemoryMB, model.maxGuestMemoryMB)) }
    private var upperMB: Double { Double(max(model.maxGuestMemoryMB, model.minGuestMemoryMB)) }

    var body: some View {
        Form {
            Section(L("resources.memory.section")) {
                Slider(
                    value: $memoryMB,
                    in: lowerMB...max(upperMB, lowerMB + 1),
                    step: Double(MemoryBudget.memoryStepMB)
                ) {
                    Text(L("resources.memory.label"))
                } minimumValueLabel: {
                    Text(L("resources.memory.value", Int(lowerMB))).font(.caption2)
                } maximumValueLabel: {
                    Text(L("resources.memory.value", Int(upperMB))).font(.caption2)
                }
                LabeledContent(
                    L("resources.memory.selected"),
                    value: L("resources.memory.value", Int(memoryMB))
                )
                Text(L("resources.memory.max", model.maxGuestMemoryMB))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
                if ResourcePolicy.highMemoryWarning(memoryMB: Int(memoryMB)) != nil {
                    Text(L("resources.memory.warning"))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.attentionText)
                }
            }

            Section(L("resources.cores.section")) {
                // Число и слово склоняются по языку: «1 ядро / 3 ядра / 3 cores».
                Stepper(
                    LP("resources.cores", count: Int(cpus)),
                    value: $cpus,
                    in: Double(GuestResources.minimumCPUCount)...Double(GuestResources.maximumCPUCount)
                )
            }

            Section {
                if let running = model.runningResources {
                    Text(L(
                        "resources.current",
                        GuestResources.gigabytes(running.memoryMB),
                        running.cpuCount
                    ))
                    .font(.footnote)
                }
                if let error = model.resourceError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.failedText)
                }
                if let notice = model.resourceNotice {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                if let proposal = model.memoryProposal {
                    Text(L("resources.memory.proposal", proposal.failedMB, proposal.proposedMB))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.attentionText)
                    Button(L("resources.memory.proposal.accept", proposal.proposedMB)) {
                        model.acceptMemoryProposal()
                    }
                }
                Text(L("resources.hint"))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
                Button(L("resources.apply")) {
                    model.changeResources(memoryMB: Int(memoryMB), cpus: Int(cpus))
                }
            }
        }
        .navigationTitle(L("resources.title"))
        .onAppear {
            memoryMB = Double(
                min(max(model.budget.guestMemoryMB, Int(lowerMB)), Int(upperMB))
            )
            cpus = Double(
                min(
                    max(model.budget.cpuCount, GuestResources.minimumCPUCount),
                    GuestResources.maximumCPUCount
                )
            )
        }
    }
}

/// Подменю «Диагностика»: состояние среды и логи рядом, но не в одной куче.
struct DiagnosticsHubView: View {
    var body: some View {
        List {
            NavigationLink {
                StateFactsView()
            } label: {
                Label(L("diagnostics.state"), systemImage: "gauge.with.dots.needle.bottom.50percent")
            }
            NavigationLink {
                LogsScreen()
            } label: {
                Label(L("diagnostics.logs"), systemImage: "doc.text.magnifyingglass")
            }
        }
        .navigationTitle(L("diagnostics.title"))
    }
}

/// Сырой текст ошибки: домен, код, адрес демона.
///
/// Отдельный экран, а не текст в алерте: в алерте важен ответ «что делать», а
/// код нужен редко и мешает. Здесь его можно выделить и скопировать.
/// Хвост журнала того запуска, который не поднялся: кнопка «Показать логи» из
/// баннера отказа. Показываем именно последний запуск целиком с его номером —
/// не «все логи», иначе причина снова теряется среди старых строк.
struct BootFailureLogView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    /// Упавший запуск: последний в журнале (закрытые запуски идут по убыванию).
    private var runID: Int? {
        model.runLog.currentRunID ?? model.runLog.runs.first?.id
    }

    private var lines: [String] {
        guard let runID else { return [] }
        return model.runLog.tail(of: runID, limit: 200)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if lines.isEmpty {
                    Text(L("bootLogs.empty"))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                } else {
                    Text(lines.joined(separator: "\n"))
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
            }
            .navigationTitle(runID.map { L("bootLogs.title.run", $0) } ?? L("bootLogs.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L("common.close")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(copied ? L("common.copied") : L("common.copy")) {
                        UIPasteboard.general.string = lines.joined(separator: "\n")
                        copied = true
                    }
                    .disabled(lines.isEmpty)
                }
            }
        }
    }
}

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
            .navigationTitle(L("common.details"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("common.close")) { dismiss() }
                }
            }
        }
    }
}

/// «Ничего не найдено»: поиск или фильтр скрыли всё содержимое.
///
/// Раньше ветка была только для «объектов нет вообще», и на пустом результате
/// поиска под строкой оставался чёрный экран без выхода.
///
/// Теперь это системный `ContentUnavailableView`: заголовок, объяснение и
/// кнопка выхода — штатная типографика, центрирование, Dynamic Type и
/// VoiceOver достаются бесплатно. Свой блок повторял его вручную.
struct SearchEmptyView: View {
    let query: String
    let filter: String
    let onReset: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(L("search.empty.title"), systemImage: "magnifyingglass")
        } description: {
            Text(message)
        } actions: {
            Button(L("search.reset"), action: onReset)
        }
    }

    private var message: String {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            return L("search.empty.query", trimmed)
        }
        return L("search.empty.filter", filter)
    }
}
