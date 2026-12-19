import SwiftUI
import SteadCore
import DockerAPIKit

// Тома Docker (макет `s-volumes`), файлы тома (`s-volfiles`) и редактор
// текстового файла (`s-voledit`). Все операции идут через EngineController.

struct VolumesScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var path: [AppRoute]
    var rootTitle: String = "Тома"
    var showDeviceFree: Bool = false

    @State private var showCreate = false
    @State private var newName = ""
    @State private var actionError: String?
    @State private var pendingDelete: DockerVolume?

    private var volumes: [DockerVolume] {
        controller.volumes.sorted { lhs, rhs in
            lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if showDeviceFree {
                    HStack {
                        Text(deviceFreeCaption)
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                        Spacer()
                    }
                    .padding(.top, 4)
                }
                if controller.volumesLoading && volumes.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Читаю тома…")
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                        Spacer()
                    }
                    .padding(.top, 20)
                } else if let error = controller.volumesError, volumes.isEmpty {
                    InfoNote(text: error)
                        .padding(.top, 12)
                } else if volumes.isEmpty {
                    InfoNote(text: "Томов пока нет. Том появится, когда приложение подключит папку для данных.")
                        .padding(.top, 12)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(volumes.enumerated()), id: \.element.id) { index, volume in
                            if index > 0 { ListDivider() }
                            Button {
                                path.append(.volumeFiles(volume: volume.name, path: "/"))
                            } label: {
                                TiledRow(
                                    glyph: .db,
                                    tint: .orange,
                                    title: volume.name,
                                    subtitle: volumeSubtitle(volume),
                                    chevron: true
                                ) {
                                    Menu {
                                        Button {
                                            path.append(.volumeFiles(volume: volume.name, path: "/"))
                                        } label: {
                                            Label("Открыть файлы", systemImage: Glyph.folder.systemName)
                                        }
                                        Button(role: .destructive) {
                                            pendingDelete = volume
                                        } label: {
                                            Label("Удалить том", systemImage: Glyph.trash.systemName)
                                        }
                                    } label: {
                                        Image(systemName: Glyph.ellipsis.systemName)
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(SteadColors.label2)
                                            .frame(width: 30, height: 34)
                                            .contentShape(Rectangle())
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .steadCard()
                    .padding(.top, 12)
                }

                if let actionError, !actionError.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Text(loc(actionError))
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.red)
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                        Button("Скрыть") { self.actionError = nil }
                            .font(SteadFont.caption)
                    }
                    .padding(12)
                    .steadCard()
                    .padding(.top, 12)
                }

                Button {
                    newName = ""
                    showCreate = true
                } label: {
                    Label("Новый том", systemImage: "plus")
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!controller.canLocalOperate)
                .padding(.top, 16)
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
            .navigationTitle(loc(rootTitle))
        .navigationBarTitleDisplayMode(.inline)
        .task { await controller.loadVolumes() }
        .refreshable { await controller.loadVolumes() }
        .alert("Новый том", isPresented: $showCreate) {
            TextField("Имя тома", text: $newName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Создать") { createVolume() }
            Button("Отмена", role: .cancel) {}
        }
        .confirmationDialog(
            loc("Удалить том %@?", pendingDelete?.name ?? ""),
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) { deletePending() }
            Button("Отмена", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("Данные в томе будут потеряны. Если том использует запущенное приложение, удаление не пройдёт.")
        }
    }

    private var deviceFreeCaption: String {
        guard let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let capacity = values.volumeAvailableCapacityForImportantUsage, capacity > 0 else {
            return loc("Тома данных ваших приложений")
        }
        return loc("Свободно на iPhone: %@", SteadFormat.bytes(capacity))
    }

    private func volumeSubtitle(_ volume: DockerVolume) -> String {
        var parts: [String] = []
        if volume.sizeBytes > 0 { parts.append(SteadFormat.bytes(volume.sizeBytes)) }
        if volume.refCount > 0 {
            parts.append(loc("используется: %lld", volume.refCount))
        } else {
            parts.append(loc("не используется"))
        }
        return parts.joined(separator: " · ")
    }

    private func createVolume() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            actionError = nil
            if let error = await controller.createVolume(name: name), !error.isEmpty {
                actionError = error
            }
        }
    }

    private func deletePending() {
        guard let volume = pendingDelete else { return }
        pendingDelete = nil
        Task {
            actionError = nil
            if let error = await controller.deleteVolume(name: volume.name), !error.isEmpty {
                actionError = error
            }
        }
    }
}

