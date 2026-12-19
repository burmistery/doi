import SwiftUI
import SteadCore
import DockerAPIKit

// Вкладка «Библиотека» (макет `s-library`): поиск по настоящему каталогу
// Docker Hub, «Реестры и входы» и выпадающий список установленных образов.
// Сборка из Dockerfile убрана из v1 (вернём в v2) — «+» здесь нет.
// Никаких «готовых приложений» из макета: карточки каталога приходят из
// Docker Hub, установленные образы — из хранилища iPhone и гостевого Docker.

struct LibraryScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var tab: SteadTab
    @State private var path: [AppRoute] = []
    @State private var query = ""
    @State private var showInstalled = false
    @State private var categoryID = ""
    @State private var selectedRepo: CatalogRepository?
    @State private var sheetBrowser: BrowserTarget?
    @FocusState private var searchFocused: Bool

    private var installed: [ImageRow] {
        controller.imageRows.filter { $0.inStore || $0.inDocker }
    }

    private var needle: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var isSearchMode: Bool {
        searchFocused || !needle.isEmpty
    }

    private func categoryAllowed(_ category: CatalogCategory) -> Bool {
        let key = (category.id + " " + category.title + " " + category.query).lowercased()
        return !key.contains("sbx") && !key.contains("sandbox") && !key.contains("compose")
    }

    /// Только docker-образы: sandbox-наборы (`sbx/…`) и compose-типы не
    /// показываем ни в категориях, ни в поиске.
    private func isDockerImage(_ repo: CatalogRepository) -> Bool {
        let ref = repo.reference.lowercased()
        let namespace = repo.namespace.lowercased()
        if namespace == "sbx" || ref.hasPrefix("sbx/") || ref == "sbx" { return false }
        if ref.contains("compose") && namespace == "docker" { return false }
        return true
    }

    private static func hubSort(_ left: CatalogRepository, _ right: CatalogRepository) -> Bool {
        if left.pullCount != right.pullCount { return left.pullCount > right.pullCount }
        if left.starCount != right.starCount { return left.starCount > right.starCount }
        return left.reference < right.reference
    }

    private var allCachedRepositories: [CatalogRepository] {
        var seen = Set<String>()
        var result: [CatalogRepository] = []
        for list in controller.catalogRepositories.values {
            for repo in list where isDockerImage(repo) && seen.insert(repo.reference).inserted {
                result.append(repo)
            }
        }
        return result.sorted(by: Self.hubSort)
    }

    private var popularRepositories: [CatalogRepository] {
        allCachedRepositories
    }

    private var searchRepositories: [CatalogRepository] {
        guard searchResultsMatchQuery else { return [] }
        return controller.catalogSearchResults.filter(isDockerImage).sorted(by: Self.hubSort)
    }

    private var displayedHub: [CatalogRepository] {
        if showInstalled { return [] }
        if !needle.isEmpty { return searchRepositories }
        if isSearchMode { return popularRepositories }
        let current = (controller.catalogRepositories[categoryID] ?? []).filter(isDockerImage).sorted(by: Self.hubSort)
        return current
    }

    /// Скачанные образы, подходящие под поиск (без учёта галки).
    private var installedMatches: [ImageRow] {
        installed.filter {
            needle.isEmpty || $0.reference.lowercased().contains(needle)
        }
        .sorted { $0.reference < $1.reference }
    }

    /// Установленные образы, которых нет среди результатов выдачи.
    private var installedFallback: [ImageRow] {
        let hub = Set(displayedHub.map { ImageNameMatch.normalize($0.reference) })
        return installedMatches.filter { !hub.contains(ImageNameMatch.normalize($0.reference)) }
    }

    /// Результаты поиска уже относятся к введённому запросу (не старые и не в процессе).
    private var searchResultsMatchQuery: Bool {
        !controller.catalogSearchLoading && trimmedQuery == controller.catalogSearchQuery
    }

    /// Ошибка поиска только для текущего введённого запроса.
    private var searchError: String? {
        searchResultsMatchQuery ? controller.catalogSearchError : nil
    }

    private var isSearchingHub: Bool {
        !needle.isEmpty && !showInstalled && (controller.catalogSearchLoading || !searchResultsMatchQuery)
    }

    // MARK: Подгрузка следующих страниц Библиотеки

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Поиск по непустому запросу, и результаты уже относятся к этому запросу.
    private var isSearchPaging: Bool {
        !showInstalled && !needle.isEmpty && trimmedQuery == controller.catalogSearchQuery
    }

    /// Обычный список категории (не поиск, не пустой фокус в поиске).
    private var isCategoryPaging: Bool {
        !showInstalled && needle.isEmpty && !isSearchMode
    }

    private var activeHasMore: Bool {
        if isSearchPaging { return controller.catalogSearchHasMore }
        if isCategoryPaging { return controller.catalogHasMore[categoryID] ?? false }
        return false
    }

    private var activeLoadingMore: Bool {
        if isSearchPaging { return controller.catalogSearchLoadingMore }
        if isCategoryPaging { return controller.catalogLoadingMore }
        return false
    }

    private var activeMoreError: String? {
        if isSearchPaging { return controller.catalogSearchMoreError }
        if isCategoryPaging { return controller.catalogMoreError }
        return nil
    }

    private var showsLoadMoreFooter: Bool {
        guard !showInstalled else { return false }
        if activeLoadingMore { return true }
        if let error = activeMoreError, !error.isEmpty { return true }
        return false
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 0) {
                    header
                    searchBar
                        .padding(.top, 10)
                    Toggle(isOn: $showInstalled) {
                        Text("Только установленные")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(SteadColors.label2)
                    }
                    .tint(SteadColors.blue)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .steadCard()
                    .padding(.top, 10)

                    if controller.operationBusy {
                        operationBanner
                    }
                    if let error = controller.operationError, !error.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(loc(error))
                                .font(SteadFont.caption)
                                .foregroundStyle(SteadColors.red)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let prompt = controller.registrySignIn {
                                Button(loc(prompt.title)) {
                                    path.append(.registries)
                                }
                                .buttonStyle(SoftSmallButtonStyle())
                            }
                        }
                        .padding(.top, 10)
                    }

                    catalogSection
                }
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.bottom, 132)
            }
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                // Следующая страница грузится только когда пользователь докрутил
                // до низа; после добавления страницы список становится выше,
                // поэтому автоподряд идущих страниц без прокрутки не будет.
                let remaining = geometry.contentSize.height - geometry.visibleRect.maxY
                return geometry.contentSize.height > geometry.visibleRect.height + 120
                    && remaining <= 420
            } action: { wasNearBottom, isNearBottom in
                if isNearBottom && !wasNearBottom {
                    loadMoreIfNeeded()
                }
            }
            .safeAreaPadding(.top, 8)
            .navigationDestination(for: AppRoute.self) { route in
                switch route {
                case .create(let image, let name):
                    ContainerFormScreen(mode: .create(image: image, name: name), path: $path)
                case .imageDetail(let reference):
                    ImageDetailScreen(reference: reference, path: $path)
                case .detail(let id):
                    AppDetailScreen(itemID: id, path: $path)
                case .edit(let id):
                    ContainerFormScreen(mode: .edit(localID: id), path: $path)
                case .engineSettings:
                    EngineSettingsScreen(path: $path)
                case .engineLog:
                    EngineLogScreen()
                case .registries:
                    RegistriesScreen(path: $path)
                case .registry(let host):
                    RegistryFormScreen(path: $path, existingDisplayHost: host)
                case .about:
                    AboutScreen()
                case .terminal(let id):
                    TerminalScreen(itemID: id, path: $path)
                case .group(let name):
                    GroupScreen(groupName: name, path: $path)
                case .cloneGroup(let name):
                    CloneGroupScreen(groupName: name, path: $path)
                case .cloneItem(let id):
                    CloneContainerScreen(itemID: id, path: $path)
                case .volumes:
                    VolumesScreen(path: $path)
                case .volumeFiles(let volume, let directory):
                    VolumeFilesScreen(volume: volume, path: directory, pathStack: $path)
                case .volumeEdit(let volume, let file):
                    VolumeEditorScreen(volume: volume, path: file, pathStack: $path)
                case .diagnostics:
                    DiagnosticsScreen()
                }
            }
            .sheet(isPresented: $controller.containerLogsVisible, onDismiss: {
                controller.stopContainerLogs()
            }) {
                ContainerLogsSheet().environmentObject(controller)
            }
            .fullScreenCover(item: $selectedRepo) { repo in
                CatalogImageSheet(
                    repo: repo,
                    installed: installed.contains { ImageNameMatch.same($0.reference, repo.reference) },
                    onCreate: { target in
                        selectedRepo = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            path.append(.create(image: target.reference, name: ""))
                        }
                    },
                    onOpenHub: { url in sheetBrowser = BrowserTarget(url: url) }
                )
                .sheet(item: $sheetBrowser) { target in
                    SafariSheet(url: target.url).ignoresSafeArea()
                }
            }
            .task(id: "\(needle)|\(showInstalled)") {
                guard !needle.isEmpty, !showInstalled else { return }
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
                await controller.searchCatalog(query: query)
                // Одна автоматическая повторная попытка при сетевом сбое,
                // чтобы короткий обрыв не выглядел как «ничего не найдено».
                if controller.catalogSearchError != nil,
                   controller.catalogSearchResults.isEmpty,
                   !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard !Task.isCancelled else { return }
                    await controller.searchCatalog(query: query, refresh: true)
                }
            }
            .task {
                await controller.loadCachedCatalog()
                // Старый catalog-cache.json хранил категории по алфавиту и
                // старые результаты поиска. После обновления один раз берём
                // свежий порядок Docker Hub; при офлайне повторим позже.
                let orderKey = "stead.catalogOrderCache.v2"
                if !UserDefaults.standard.bool(forKey: orderKey) {
                    await controller.loadCatalogCategories(refresh: true)
                    if controller.catalogError == nil {
                        UserDefaults.standard.set(true, forKey: orderKey)
                    }
                } else if controller.catalogCategories.isEmpty {
                    await controller.loadCatalogCategories()
                }
                let categories = controller.catalogCategories.filter(categoryAllowed)
                if categoryID.isEmpty || !categories.contains(where: { $0.id == categoryID }) {
                    categoryID = categories.first?.id ?? ""
                }
                if !categoryID.isEmpty, (controller.catalogRepositories[categoryID] ?? []).isEmpty {
                    await controller.loadCatalog(categoryID: categoryID)
                }
            }
            .onChange(of: controller.catalogCategories) { _, categories in
                guard categoryID.isEmpty || !categories.contains(where: { $0.id == categoryID }) else { return }
                guard let first = categories.filter(categoryAllowed).first else { return }
                categoryID = first.id
                Task { await controller.loadCatalog(categoryID: first.id) }
            }
            .onChange(of: searchFocused) { _, focused in
                guard focused, needle.isEmpty else { return }
                Task { await prefetchAllCategories() }
            }
        }
    }

    // MARK: Поиск

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 9) {
                Image(systemName: Glyph.search.systemName)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(SteadColors.label2)
                TextField("Поиск в библиотеке", text: $query)
                    .font(.system(size: 16))
                    .foregroundStyle(SteadColors.label)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($searchFocused)
                    .submitLabel(.search)
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: Glyph.x.systemName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(SteadColors.label3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Очистить поиск")
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .background(SteadColors.searchField, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5)
            )
            if isSearchMode {
                Button("Отмена") {
                    query = ""
                    searchFocused = false
                }
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(SteadColors.blue)
                .buttonStyle(.plain)
                .fixedSize()
            }
        }
    }

    /// Подгрузить в кэш остальные категории, чтобы единый список популярных
    /// образов при входе в поиск был полнее (сеть не блокирует показ кэша).
    private func prefetchAllCategories() async {
        for category in controller.catalogCategories where categoryAllowed(category) {
            guard !Task.isCancelled else { return }
            if (controller.catalogRepositories[category.id] ?? []).isEmpty {
                await controller.loadCatalog(categoryID: category.id)
            }
        }
    }

    // MARK: Шапка

    private var header: some View {
        LargeHeader(title: "Библиотека", compact: true, subtitle: "Образы — из них вы создаёте свои приложения") {
            EmptyView()
        }
    }

    private var operationBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(controller.operationStage.isEmpty ? "Работаю…" : controller.operationStage)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            if let progress = controller.pullProgress {
                pullProgressBar(progress)
                if !progress.statusText.isEmpty {
                    Text(progress.statusText)
                        .font(SteadFont.small)
                        .foregroundStyle(SteadColors.label2)
                        .lineLimit(2)
                }
            }
        }
        .padding(12)
        .steadCard()
        .padding(.top, 10)
    }

    /// Прогресс скачивания образа: полоса по доле байтов + проценты и объём.
    @ViewBuilder
    private func pullProgressBar(_ progress: DockerPullProgress) -> some View {
        if progress.totalBytes > 0 {
            let fraction = min(1, max(0, progress.fraction))
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .tint(SteadColors.blue)
            HStack(spacing: 6) {
                Text(loc("%@ из %@", SteadFormat.bytes(progress.downloadedBytes), SteadFormat.bytes(progress.totalBytes)))
                Spacer(minLength: 0)
                Text("\(Int((fraction * 100).rounded()))%")
            }
            .font(SteadFont.small)
            .foregroundStyle(SteadColors.label2)
        }
    }

    // MARK: Каталог Docker Hub

    private var catalogSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !showInstalled && !isSearchMode {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(controller.catalogCategories.filter(categoryAllowed)) { category in
                            Button {
                                selectCategory(category.id)
                            } label: {
                                Text(category.title)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(categoryID == category.id ? SteadColors.label : SteadColors.label2)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 8)
                                    .background(
                                        categoryID == category.id ? Color.white.opacity(0.14) : SteadColors.bg2,
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .padding(.top, 16)
            }

            let hub = displayedHub
            let installedOnly = showInstalled
            let downloaded = installedOnly ? installedMatches : (needle.isEmpty ? [] : installedFallback)
            let showDownloaded = !downloaded.isEmpty && (installedOnly || !needle.isEmpty)
            let loading = installedOnly ? false : (controller.catalogLoading || isSearchingHub)

            if installedOnly && downloaded.isEmpty {
                Text(needle.isEmpty ? loc("Нет установленных образов") : loc("Среди установленных ничего не найдено"))
                    .font(SteadFont.sub)
                    .foregroundStyle(SteadColors.label2)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 26)
            } else if !installedOnly, hub.isEmpty && !loading, !needle.isEmpty,
                      searchError?.isEmpty == false {
                searchErrorBanner
            } else if !installedOnly, controller.catalogOffline && hub.isEmpty && !showDownloaded && !loading {
                offlineBanner
            } else if !installedOnly, hub.isEmpty && loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(needle.isEmpty
                         ? (isSearchMode ? loc("Загружаю популярные образы…") : loc("Загружаю каталог…"))
                         : loc("Ищу на Docker Hub…"))
                        .font(SteadFont.sub)
                        .foregroundStyle(SteadColors.label2)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 26)
            } else if !installedOnly, hub.isEmpty && !showDownloaded && needle.isEmpty && !isSearchMode {
                Text("Каталог пуст")
                    .font(SteadFont.sub)
                    .foregroundStyle(SteadColors.label2)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 26)
            } else if !installedOnly, needle.isEmpty == false, hub.isEmpty, !loading,
                      searchError?.isEmpty != false {
                VStack(spacing: 3) {
                    Text(loc("Ничего не найдено"))
                        .font(SteadFont.sub)
                        .foregroundStyle(SteadColors.label2)
                    Text(loc("Попробуйте другое название"))
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label3)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
            }

            if !hub.isEmpty || showsLoadMoreFooter {
                LazyVStack(spacing: 10) {
                    ForEach(hub) { repo in
                        catalogCard(repo)
                    }
                    if showsLoadMoreFooter {
                        loadMoreFooter
                    }
                }
                .padding(.top, 12)
            }

            if showDownloaded {
                if !installedOnly {
                    PlainSectionLabel(text: "Установленные")
                        .padding(.top, 16)
                }
                VStack(spacing: 10) {
                    ForEach(downloaded) { row in
                        installedCard(row)
                    }
                }
                .padding(.top, installedOnly ? 12 : 6)
            }

            if !installedOnly && !needle.isEmpty && hub.isEmpty && downloaded.isEmpty && !loading
                && searchError?.isEmpty != false {
                customImageCard
                    .padding(.top, 12)
            }
        }
    }

    /// Подвал списка Библиотеки: невидимый сентинел для автодогрузки,
    /// индикатор загрузки следующей страницы или ошибка с «Повторить».
    @ViewBuilder
    private var loadMoreFooter: some View {
        if let error = activeMoreError, !error.isEmpty {
            VStack(spacing: 8) {
                Text(loc("Не удалось загрузить ещё"))
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
                    .multilineTextAlignment(.center)
                Button(loc("Повторить")) {
                    triggerLoadMore()
                }
                .buttonStyle(SoftSmallButtonStyle())
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        } else if activeLoadingMore {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(loc("Загружаю ещё…"))
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
    }

    private func loadMoreIfNeeded() {
        guard activeHasMore, !activeLoadingMore else { return }
        guard activeMoreError == nil else { return }
        triggerLoadMore()
    }

    private func triggerLoadMore() {
        guard activeHasMore, !activeLoadingMore else { return }
        if isSearchPaging {
            Task { await controller.loadMoreCatalogSearch() }
        } else if isCategoryPaging, !categoryID.isEmpty {
            let id = categoryID
            Task { await controller.loadMoreCatalog(categoryID: id) }
        }
    }

    /// В поиске нет образа на Docker Hub — всё равно можно создать приложение
    /// из введённого образа (другой реестр, приватный или локальный образ).
    private var customImageCard: some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return Button {
            path.append(.create(image: trimmed, name: ""))
        } label: {
            HStack(spacing: 12) {
                GlyphTile(glyph: .plus, tint: .gray, size: .sm)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Создать из неизвестного образа")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                    Text(trimmed)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(SteadColors.label2)
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                }
                Spacer(minLength: 8)
                Image(systemName: Glyph.chev.systemName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SteadColors.label3)
            }
            .padding(14)
            .steadCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!controller.canLocalOperate || controller.operationBusy)
    }

    /// Поиск не удался (сеть/ответ Hub): не молчим и даём повторить,
    /// чтобы ошибка не выглядела как «ничего не найдено».
    private var searchErrorBanner: some View {
        let error = searchError ?? ""
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 11) {
                Image(systemName: "wifi.slash")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(SteadColors.orange)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(loc("Не удалось выполнить поиск"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                    Text(searchErrorSubtitle(error))
                        .font(.system(size: 13))
                        .foregroundStyle(SteadColors.label2)
                }
                Spacer(minLength: 0)
            }
            Button(loc("Повторить")) {
                Task { await controller.searchCatalog(query: query, refresh: true) }
            }
            .buttonStyle(SoftSmallButtonStyle())
        }
        .padding(14)
        .steadCard()
        .padding(.top, 12)
    }

    private func searchErrorSubtitle(_ error: String) -> String {
        let lower = error.lowercased()
        if lower.contains("429") || lower.contains("too many") {
            return loc("Docker Hub временно ограничил запросы. Попробуйте позже.")
        }
        if lower.contains("timeout") || lower.contains("timed out") || lower.contains("время") {
            return loc("Docker Hub не ответил вовремя. Попробуйте ещё раз.")
        }
        return loc("Проверьте подключение к интернету и попробуйте ещё раз.")
    }

    private var offlineBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 11) {
                Image(systemName: "wifi.slash")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(SteadColors.orange)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Нет подключения к интернету")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                    Text("Каталог образов недоступен. Ваши приложения работают.")
                        .font(.system(size: 13))
                        .foregroundStyle(SteadColors.label2)
                }
                Spacer(minLength: 0)
            }
            Button("Повторить") {
                Task {
                    if !needle.isEmpty, !showInstalled {
                        await controller.searchCatalog(query: query, refresh: true)
                    } else if showInstalled || isSearchMode {
                        await prefetchAllCategories()
                    } else {
                        await controller.loadCatalog(categoryID: categoryID, refresh: true)
                    }
                }
            }
            .buttonStyle(SoftSmallButtonStyle())
        }
        .padding(14)
        .steadCard()
        .padding(.top, 12)
    }

    private func catalogCard(_ repo: CatalogRepository) -> some View {
        let have = installed.contains { ImageNameMatch.same($0.reference, repo.reference) }
        let look = AppCatalog.look(for: repo.reference)
        let title = look?.name ?? repo.reference
        return HStack(spacing: 12) {
            GlyphTile(glyph: AppCatalog.glyph(for: repo.reference), tint: AppCatalog.tint(for: repo.reference), image: repo.reference)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if look?.name != nil {
                    Text(repo.reference)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(SteadColors.label2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                if !repo.shortDescription.isEmpty {
                    Text(repo.shortDescription)
                        .font(.system(size: 13))
                        .foregroundStyle(SteadColors.label2)
                        .lineLimit(2)
                }
                Text(repoMeta(repo, installed: have))
                    .font(SteadFont.small)
                    .foregroundStyle(SteadColors.label3)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("Создать") {
                path.append(.create(image: repo.reference, name: ""))
            }
            .buttonStyle(SoftSmallButtonStyle())
            .disabled(!controller.canLocalOperate || controller.operationBusy)
        }
        .padding(14)
        .steadCard()
        .contentShape(Rectangle())
        .onTapGesture { selectedRepo = repo }
    }

    private func installedCard(_ row: ImageRow) -> some View {
        let look = AppCatalog.look(for: row.reference)
        let title = look?.name ?? row.reference
        return HStack(spacing: 12) {
            Button {
                path.append(.imageDetail(row.reference))
            } label: {
                HStack(spacing: 12) {
                    GlyphTile(glyph: AppCatalog.glyph(for: row.reference), tint: AppCatalog.tint(for: row.reference), image: row.reference)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(SteadColors.label)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text(look?.name != nil
                             ? row.reference
                             : loc("Установлен · %@", SteadFormat.bytes(row.sizeBytes)))
                            .font(look?.name != nil
                                  ? .system(size: 12, design: .monospaced)
                                  : .system(size: 13))
                            .foregroundStyle(SteadColors.label2)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        if look?.name != nil {
                            Text(loc("Установлен · %@", SteadFormat.bytes(row.sizeBytes)))
                                .font(.system(size: 12.5))
                                .foregroundStyle(SteadColors.label2)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button("Создать") {
                path.append(.create(image: row.reference, name: ""))
            }
            .buttonStyle(SoftSmallButtonStyle())
            .disabled(!controller.canLocalOperate || controller.operationBusy)
            .fixedSize()
        }
        .padding(14)
        .steadCard()
    }

    private func repoMeta(_ repo: CatalogRepository, installed: Bool) -> String {
        var parts: [String] = []
        if installed { parts.append(loc("установлен")) }
        if repo.isOfficial { parts.append("official") }
        if repo.pullCount > 0 { parts.append(pulls(repo.pullCount)) }
        if repo.starCount > 0 { parts.append("★ \(repo.starCount)") }
        return parts.joined(separator: " · ")
    }

    private func pulls(_ count: Int64) -> String {
        if count >= 1_000_000_000 { return String(format: "%.1fB pulls", Double(count) / 1_000_000_000) }
        if count >= 1_000_000 { return String(format: "%.1fM pulls", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.1fK pulls", Double(count) / 1_000) }
        return "\(count) pulls"
    }

    private func selectCategory(_ id: String) {
        guard categoryID != id else { return }
        categoryID = id
        Task { await controller.loadCatalog(categoryID: id) }
    }

    // MARK: Каталог Docker Hub
}

/// Подробнее об образе: размер, отпечаток, создание приложения и удаление
/// (макет `s-image`). Платформа всегда одна (arm64), поэтому не показывается.
/// Никакого «Сохранить образ в файл» нет.
struct ImageDetailScreen: View {
    @EnvironmentObject private var controller: EngineController
    let reference: String
    @Binding var path: [AppRoute]
    @State private var confirmDelete = false
    @State private var actionError: String?

    private var row: ImageRow? {
        controller.imageRows.first { ImageNameMatch.same($0.reference, reference) }
    }

    private var inspect: DockerImageInspect? {
        controller.imageInspectDetails[reference]
    }

    /// Отпечаток без повторного префикса: Docker отдаёт `sha256:<hex>`,
    /// показываем 12 hex-символов после одного `sha256:`.
    private func shortDigest(_ raw: String) -> String {
        let body = raw.hasPrefix("sha256:") ? String(raw.dropFirst(7)) : raw
        return String(body.prefix(12))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 14) {
                        GlyphTile(glyph: AppCatalog.glyph(for: reference), tint: AppCatalog.tint(for: reference), size: .lg, image: reference)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(reference)
                                .font(.system(size: 18, weight: .bold, design: .monospaced))
                                .foregroundStyle(SteadColors.label)
                                .lineLimit(2)
                                .minimumScaleFactor(0.7)
                            if let row {
                                Text(loc("Образ · %@", SteadFormat.bytes(row.sizeBytes)))
                                    .font(SteadFont.sub)
                                    .foregroundStyle(SteadColors.label2)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .steadCard()
                .padding(.top, 12)

                PlainSectionLabel(text: "О образе")
                VStack(spacing: 0) {
                    if let row {
                        KeyValueRow(key: "Размер", value: SteadFormat.bytes(row.sizeBytes))
                        ListDivider()
                        if let inspect, !inspect.diffIDs.isEmpty {
                            KeyValueRow(key: "Слоёв", value: "\(inspect.diffIDs.count)")
                            ListDivider()
                        }
                        KeyValueRow(key: "Отпечаток", value: "sha256:\(shortDigest(row.digest))…", mono: true)
                        if !row.inStore {
                            ListDivider()
                            KeyValueRow(key: "На iPhone", value: "нет")
                        }
                    } else {
                        KeyValueRow(key: "Образ", value: "не установлен")
                    }
                }
                .steadCard()

                if let error = controller.imageInspectError, !error.isEmpty, inspect == nil {
                    Text(error)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 8)
                }

                Button("Создать приложение") {
                    path.append(.create(image: reference, name: ""))
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!controller.canLocalOperate || row == nil)
                .padding(.top, 18)

                if let actionError, !actionError.isEmpty {
                    Text(loc(actionError))
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 8)
                }

                if row != nil {
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Text("Удалить образ")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(SteadColors.red)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                    }
                    .disabled(!controller.canLocalOperate || controller.operationBusy)
                    .steadCard()
                    .padding(.top, 10)
                }
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
        .navigationTitle("Образ")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard inspect == nil, controller.canOperate else { return }
            await controller.inspectImage(reference)
        }
        .confirmationDialog("Удалить образ?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) {
                Task {
                    if let error = await controller.removeImage(reference: reference), !error.isEmpty {
                        actionError = error
                    } else if !path.isEmpty {
                        path.removeLast()
                    }
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Приложения, созданные из образа, останутся. Образ можно скачать заново.")
        }
    }
}


// MARK: - Карточка образа во весь экран (описание из каталога Docker Hub)

struct CatalogImageSheet: View {
    let repo: CatalogRepository
    let installed: Bool
    let onCreate: (CatalogRepository) -> Void
    let onOpenHub: (URL) -> Void

    @Environment(\.dismiss) private var dismiss

    private var hubURL: URL? {
        if repo.isOfficial && !repo.name.contains("/") {
            return URL(string: "https://hub.docker.com/_/\(repo.name)")
        }
        return URL(string: "https://hub.docker.com/r/\(repo.fullName)")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top, spacing: 14) {
                        GlyphTile(glyph: AppCatalog.glyph(for: repo.reference), tint: AppCatalog.tint(for: repo.reference), size: .lg, image: repo.reference)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(repo.reference)
                                .font(.system(size: 18, weight: .bold, design: .monospaced))
                                .foregroundStyle(SteadColors.label)
                                .textSelection(.enabled)
                            HStack(spacing: 6) {
                                if repo.isOfficial {
                                    tag("Официальный")
                                }
                                if repo.isAutomated {
                                    tag("Проверенный издатель")
                                }
                                if installed {
                                    tag("Установлен")
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .steadCard()

                    PlainSectionLabel(text: "Описание")
                    Text(repo.shortDescription.isEmpty
                         ? "Описание не указано в каталоге Docker Hub."
                         : repo.shortDescription)
                        .font(SteadFont.body)
                        .foregroundStyle(SteadColors.label)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(16)
                        .steadCard()

                    PlainSectionLabel(text: "Образ")
                    VStack(spacing: 0) {
                        KeyValueRow(key: "Загрузок", value: repo.pullCount > 0 ? pulls(repo.pullCount) : "—")
                        ListDivider()
                        KeyValueRow(key: "Звёзд", value: repo.starCount > 0 ? "\(repo.starCount)" : "—")
                        ListDivider()
                        KeyValueRow(key: "Издатель", value: repo.isOfficial ? "Docker" : (repo.namespace.isEmpty ? "—" : repo.namespace))
                    }
                    .steadCard()

                    Button {
                        onCreate(repo)
                    } label: {
                        Text("Создать приложение")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PrimaryButtonStyle(tint: SteadColors.blue))
                    .padding(.top, 20)

                    if let hubURL {
                        Button {
                            onOpenHub(hubURL)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: Glyph.arrowNE.systemName)
                                    .font(.system(size: 13, weight: .semibold))
                                Text("Открыть на Docker Hub")
                                    .font(.system(size: 15, weight: .semibold))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(SecondaryButtonStyle())
                        .padding(.top, 10)
                    }
                }
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .background(SteadColors.bg)
            .navigationTitle("Образ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
    }

    private func tag(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(SteadColors.label2)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.white.opacity(0.1), in: Capsule())
    }

    private func pulls(_ count: Int64) -> String {
        if count >= 1_000_000_000 { return String(format: "%.1f млрд", Double(count) / 1_000_000_000) }
        if count >= 1_000_000 { return String(format: "%.1f млн", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.1f тыс.", Double(count) / 1_000) }
        return "\(count)"
    }
}
