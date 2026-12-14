// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Браузер образов: адрес реестра → репозиторий → теги → карточка тега.
///
/// Ручной ввод имени образа не отменяется и не прячется: браузер — кнопка рядом
/// с полем, и выбранный тег просто подставляется в него. Если реестр закрыл
/// список образов (у Docker Hub и ghcr `/v2/_catalog` отвечает 401 даже с
/// pull-токеном), браузер так и говорит и предлагает набрать имя репозитория —
/// это не поломка, а обычный ответ реестра (`docs/registry-browser-spec.md`).
///
/// Ядро (`RegistryBrowser`) ходит в сеть теми же `RegistryClient.authorize` и
/// `send`, что и загрузка образа: 401, 429, обрыв связи ведут себя одинаково и
/// одинаково объясняются человеку.
struct RegistryBrowserView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    /// Реестр из уже набранного образа: `nil` — Docker Hub.
    let initialRegistry: String?
    /// Что подставить в поле образа: полная ссылка `ghcr.io/owner/app:1.0`.
    let onPick: (String) -> Void

    @State private var browser = RegistryBrowserModel()

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L("registry.browser.close")) { dismiss() }
                            .accessibilityIdentifier("registry-browser-close")
                    }
                    if browser.canGoBack {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button {
                                browser.goBack()
                            } label: {
                                Label(L("registry.browser.back"), systemImage: "chevron.backward")
                            }
                            .accessibilityIdentifier("registry-browser-back")
                        }
                    }
                }
                .task {
                    // Учётные данные и адрес известны только здесь: экран
                    // открывается из формы, у которой есть и модель, и образ.
                    browser.start(
                        registry: initialRegistry,
                        credentials: app.registryCredentialBook
                    )
                }
        }
    }

    private var title: String {
        switch browser.screen {
        case .home: return L("registry.browser.title")
        case .repository: return browser.repositoryDisplayName ?? L("registry.browser.tags")
        case .tag(let tag): return tag
        }
    }

    @ViewBuilder
    private var content: some View {
        switch browser.screen {
        case .home:
            sourceScreen
        case .repository:
            tagsScreen
        case .tag(let tag):
            tagScreen(tag)
        }
    }

    // MARK: - Источник

    private var sourceScreen: some View {
        List {
            Section {
                TextField(L("registry.browser.registry.placeholder"), text: $browser.registry)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .onSubmit { browser.registryChanged() }
                    .accessibilityIdentifier("registry-browser-registry")
            } header: {
                Text(L("registry.browser.registry.section"))
            } footer: {
                Text(L("registry.browser.registry.hint"))
            }

            if browser.isHub {
                Section {
                    HStack(spacing: 8) {
                        TextField(L("registry.browser.search.placeholder"), text: $browser.query)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .onSubmit { browser.searchHub() }
                            .accessibilityIdentifier("registry-browser-search")
                        Button {
                            browser.searchHub()
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .accessibilityLabel(L("registry.browser.search.action"))
                        .accessibilityIdentifier("registry-browser-search-go")
                    }
                } header: {
                    Text(L("registry.browser.search.section"))
                }
            }

            Section {
                HStack(spacing: 8) {
                    TextField(L("registry.browser.repository.placeholder"), text: $browser.repositoryInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { browser.openTypedRepository() }
                        .accessibilityIdentifier("registry-browser-repository")
                    Button {
                        browser.openTypedRepository()
                    } label: {
                        Image(systemName: "arrow.right.circle")
                    }
                    .accessibilityLabel(L("registry.browser.repository.open"))
                    .accessibilityIdentifier("registry-browser-repository-open")
                }
                Button {
                    browser.loadCatalog()
                } label: {
                    Label(L("registry.browser.catalog"), systemImage: "square.grid.2x2")
                }
                .accessibilityIdentifier("registry-browser-catalog")
            } footer: {
                Text(L("registry.browser.manual"))
            }

            if !browser.hits.isEmpty {
                Section(L("registry.browser.search.results")) {
                    ForEach(browser.hits, id: \.repository) { hit in
                        Button {
                            browser.open(repository: hit.repository)
                        } label: {
                            searchRow(hit)
                        }
                        .accessibilityIdentifier("registry-browser-hit-\(hit.repository)")
                    }
                }
            }

            if !browser.repositories.isEmpty {
                Section(L("registry.browser.catalog.results")) {
                    ForEach(browser.repositories, id: \.self) { repository in
                        Button {
                            browser.open(repository: repository)
                        } label: {
                            Text(verbatim: RegistryBrowser.displayName(of: repository))
                                .font(.callout)
                        }
                        .accessibilityIdentifier("registry-browser-catalog-\(repository)")
                    }
                }
            }

            statusSection
        }
    }

    private func searchRow(_ hit: RegistrySearchHit) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(verbatim: hit.repository)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                if hit.official {
                    Text(L("registry.browser.official"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(SteadTheme.runningText)
                }
            }
            if let summary = hit.summary, !summary.isEmpty {
                Text(verbatim: summary)
                    .font(.caption)
                    .foregroundStyle(SteadTheme.secondaryText)
                    .lineLimit(2)
            }
            HStack(spacing: 12) {
                if let stars = hit.starCount {
                    Label(RegistryBrowserModel.count(stars), systemImage: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                if let pulls = hit.pullCount {
                    Label(RegistryBrowserModel.count(pulls), systemImage: "arrow.down.circle")
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Теги

    private var tagsScreen: some View {
        List {
            if let info = browser.info {
                Section {
                    if let summary = info.summary, !summary.isEmpty {
                        Text(verbatim: summary)
                            .font(.footnote)
                    } else {
                        Text(L("registry.browser.noDescription.other", info.source))
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                    }
                    if info.official == true {
                        Label(L("registry.browser.official"), systemImage: "checkmark.seal")
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.runningText)
                    }
                    HStack(spacing: 16) {
                        if let stars = info.starCount {
                            Label(RegistryBrowserModel.count(stars), systemImage: "star.fill")
                                .font(.caption)
                                .foregroundStyle(SteadTheme.secondaryText)
                        }
                        if let pulls = info.pullCount {
                            Label(RegistryBrowserModel.count(pulls), systemImage: "arrow.down.circle")
                                .font(.caption)
                                .foregroundStyle(SteadTheme.secondaryText)
                        }
                    }
                }
            }

            Section(L("registry.browser.tags")) {
                ForEach(browser.tags, id: \.self) { tag in
                    Button {
                        browser.open(tag: tag)
                    } label: {
                        HStack {
                            Text(verbatim: tag)
                                .font(.callout.monospaced())
                                .foregroundStyle(.primary)
                            Spacer()
                            if let detail = browser.details[tag] {
                                Text(RegistryBrowserModel.size(detail.sizeBytes))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(SteadTheme.secondaryText)
                                if !detail.runsOnIPhone {
                                    Image(systemName: "exclamationmark.triangle")
                                        .font(.caption)
                                        .foregroundStyle(SteadTheme.attention)
                                        .accessibilityLabel(L("registry.browser.noArm64"))
                                }
                            } else if browser.detailsLoading.contains(tag) {
                                ProgressView().controlSize(.mini)
                            }
                        }
                    }
                    .accessibilityIdentifier("registry-browser-tag-\(tag)")
                }
            }

            statusSection
        }
        .refreshable { browser.reloadTags() }
    }

    // MARK: - Карточка тега

    private func tagScreen(_ tag: String) -> some View {
        List {
            if let detail = browser.details[tag] {
                Section {
                    LabeledContent(L("registry.browser.size")) {
                        Text(RegistryBrowserModel.size(detail.sizeBytes))
                            .monospacedDigit()
                    }
                    LabeledContent(L("registry.browser.layers"), value: "\(detail.layerCount)")
                    LabeledContent(L("registry.browser.digest")) {
                        Text(verbatim: detail.digest)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    if let created = detail.createdAt {
                        LabeledContent(
                            L("registry.browser.created"),
                            value: RegistryBrowserModel.date(created)
                        )
                    }
                    LabeledContent(L("registry.browser.platform")) {
                        Text(verbatim: detail.platform ?? "—")
                            .monospaced()
                    }
                } header: {
                    Text(L("registry.browser.tag.title"))
                } footer: {
                    Text(
                        detail.runsOnIPhone
                            ? L("registry.browser.platform.arm64")
                            : L("registry.browser.platform.other", detail.platform ?? "")
                    )
                }

                Section {
                    Button {
                        app.downloadImage(image: browser.reference(for: tag))
                        dismiss()
                    } label: {
                        Label(L("registry.browser.download"), systemImage: "arrow.down.circle")
                    }
                    .disabled(!detail.runsOnIPhone)
                    .accessibilityIdentifier("registry-browser-download")

                    Button {
                        onPick(browser.reference(for: tag))
                        dismiss()
                    } label: {
                        Label(L("registry.browser.choose"), systemImage: "checkmark.circle")
                    }
                    .disabled(!detail.runsOnIPhone)
                    .accessibilityIdentifier("registry-browser-choose")
                } footer: {
                    Text(verbatim: browser.reference(for: tag))
                        .font(.caption.monospaced())
                }
            } else {
                Section {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(L("registry.browser.loading"))
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                    }
                }
            }

            // Описание и звёзды — если источник их вообще отдаёт. У не-Hub
            // раздела нет: ноль звёзд здесь означал бы «мы посчитали», а мы не
            // считали (`docs/registry-browser-spec.md`).
            if let info = browser.info, info.hasStoreMetadata {
                Section(L("registry.browser.about")) {
                    if let summary = info.summary, !summary.isEmpty {
                        Text(verbatim: summary)
                            .font(.footnote)
                    }
                    HStack(spacing: 16) {
                        if let stars = info.starCount {
                            Label(RegistryBrowserModel.count(stars), systemImage: "star.fill")
                                .font(.caption)
                                .foregroundStyle(SteadTheme.secondaryText)
                        }
                        if let pulls = info.pullCount {
                            Label(RegistryBrowserModel.count(pulls), systemImage: "arrow.down.circle")
                                .font(.caption)
                                .foregroundStyle(SteadTheme.secondaryText)
                        }
                        if info.official == true {
                            Text(L("registry.browser.official"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(SteadTheme.runningText)
                        }
                    }
                }
            }

            statusSection
        }
        .task { browser.loadDetail(tag) }
    }

    // MARK: - Состояния

    @ViewBuilder
    private var statusSection: some View {
        if browser.loading {
            Section {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(L("registry.browser.loading"))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
            }
        }
        if let message = browser.message {
            Section {
                Text(verbatim: message)
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.failed)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("registry-browser-error")
                if browser.needsSignIn {
                    Button(L("registry.browser.signIn")) {
                        dismiss()
                        app.requestRegistrySignIn()
                    }
                    .accessibilityIdentifier("registry-browser-signin")
                }
                Button(L("registry.browser.retry")) { browser.retry() }
                    .accessibilityIdentifier("registry-browser-retry")
            }
        }
    }
}

// MARK: - Модель экрана

/// Состояние браузера: один экран с тремя шагами (источник → теги → тег).
///
/// Отдельный класс, а не куча `@State` в вьюхе: шаги делят один браузер и один
/// кэш, а `Task` живёт дольше одного обновления тела.
@MainActor
@Observable
final class RegistryBrowserModel {
    enum Screen: Equatable {
        case home
        case repository
        case tag(String)
    }

    /// Адрес реестра, набранный человеком.
    var registry = "docker.io"
    var query = ""
    var repositoryInput = ""

    var screen: Screen = .home
    var hits: [RegistrySearchHit] = []
    var repositories: [String] = []
    var repository: String?
    var tags: [String] = []
    var details: [String: RegistryTag] = [:]
    var detailsLoading: Set<String> = []
    var info: RegistryRepositoryInfo?
    var loading = false
    var message: String?
    var needsSignIn = false

    private var credentialSource: (any RegistryCredentialSource)?
    private let cache = RegistryBrowseCache()
    private var started = false
    /// Действие для кнопки «Повторить»: чем закончился прошлый запрос.
    private var lastAction: (() -> Void)?
    /// Сколько тегов подгружаем сразу: у Hub каждый тег — это манифест, а
    /// лимит анонимных обращений общий на весь IP.
    private static let preloadLimit = 8
    private static let preloadConcurrency = 3

    var isHub: Bool {
        RegistryCredentials.isDockerHub(RegistryBrowser.host(registry))
    }

    var canGoBack: Bool {
        screen != .home
    }

    var repositoryDisplayName: String? {
        repository.map { RegistryBrowser.displayName(of: $0) }
    }

    /// Настройка один раз, на появление экрана: адрес из образа, если он там был.
    func start(registry initial: String?, credentials: (any RegistryCredentialSource)?) {
        guard !started else { return }
        started = true
        credentialSource = credentials
        if let initial, !initial.isEmpty {
            registry = initial
        }
        registryChanged()
    }

    // MARK: - Шаги

    func registryChanged() {
        screen = .home
        repository = nil
        tags = []
        details = [:]
        info = nil
        hits = []
        repositories = []
        message = nil
        needsSignIn = false
    }

    func goBack() {
        switch screen {
        case .home:
            return
        case .repository:
            screen = .home
            repository = nil
            tags = []
            details = [:]
            info = nil
        case .tag:
            if let repository {
                screen = .repository
            } else {
                screen = .home
            }
        }
        message = nil
    }

    func retry() {
        lastAction?()
    }

    // MARK: - Поиск и список

    func searchHub() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            hits = []
            message = nil
            return
        }
        lastAction = { [weak self] in self?.searchHub() }
        perform {
            let hits = try await self.browser().searchDockerHub(text)
            self.hits = hits
            self.repositories = []
            self.message = hits.isEmpty ? L("registry.browser.empty.search") : nil
        }
    }

    func loadCatalog() {
        lastAction = { [weak self] in self?.loadCatalog() }
        perform {
            let list = try await self.browser().repositories(registry: self.registry)
            self.repositories = list
            self.hits = []
            if list.isEmpty {
                self.message = L("registry.browser.empty.catalog")
            }
        }
    }

    func openTypedRepository() {
        let name = repositoryInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        repositoryInput = ""
        open(repository: name)
    }

    func open(repository raw: String) {
        let name = RegistryBrowser.repositoryName(
            registry: RegistryBrowser.host(registry),
            repository: raw
        )
        guard !name.isEmpty else { return }
        repository = name
        screen = .repository
        tags = []
        details = [:]
        info = nil
        message = nil
        needsSignIn = false
        lastAction = { [weak self] in self?.reloadTags() }
        loadInfo(name)
        reloadTags()
    }

    func reloadTags() {
        guard let repository else { return }
        loading = true
        message = nil
        needsSignIn = false
        let browser = browser()
        let registry = registry
        Task { [weak self] in
            do {
                let tags = try await browser.tags(registry: registry, repository: repository)
                guard let self, self.repository == repository else { return }
                self.tags = tags
                self.loading = false
                if tags.isEmpty {
                    self.message = L("registry.browser.empty.tags")
                } else {
                    self.preloadDetails(tags: Array(tags.prefix(Self.preloadLimit)))
                }
            } catch {
                guard let self else { return }
                self.loading = false
                self.fail(error)
            }
        }
    }

    /// Первые теги списка — с размером сразу. Остальные считаются по нажатию:
    /// двести тегов × два запроса — это весь лимит Hub за минуту.
    private func preloadDetails(tags: [String]) {
        let browser = browser()
        let registry = registry
        guard let repository else { return }
        for chunk in stride(from: 0, to: tags.count, by: Self.preloadConcurrency).map({
            Array(tags[$0..<min($0 + Self.preloadConcurrency, tags.count)])
        }) {
            Task { [weak self] in
                for tag in chunk {
                    guard let self, self.repository == repository else { return }
                    guard self.details[tag] == nil else { continue }
                    self.detailsLoading.insert(tag)
                    do {
                        let detail = try await browser.tag(
                            registry: registry,
                            repository: repository,
                            tag: tag
                        )
                        self.details[tag] = detail
                    } catch {
                        // Один непрочитанный тег не ломает список: размер просто
                        // останется неизвестным до нажатия.
                    }
                    self.detailsLoading.remove(tag)
                }
            }
        }
    }

    func open(tag: String) {
        screen = .tag(tag)
        message = nil
        loadDetail(tag)
    }

    func loadDetail(_ tag: String) {
        guard details[tag] == nil, let repository else { return }
        guard !detailsLoading.contains(tag) else { return }
        let browser = browser()
        let registry = registry
        detailsLoading.insert(tag)
        lastAction = { [weak self] in self?.loadDetail(tag) }
        Task { [weak self] in
            do {
                let detail = try await browser.tag(registry: registry, repository: repository, tag: tag)
                guard let self else { return }
                self.details[tag] = detail
                self.detailsLoading.remove(tag)
            } catch {
                guard let self else { return }
                self.detailsLoading.remove(tag)
                self.fail(error)
            }
        }
    }

    private func loadInfo(_ repository: String) {
        let browser = browser()
        let registry = registry
        Task { [weak self] in
            // Метаданные магазина — украшение карточки: их отсутствие не мешает
            // работе, поэтому отказ здесь молчит.
            let info = try? await browser.info(registry: registry, repository: repository)
            guard let self, self.repository == repository, let info else { return }
            self.info = info
        }
    }

    // MARK: - Ссылка для формы

    /// Полная ссылка для поля «образ»: `nginx:alpine`, `ghcr.io/owner/app:1.0`.
    func reference(for tag: String) -> String {
        guard let repository else { return tag }
        let host = RegistryBrowser.host(registry)
        let name = ImageName(
            registry: RegistryCredentials.isDockerHub(host) ? ImageName.dockerRegistry : host,
            repository: repository,
            tag: tag
        )
        return name.display
    }

    // MARK: - Сеть

    private func browser() -> RegistryBrowser {
        RegistryBrowser(
            transport: URLSessionRegistryTransport(),
            credentials: credentialSource,
            cache: cache
        )
    }

    /// Общая обёртка: загрузка, отказ человеческим текстом, отмена прошлого дела.
    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        loading = true
        message = nil
        needsSignIn = false
        Task {
            do {
                try await work()
                loading = false
            } catch {
                loading = false
                fail(error)
            }
        }
    }

    private func fail(_ error: Error) {
        if error is CancellationError { return }
        if let registry = error as? RegistryError {
            message = registry.description
            needsSignIn = registry.needsRegistrySignIn
            return
        }
        message = L("registry.browser.failed", error.localizedDescription)
    }

    // MARK: - Подписи

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    static func count(_ value: Int64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func count(_ value: Int) -> String {
        count(Int64(value))
    }
}
