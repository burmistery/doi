import SwiftUI
import UIKit
import SteadCore

// Обзор приложения (макет 5.4): имя, состояние, адрес, действия, «Как запущено»
// и удаление. Все кнопки опираются на реальные операции движка.

struct AppDetailScreen: View {
    @EnvironmentObject private var controller: EngineController
    let itemID: String
    @Binding var path: [AppRoute]

    @State private var browser: BrowserTarget?
    @State private var confirmDelete = false
    @State private var showQR = false
    @State private var toast: String?

    private var item: AppItem? {
        guard let row = controller.containerRows.first(where: { $0.id == itemID }) else { return nil }
        let local = row.localID.flatMap { id in controller.localContainers.first { $0.id == id } }
        return AppItem(row: row, local: local)
    }

    var body: some View {
        if let item {
            content(item)
        } else {
            Text("Приложение не найдено")
                .font(SteadFont.sub)
                .foregroundStyle(SteadColors.label2)
        }
    }

    @ViewBuilder
    private func content(_ item: AppItem) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                heroCard(item)
                if item.isRunning || item.hasError {
                    statusBanner(item)
                }
                howItRuns(item)
                if let error = controller.operationError, !error.isEmpty {
                    errorBanner(error)
                }
                dangerZone(item)
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
        .navigationTitle(item.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $browser) { target in
            SafariSheet(url: target.url).ignoresSafeArea()
        }
        .sheet(isPresented: $showQR) {
            QRShareSheet(title: item.displayName, text: recipe, containerRow: item.row)
        }
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.82), in: Capsule())
                    .padding(.bottom, 26)
                    .transition(.opacity)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if let url = item.browserURL(lanAddress: DeviceNetwork.lanAddress()) {
                        Button {
                            browser = BrowserTarget(url: url)
                        } label: {
                            Label("Открыть в браузере", systemImage: Glyph.arrowNE.systemName)
                        }
                    }
                    Button {
                        Haptics.tap()
                        if item.isRunning {
                            controller.stopContainer(item.row)
                        } else {
                            controller.startContainer(item.row)
                        }
                    } label: {
                        Label(item.isRunning ? "Остановить" : "Запустить",
                              systemImage: item.isRunning ? Glyph.stop.systemName : Glyph.play.systemName)
                    }
                    .disabled(item.isRunning ? !controller.canStopContainer(item.row) : !controller.canStartContainer(item.row))
                    Button {
                        if let local = item.local {
                            path.append(.edit(local.id))
                        } else {
                            Task { @MainActor in
                                if let id = await controller.adoptDockerContainer(item.row) {
                                    path.append(.edit(id))
                                } else if let error = controller.operationError {
                                    showToast(error)
                                }
                            }
                        }
                    } label: {
                        Label("Настройки контейнера", systemImage: Glyph.pencil.systemName)
                    }
                    .disabled(!controller.canLocalOperate)
                    Button {
                        path.append(.terminal(item.id))
                    } label: {
                        Label("Открыть терминал", systemImage: Glyph.term.systemName)
                    }
                    .disabled(!item.isRunning)
                    Button {
                        path.append(.cloneItem(item.id))
                    } label: {
                        Label("Клонировать", systemImage: "doc.on.doc")
                    }
                    .disabled(!controller.canLocalOperate || item.local == nil)
                    Menu {
                        Button {
                            UIPasteboard.general.string = recipe
                            showToast("Рецепт скопирован")
                        } label: {
                            Label("Скопировать текст", systemImage: "doc.on.doc")
                        }
                        Button {
                            showQR = true
                        } label: {
                            Label("Показать QR-код", systemImage: Glyph.qr.systemName)
                        }
                        ShareLink(item: recipe) {
                            Label("Отправить текст…", systemImage: Glyph.share.systemName)
                        }
                    } label: {
                        Label("Поделиться", systemImage: Glyph.share.systemName)
                    }
                    Divider()
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Label("Удалить", systemImage: Glyph.trash.systemName)
                    }
                    .disabled(!controller.canLocalOperate || item.local == nil)
                } label: {
                    Image(systemName: Glyph.ellipsis.systemName)
                        .font(.system(size: 17, weight: .semibold))
                }
            }
        }
        .sheet(isPresented: $controller.containerLogsVisible, onDismiss: {
            controller.stopContainerLogs()
        }) {
            ContainerLogsSheet().environmentObject(controller)
        }
        .confirmationDialog("Удалить приложение?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) {
                controller.deleteContainerRow(item.row)
                if !path.isEmpty { path.removeLast() }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Приложение будет остановлено и удалено. Образ и данные в томах останутся.")
        }
    }

    private func heroCard(_ item: AppItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                GlyphTile(glyph: item.glyph, tint: item.tint, size: .lg, image: item.image)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.displayName)
                        .font(.system(size: 21, weight: .bold))
                        .foregroundStyle(SteadColors.label)
                    HStack(spacing: 7) {
                        StatusDot(
                            state: item.isRunning ? .ok
                                : (controller.isStartingContainer(item.row) ? .busy
                                    : (item.hasError ? .error : .off)),
                            size: 8
                        )
                        Text(controller.isStartingContainer(item.row) && !item.isRunning
                             ? "Запускается…" : item.statusText)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(
                                item.isRunning ? SteadColors.green
                                    : (controller.isStartingContainer(item.row) ? SteadColors.orange
                                        : (item.hasError ? SteadColors.red : SteadColors.label2))
                            )
                    }
                    if let look = AppCatalog.look(for: item.image), !look.tagline.isEmpty {
                        Text(look.tagline)
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                            .padding(.top, 2)
                    }
                    if let url = addressText(item) {
                        Text(url)
                            .font(SteadFont.mono)
                            .foregroundStyle(SteadColors.blue)
                            .padding(.top, 4)
                    }
                }
                Spacer(minLength: 0)
            }

            if item.webPort != nil, item.isRunning {
                Button {
                    if let url = item.browserURL(lanAddress: DeviceNetwork.lanAddress()) {
                        browser = BrowserTarget(url: url)
                    }
                } label: {
                    Label("Открыть в браузере", systemImage: Glyph.arrowNE.systemName)
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.top, 16)
            }

            HStack(spacing: 8) {
                Button {
                    Haptics.tap()
                    if item.isRunning {
                        controller.stopContainer(item.row)
                    } else {
                        controller.startContainer(item.row)
                    }
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: item.isRunning ? Glyph.stop.systemName : Glyph.play.systemName)
                            .font(.system(size: 17, weight: .semibold))
                        Text(item.isRunning ? "Остановить" : "Запустить")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(item.isRunning ? !controller.canStopContainer(item.row) : !controller.canStartContainer(item.row))

                Button {
                    Haptics.tap()
                    if let local = item.local {
                        path.append(.edit(local.id))
                    } else {
                        Task { @MainActor in
                            if let id = await controller.adoptDockerContainer(item.row) {
                                path.append(.edit(id))
                            } else if let error = controller.operationError {
                                showToast(error)
                            }
                        }
                    }
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: Glyph.pencil.systemName)
                            .font(.system(size: 17, weight: .semibold))
                        Text("Изменить")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(!controller.canLocalOperate)

                Menu {
                    Button {
                        UIPasteboard.general.string = recipe
                        showToast("Рецепт скопирован")
                    } label: {
                        Label("Скопировать текст", systemImage: "doc.on.doc")
                    }
                    Button {
                        showQR = true
                    } label: {
                        Label("Показать QR-код", systemImage: Glyph.qr.systemName)
                    }
                    ShareLink(item: recipe) {
                        Label("Отправить текст…", systemImage: Glyph.share.systemName)
                    }
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: Glyph.share.systemName)
                            .font(.system(size: 17, weight: .semibold))
                        Text("Поделиться")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                }
                .buttonStyle(SecondaryButtonStyle())
            }
            .padding(.top, 12)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .steadCard()
        .padding(.top, 12)
    }

    private func addressText(_ item: AppItem) -> String? {
        guard let port = item.hostPorts.first else { return nil }
        let host: String
        if let local = item.local, !local.lanAccess {
            host = "localhost"
        } else {
            host = DeviceNetwork.lanAddress() ?? "localhost"
        }
        return "http://\(host):\(port)"
    }

    @ViewBuilder
    private func statusBanner(_ item: AppItem) -> some View {
        if item.hasError {
            let errorText = item.local?.error ?? item.row.error ?? "Приложение завершилось с ошибкой"
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: Glyph.warn.systemName)
                    .foregroundStyle(SteadColors.red)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Не запустилось")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                    Text(errorText)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .steadCard()
            .padding(.top, 10)
        }
    }

    private var recipe: String {
        if let item { return RecipeText.make(for: item) }
        return ""
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.15)) { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation(.easeInOut(duration: 0.25)) { toast = nil }
        }
    }

    private func howItRuns(_ item: AppItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            PlainSectionLabel(text: "Открыть")
            VStack(spacing: 0) {
                Button {
                    controller.showContainerLogs(item.row)
                } label: {
                    TiledRow(glyph: .doc, tint: .gray, title: "Журнал", subtitle: "", chevron: true) { EmptyView() }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!controller.canLocalOperate)
                ListDivider()
                Button {
                    path.append(.terminal(item.id))
                } label: {
                    TiledRow(glyph: .term, tint: .dark, title: "Терминал", subtitle: "", chevron: true) { EmptyView() }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!item.isRunning || item.row.dockerID == nil)
                if let local = item.local, !local.mounts.isEmpty {
                    ForEach(local.mounts, id: \.self) { mount in
                        ListDivider()
                        Button {
                            path.append(.volumeFiles(volume: mount.volumeName, path: "/"))
                        } label: {
                            TiledRow(
                                glyph: .folder,
                                tint: .orange,
                                title: "Файлы \(mount.volumeName)",
                                subtitle: mount.containerPath,
                                chevron: true
                            ) { EmptyView() }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .steadCard()

            PlainSectionLabel(text: "Как запущено")
            VStack(spacing: 0) {
                KeyValueRow(key: "Образ", value: item.image, mono: true)
                if let local = item.local {
                    if let mapping = local.ports.first(where: { $0.hostPort != nil }) {
                        ListDivider()
                        KeyValueRow(
                            key: "Порт",
                            value: "\(mapping.hostPort ?? 0) → \(mapping.containerPort)"
                        )
                    }
                    ListDivider()
                    Button {
                        controller.setContainerLanAccess(item.row, enabled: !local.lanAccess)
                    } label: {
                        KeyValueRow(
                            key: "Доступ",
                            value: local.lanAccess ? "всем в локальной сети" : "только с этого iPhone",
                            chevron: true
                        )
                    }
                    .buttonStyle(.plain)
                    ListDivider()
                    groupRow(item, local: local)
                    ListDivider()
                    HStack {
                        Text("Запускать вместе с ядром")
                            .font(SteadFont.body)
                            .foregroundStyle(SteadColors.label2)
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { local.autoStart },
                            set: { controller.setContainerAutoStart(item.row, enabled: $0) }
                        ))
                        .labelsHidden()
                        .tint(SteadColors.green)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(minHeight: 46)
                    if !local.mounts.isEmpty {
                        ForEach(local.mounts, id: \.self) { mount in
                            ListDivider()
                            KeyValueRow(
                                key: "Данные",
                                value: "\(mount.volumeName) → \(mount.containerPath)\(mount.readOnly ? " (чтение)" : "")"
                            )
                        }
                    }
                }
            }
            .steadCard()
        }
    }

    @ViewBuilder
    private func groupRow(_ item: AppItem, local: LocalContainer) -> some View {
        let current = local.groupID
        if controller.containerGroups.isEmpty {
            KeyValueRow(key: "Группа", value: "нет групп")
        } else {
            Menu {
                Button {
                    Task { await applyGroup(item, to: nil) }
                } label: {
                    if current == nil {
                        Label("Без группы", systemImage: Glyph.check.systemName)
                    } else {
                        Text("Без группы")
                    }
                }
                ForEach(controller.containerGroups) { group in
                    Button {
                        Task { await applyGroup(item, to: group.name) }
                    } label: {
                        if current == group.name {
                            Label(group.name, systemImage: Glyph.check.systemName)
                        } else {
                            Text(group.name)
                        }
                    }
                }
            } label: {
                KeyValueRow(key: "Группа", value: current ?? "не выбрана", chevron: true)
            }
            .disabled(!controller.canLocalOperate)
        }
    }

    private func applyGroup(_ item: AppItem, to group: String?) async {
        if let error = await controller.setContainerGroup(item.row, to: group), !error.isEmpty {
            showToast(error)
        }
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text)
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.red)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button("Скрыть") { controller.clearOperationError() }
                .font(SteadFont.caption)
        }
        .padding(12)
        .steadCard()
        .padding(.top, 10)
    }

    private func dangerZone(_ item: AppItem) -> some View {
        VStack(spacing: 0) {
            let hasVolumes = !(item.local?.mounts.isEmpty ?? true)
            Button(role: .destructive) {
                confirmDelete = true
            } label: {
                Text("Удалить приложение")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SteadColors.red)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
            }
            .disabled(!controller.canLocalOperate || item.local == nil)
            if hasVolumes {
                Text("Данные сохранятся")
                    .font(SteadFont.small)
                    .foregroundStyle(SteadColors.label2)
                    .padding(.bottom, 10)
            }
        }
        .steadCard()
        .padding(.top, 18)
    }
}