// MARK: - Файлы тома

struct VolumeFilesScreen: View {
    @EnvironmentObject private var controller: EngineController
    let volume: String
    let path: String
    @Binding var pathStack: [AppRoute]

    @State private var listing: DockerVolumeListing?
    @State private var loading = true
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var showNewFolder = false
    @State private var folderName = ""
    @State private var confirmDeleteFolder = false
    @State private var pendingDeleteEntry: DockerVolumeFileEntry?

    private var entries: [DockerVolumeFileEntry] {
        (listing?.entries ?? []).sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    GlyphTile(glyph: .folder, tint: .orange, size: .sm)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(volume)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(SteadColors.label)
                        Text(path)
                            .font(SteadFont.monoSmall)
                            .foregroundStyle(SteadColors.label2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .steadCard()
                .padding(.top, 12)

                if let actionError, !actionError.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Text(loc(actionError))
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.red)
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                        Button("Скрыть") { self.actionError = nil }
                            .font(SteadFont.caption)
                    }
                    .padding(12)
                    .steadCard()
                    .padding(.top, 10)
                }

                if loading && listing == nil {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Читаю папку…")
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                        Spacer()
                    }
                    .padding(.top, 20)
                } else if let loadError {
                    InfoNote(text: loadError).padding(.top, 12)
                } else if entries.isEmpty {
                    InfoNote(text: "Папка пуста").padding(.top, 12)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            if index > 0 { ListDivider() }
                            entryRow(entry)
                        }
                    }
                    .steadCard()
                    .padding(.top, 12)
                }
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
        .navigationTitle(path == "/" ? volume : (path as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        folderName = ""
                        showNewFolder = true
                    } label: {
                        Label("Новая папка", systemImage: "folder.badge.plus")
                    }
                    if path != "/" {
                        Button(role: .destructive) {
                            confirmDeleteFolder = true
                        } label: {
                            Label("Удалить папку", systemImage: Glyph.trash.systemName)
                        }
                    }
                    Button {
                        Task { await reload() }
                    } label: {
                        Label("Обновить", systemImage: Glyph.refresh.systemName)
                    }
                } label: {
                    Image(systemName: Glyph.ellipsis.systemName)
                        .font(.system(size: 17, weight: .semibold))
                }
            }
        }
        .task(id: volume + path) { await reload() }
        .refreshable { await reload() }
        .alert("Новая папка", isPresented: $showNewFolder) {
            TextField("Имя папки", text: $folderName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Создать") { createFolder() }
            Button("Отмена", role: .cancel) {}
        }
        .confirmationDialog(loc("Удалить папку %@?", path), isPresented: $confirmDeleteFolder, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) { deleteCurrentFolder() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Все файлы внутри будут удалены.")
        }
        .confirmationDialog(
            loc("Удалить %@ «%@»?", pendingDeleteEntry?.isDirectory == true ? loc("папку") : loc("файл"), pendingDeleteEntry?.name ?? ""),
            isPresented: Binding(
                get: { pendingDeleteEntry != nil },
                set: { if !$0 { pendingDeleteEntry = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) {
                if let entry = pendingDeleteEntry {
                    pendingDeleteEntry = nil
                    deleteEntry(entry)
                }
            }
            Button("Отмена", role: .cancel) { pendingDeleteEntry = nil }
        } message: {
            Text(loc(pendingDeleteEntry?.isDirectory == true
                 ? "Папка и все файлы внутри будут удалены без возможности восстановления."
                 : "Файл будет удалён без возможности восстановления."))
        }
    }

    @ViewBuilder
    private func entryRow(_ entry: DockerVolumeFileEntry) -> some View {
        Button {
            if entry.isDirectory {
                pathStack.append(.volumeFiles(volume: volume, path: entry.path))
            } else {
                pathStack.append(.volumeEdit(volume: volume, path: entry.path))
            }
        } label: {
            TiledRow(
                glyph: entry.isDirectory ? .folder : .doc,
                tint: entry.isDirectory ? .orange : .gray,
                title: entry.name,
                subtitle: entrySubtitle(entry),
                chevron: entry.isDirectory
            ) {
                Menu {
                    if !entry.isDirectory {
                        Button {
                            pathStack.append(.volumeEdit(volume: volume, path: entry.path))
                        } label: {
                            Label("Открыть", systemImage: Glyph.doc.systemName)
                        }
                    }
                    Button(role: .destructive) {
                        pendingDeleteEntry = entry
                    } label: {
                        Label("Удалить", systemImage: Glyph.trash.systemName)
                    }
                } label: {
                    Image(systemName: Glyph.ellipsis.systemName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.label2)
                        .frame(width: 30, height: 34)
                        .contentShape(Rectangle())
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func entrySubtitle(_ entry: DockerVolumeFileEntry) -> String {
        if entry.isDirectory { return entry.symlink.map { loc("ссылка → %@", $0) } ?? loc("папка") }
        var parts = [SteadFormat.bytes(entry.sizeBytes)]
        if let link = entry.symlink { parts.append(loc("ссылка → %@", link)) }
        return parts.joined(separator: " · ")
    }

    private func join(_ name: String) -> String {
        path == "/" ? "/\(name)" : "\(path)/\(name)"
    }

    private func reload() async {
        loading = true
        loadError = nil
        do {
            listing = try await controller.listVolumeFiles(volume: volume, path: path)
        } catch {
            loadError = (error as? DockerClientError)?.description ?? error.localizedDescription
        }
        loading = false
    }

    private func createFolder() {
        let name = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/") else {
            actionError = "Укажите имя папки без «/»"
            return
        }
        Task {
            actionError = nil
            do {
                try await controller.createVolumeDirectory(volume: volume, path: join(name))
                await reload()
            } catch {
                actionError = (error as? DockerClientError)?.description ?? error.localizedDescription
            }
        }
    }

    private func deleteEntry(_ entry: DockerVolumeFileEntry) {
        Task {
            actionError = nil
            do {
                try await controller.deleteVolumePath(volume: volume, path: entry.path, recursive: entry.isDirectory)
                await reload()
            } catch {
                actionError = (error as? DockerClientError)?.description ?? error.localizedDescription
            }
        }
    }

    private func deleteCurrentFolder() {
        Task {
            actionError = nil
            do {
                try await controller.deleteVolumePath(volume: volume, path: path, recursive: true)
                if !pathStack.isEmpty { pathStack.removeLast() }
            } catch {
                actionError = (error as? DockerClientError)?.description ?? error.localizedDescription
            }
        }
    }
}

// MARK: - Редактор файла тома

struct VolumeEditorScreen: View {
    @EnvironmentObject private var controller: EngineController
    let volume: String
    let path: String
    @Binding var pathStack: [AppRoute]

    @State private var text = ""
    @State private var original = ""
    @State private var loading = true
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var saving = false
    @State private var savedToast = false

    private var dirty: Bool { text != original }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(path)
                    .font(SteadFont.monoSmall)
                    .foregroundStyle(SteadColors.label2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Text(SteadFormat.bytes(Int64(text.utf8.count)))
                    .font(SteadFont.small)
                    .foregroundStyle(SteadColors.label3)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if loading {
                Spacer()
                ProgressView("Читаю файл…")
                Spacer()
            } else if let loadError {
                Spacer()
                Text(loadError)
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Spacer()
            } else {
                TextEditor(text: $text)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(SteadColors.label)
                    .scrollContentBackground(.hidden)
                    .background(Color(hex: 0x0c0c10))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }

            if let saveError, !saveError.isEmpty {
                Text(saveError)
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            }
        }
        .background(SteadColors.bg)
        .navigationTitle((path as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await save() }
                } label: {
                    if saving { ProgressView().controlSize(.small) } else { Text("Сохранить") }
                }
                .disabled(!dirty || saving || loading || loadError != nil)
            }
        }
        .overlay(alignment: .bottom) {
            if savedToast { ToastView(text: "Сохранено") }
        }
        .task { await load() }
    }

    private func load() async {
        loading = true
        loadError = nil
        do {
            let data = try await controller.readVolumeFile(volume: volume, path: path)
            guard let decoded = String(data: data, encoding: .utf8) else {
                loadError = "Файл не текстовый — открыть в редакторе нельзя"
                loading = false
                return
            }
            text = decoded
            original = decoded
        } catch {
            loadError = (error as? DockerClientError)?.description ?? error.localizedDescription
        }
        loading = false
    }

    private func save() async {
        saving = true
        saveError = nil
        do {
            _ = try await controller.writeVolumeFile(volume: volume, path: path, data: Data(text.utf8))
            original = text
            savedToast = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { savedToast = false }
        } catch {
            saveError = (error as? DockerClientError)?.description ?? error.localizedDescription
        }
        saving = false
    }
}
