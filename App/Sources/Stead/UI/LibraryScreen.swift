import SwiftUI
import SteadCore

// Вкладка «Библиотека» (макет 5.5): готовые приложения и установленные образы.
// Скачивание — реальное (движок тянет образ OCI и переносит в containerd),
// создание — через общую форму.

struct LibraryScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var tab: SteadTab
    @State private var path: [AppRoute] = []
    @State private var query = ""
    @State private var installing: Set<String> = []

    private var installed: [ImageRow] {
        controller.imageRows.filter { $0.inStore }
    }

    private var needle: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var catalog: [AppCatalog.CatalogEntry] {
        AppCatalog.catalog.filter { entry in
            guard !needle.isEmpty else { return true }
            return entry.look.name.lowercased().contains(needle)
                || entry.image.lowercased().contains(needle)
                || entry.look.tagline.lowercased().contains(needle)
        }
    }

    private var otherInstalled: [ImageRow] {
        let catalogImages = AppCatalog.catalog.map { $0.image }
        return installed.filter { row in
            guard !catalogImages.contains(where: { ImageNameMatch.same($0, row.reference) }) else { return false }
            guard !needle.isEmpty else { return true }
            return row.reference.lowercased().contains(needle)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 0) {
                    LargeHeader(title: "Библиотека", compact: true)
                    SearchField(placeholder: "Поиск по библиотеке", text: $query)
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
                        .padding(.horizontal, 4)
                        .padding(.top, 10)
                    }

                    SectionLabel(text: "Готовые приложения")
                    if catalog.isEmpty {
                        Text("Ничего не найдено")
                            .font(SteadFont.sub)
                            .foregroundStyle(SteadColors.label2)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    } else {
                        VStack(spacing: 10) {
                            ForEach(catalog) { entry in
                                catalogCard(entry)
                            }
                        }
                    }

                    SectionLabel(text: "Реестры")
                    Button {
                        path.append(.registries)
                    } label: {
                        TiledRow(
                            glyph: .cloud,
                            tint: .blue,
                            title: "Реестры и входы",
                            subtitle: registriesSubtitle,
                            chevron: true
                        ) { EmptyView() }
                    }
                    .buttonStyle(.plain)
                    .steadCard()

                    if !otherInstalled.isEmpty || !installed.isEmpty {
                        SectionLabel(text: "Образы на iPhone", second: true)
                        VStack(spacing: 0) {
                            ForEach(Array(otherInstalled.enumerated()), id: \.element.id) { index, row in
                                if index > 0 { ListDivider() }
                                Button {
                                    path.append(.imageDetail(row.reference))
                                } label: {
                                    TiledRow(
                                        glyph: AppCatalog.glyph(for: row.reference),
                                        tint: AppCatalog.tint(for: row.reference),
                                        title: row.reference,
                                        subtitle: SteadFormat.bytes(row.sizeBytes),
                                        chevron: true
                                    ) { EmptyView() }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .steadCard()
                    }
                }
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.bottom, 110)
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
                case .appIcon:
                    AppIconScreen()
                case .registries:
                    RegistriesScreen(path: $path)
                case .registry(let host):
                    RegistryFormScreen(path: $path, existingDisplayHost: host)
                case .about:
                    AboutScreen()
                }
            }
            .sheet(isPresented: $controller.containerLogsVisible, onDismiss: {
                controller.stopContainerLogs()
            }) {
                ContainerLogsSheet().environmentObject(controller)
            }
        }
    }

    private var operationBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(controller.operationStage.isEmpty ? "Работаю…" : controller.operationStage)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            if let progress = controller.pullProgress, !progress.statusText.isEmpty {
                Text(progress.statusText)
                    .font(SteadFont.small)
                    .foregroundStyle(SteadColors.label2)
                    .lineLimit(2)
            }
        }
        .padding(12)
        .steadCard()
        .padding(.top, 10)
    }

    private var registriesSubtitle: String {
        if let hub = controller.registryAccounts.first(where: { $0.isDockerHub }) {
            let others = controller.registryAccounts.count - 1
            return others > 0 ? "Docker Hub · \(hub.login) и ещё \(others)" : "Docker Hub · \(hub.login)"
        }
        return controller.registryAccounts.isEmpty ? "Docker Hub и свои реестры" : "Своих реестров: \(controller.registryAccounts.count)"
    }

    private func isInstalled(_ entry: AppCatalog.CatalogEntry) -> Bool {
        installed.contains { ImageNameMatch.same($0.reference, entry.image) }
    }

    private func catalogCard(_ entry: AppCatalog.CatalogEntry) -> some View {
        let have = isInstalled(entry)
        let busy = installing.contains(entry.image) && controller.operationBusy
        return HStack(spacing: 12) {
            GlyphTile(glyph: entry.look.glyph, tint: entry.look.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.look.name)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                Text(entry.look.tagline)
                    .font(.system(size: 13))
                    .foregroundStyle(SteadColors.label2)
                    .lineLimit(2)
                Text(sizeLine(entry))
                    .font(SteadFont.small)
                    .foregroundStyle(SteadColors.label3)
            }
            Spacer(minLength: 8)
            if have {
                Button("Создать") {
                    path.append(.create(image: entry.image, name: entry.look.name))
                }
                .buttonStyle(SoftSmallButtonStyle())
                .disabled(!controller.canLocalOperate)
            } else if busy {
                ProgressView().controlSize(.small)
            } else {
                Button("Скачать") {
                    installing.insert(entry.image)
                    controller.downloadImage(reference: entry.image)
                }
                .buttonStyle(SoftSmallButtonStyle())
                .disabled(!controller.canLocalOperate || controller.operationBusy)
            }
        }
        .padding(14)
        .steadCard()
    }

    private func sizeLine(_ entry: AppCatalog.CatalogEntry) -> String {
        if let row = installed.first(where: { ImageNameMatch.same($0.reference, entry.image) }) {
            return SteadFormat.bytes(row.sizeBytes)
        }
        if let size = entry.look.approximateSizeBytes {
            return "≈ \(SteadFormat.bytes(size))"
        }
        return entry.image
    }
}

