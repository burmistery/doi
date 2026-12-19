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

    private var installed: [ImageRow] {
        controller.imageRows.filter { $0.inStore || $0.inDocker }
    }

    private var needle: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var allCachedRepositories: [CatalogRepository] {
        var seen = Set<String>()
        var result: [CatalogRepository] = []
        for list in controller.catalogRepositories.values {
            for repo in list where seen.insert(repo.reference).inserted {
                result.append(repo)
            }
        }
        return result.sorted { left, right in
            if left.isOfficial != right.isOfficial { return left.isOfficial }
            if left.pullCount != right.pullCount { return left.pullCount > right.pullCount }
            return left.reference < right.reference
        }
    }

    private var hubRepositories: [CatalogRepository] {
        guard !needle.isEmpty else {
            return controller.catalogRepositories[categoryID] ?? []
        }
        // Поиск идёт по всем образам, а не только по открытой категории:
        // кэш Hub + свежие результаты поиска, без дублей.
        var combined = allCachedRepositories
        for repo in controller.catalogSearchResults
        where !combined.contains(where: { ImageNameMatch.same($0.reference, repo.reference) }) {
            combined.append(repo)
        }
        return combined
            .filter {
                $0.reference.lowercased().contains(needle)
                    || $0.shortDescription.lowercased().contains(needle)
            }
            .sorted { left, right in
                if left.isOfficial != right.isOfficial { return left.isOfficial }
                if left.pullCount != right.pullCount { return left.pullCount > right.pullCount }
                return left.reference < right.reference
            }
    }

    /// Скачанные образы, подходящие под поиск (без учёта галки).
    private var installedMatches: [ImageRow] {
        installed.filter {
            needle.isEmpty || $0.reference.lowercased().contains(needle)
        }
    }

    /// Установленные образы, которых нет среди результатов Docker Hub.
    private var installedFallback: [ImageRow] {
        let hub = Set(hubRepositories.map { ImageNameMatch.normalize($0.reference) })
        return installedMatches.filter { !hub.contains(ImageNameMatch.normalize($0.reference)) }
    }

    private var isSearchingHub: Bool {
        !needle.isEmpty && controller.catalogSearchLoading
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 0) {
                    header
                    SearchField(placeholder: "Поиск в библиотеке", text: $query)
                        .padding(.top, 10)
                    Toggle(isOn: $showInstalled) {
                        Text("Показать установленные")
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
                            Text(error)
                                .font(SteadFont.caption)
                                .foregroundStyle(SteadColors.red)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let prompt = controller.registrySignIn {
                                Button(prompt.title) {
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
            .task(id: needle) {
                guard !needle.isEmpty else { return }
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
                await controller.searchCatalog(query: query)
            }
            .task {
                await controller.loadCachedCatalog()
                if categoryID.isEmpty {
                    categoryID = controller.catalogCategories.first?.id ?? ""
                }
                if (controller.catalogRepositories[categoryID] ?? []).isEmpty {
                    await controller.loadCatalog(categoryID: categoryID)
                }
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
                Text("\(SteadFormat.bytes(progress.downloadedBytes)) из \(SteadFormat.bytes(progress.totalBytes))")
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
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(controller.catalogCategories) { category in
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

            let hub = hubRepositories
            let downloaded = installedFallback
            let showDownloaded = !downloaded.isEmpty && (showInstalled || !needle.isEmpty)
            let loading = controller.catalogLoading || isSearchingHub

            if controller.catalogOffline && hub.isEmpty && !loading {
                offlineBanner
            } else if hub.isEmpty && loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(needle.isEmpty ? "Загружаю каталог…" : "Ищу на Docker Hub…")
                        .font(SteadFont.sub)
                        .foregroundStyle(SteadColors.label2)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 26)
            } else if hub.isEmpty && !showDownloaded && needle.isEmpty {
                Text("Каталог пуст")
                    .font(SteadFont.sub)
                    .foregroundStyle(SteadColors.label2)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 26)
            }

            if !hub.isEmpty {
                VStack(spacing: 10) {
                    ForEach(hub) { repo in
                        catalogCard(repo)
                    }
                }
                .padding(.top, 12)
            }

            if showDownloaded {
                PlainSectionLabel(text: "Установленные")
                    .padding(.top, 16)
                VStack(spacing: 10) {
                    ForEach(downloaded) { row in
                        installedCard(row)
                    }
                }
                .padding(.top, 6)
            }

            if !needle.isEmpty && hub.isEmpty && downloaded.isEmpty && !loading {
                customImageCard
                    .padding(.top, 12)
            }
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
                    Text("Создать приложение из образа")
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
                Task { await controller.loadCatalog(categoryID: categoryID, refresh: true) }
            }
            .buttonStyle(SoftSmallButtonStyle())
        }
        .padding(14)
        .steadCard()
        .padding(.top, 12)
    }

    private func catalogCard(_ repo: CatalogRepository) -> some View {
        let have = installed.contains { ImageNameMatch.same($0.reference, repo.reference) }
        return HStack(spacing: 12) {
            GlyphTile(glyph: AppCatalog.glyph(for: repo.reference), tint: AppCatalog.tint(for: repo.reference), image: repo.reference)
            VStack(alignment: .leading, spacing: 3) {
                Text(repo.reference)
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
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
        HStack(spacing: 12) {
            Button {
                path.append(.imageDetail(row.reference))
            } label: {
                HStack(spacing: 12) {
                    GlyphTile(glyph: AppCatalog.glyph(for: row.reference), tint: AppCatalog.tint(for: row.reference), image: row.reference)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.reference)
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .foregroundStyle(SteadColors.label)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text("Установлен · \(SteadFormat.bytes(row.sizeBytes))")
                            .font(.system(size: 13))
                            .foregroundStyle(SteadColors.label2)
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
        if installed { parts.append("установлен") }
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
                                Text("Образ · \(SteadFormat.bytes(row.sizeBytes))")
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
                    Text(actionError)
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