/// Подробнее об образе: размер, отпечаток, создание приложения и удаление.
struct ImageDetailScreen: View {
    @EnvironmentObject private var controller: EngineController
    let reference: String
    @Binding var path: [AppRoute]
    @State private var confirmDelete = false

    private var row: ImageRow? {
        controller.imageRows.first { ImageNameMatch.same($0.reference, reference) }
    }

    private var look: AppLook? { AppCatalog.look(for: reference) }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 14) {
                        GlyphTile(glyph: look?.glyph ?? .box, tint: look?.tint ?? .indigo, size: .lg)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(look?.name ?? reference)
                                .font(.system(size: 20, weight: .bold))
                                .foregroundStyle(SteadColors.label)
                            Text(reference)
                                .font(SteadFont.mono)
                                .foregroundStyle(SteadColors.label2)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    if let look, !look.tagline.isEmpty {
                        Text(look.tagline)
                            .font(SteadFont.sub)
                            .foregroundStyle(SteadColors.label2)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .steadCard()
                .padding(.top, 12)

                PlainSectionLabel(text: "Образ")
                VStack(spacing: 0) {
                    if let row {
                        KeyValueRow(key: "Размер", value: SteadFormat.bytes(row.sizeBytes))
                        ListDivider()
                        KeyValueRow(key: "Отпечаток", value: "sha256:\(row.digest.prefix(12))…", mono: true)
                        ListDivider()
                        KeyValueRow(key: "На iPhone", value: row.inStore ? "да" : "нет")
                        if row.inDocker {
                            ListDivider()
                            KeyValueRow(key: "В Docker", value: "да")
                        }
                    } else {
                        KeyValueRow(key: "Образ", value: "не установлен")
                    }
                }
                .steadCard()

                Button("Создать приложение") {
                    path.append(.create(image: reference, name: look?.name ?? ""))
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!controller.canLocalOperate || row == nil)
                .padding(.top, 18)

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
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
        .navigationTitle("Образ")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Удалить образ?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) {
                if let row {
                    controller.deleteImageRow(row)
                    if !path.isEmpty { path.removeLast() }
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Приложения, созданные из образа, останутся. Образ можно скачать заново.")
        }
    }
}
