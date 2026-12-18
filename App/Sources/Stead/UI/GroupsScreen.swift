import SwiftUI
import SteadCore

// Группа приложений (папка, макет 5.11 `s-group`): участники, запуск и
// остановка всей группы, переименование, клон, рецепт и удаление.

struct GroupScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Environment(\.dismiss) private var dismiss
    let groupName: String
    @Binding var path: [AppRoute]

    @State private var showRename = false
    @State private var renameText = ""
    @State private var confirmDelete = false
    @State private var actionError: String?
    @State private var busy = false
    @State private var shareText: String?
    @State private var shareTitle = ""

    private var group: LocalGroup? {
        controller.containerGroups.first { $0.name == groupName }
    }

    private var members: [AppItem] {
        controller.containerRows.compactMap { row in
            guard let localID = row.localID,
                  let local = controller.localContainers.first(where: { $0.id == localID }),
                  local.groupID == groupName else { return nil }
            return AppItem(row: row, local: local)
        }
    }

    private var runningCount: Int {
        members.filter { $0.isRunning }.count
    }

    private var subtitle: String {
        let count = members.count
        let noun: String
        if count % 10 == 1 && count % 100 != 11 { noun = "приложение" }
        else if (2...4).contains(count % 10) && !(12...14).contains(count % 100) { noun = "приложения" }
        else { noun = "приложений" }
        if count == 0 { return "0 приложений" }
        if runningCount == count { return "\(count) \(noun) · работают" }
        if runningCount == 0 { return "\(count) \(noun) · остановлены" }
        return "\(count) \(noun) · работают \(runningCount)"
    }

    private var candidates: [AppItem] {
        controller.containerRows.compactMap { row in
            guard let localID = row.localID,
                  let local = controller.localContainers.first(where: { $0.id == localID }),
                  local.groupID != groupName else { return nil }
            return AppItem(row: row, local: local)
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                headerCard
                if let actionError, !actionError.isEmpty {
                    errorBanner(actionError)
                }
                if members.isEmpty {
                    InfoNote(text: "В группе пока нет приложений. Добавьте их кнопкой ниже.")
                        .padding(.top, 12)
                } else {
                    PlainSectionLabel(text: "Приложения")
                    VStack(spacing: 0) {
                        ForEach(Array(members.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { ListDivider() }
                            memberRow(item)
                        }
                    }
                    .steadCard()
                }

                addMenu
                    .padding(.top, 14)
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
        .navigationTitle(groupName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        renameText = groupName
                        showRename = true
                    } label: {
                        Label("Переименовать", systemImage: Glyph.pencil.systemName)
                    }
                    Button {
                        path.append(.cloneGroup(groupName))
                    } label: {
                        Label("Клонировать", systemImage: "doc.on.doc")
                    }
                    Button {
                        shareRecipe()
                    } label: {
                        Label("Поделиться рецептом", systemImage: Glyph.share.systemName)
                    }
                    Divider()
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Label("Удалить группу", systemImage: Glyph.trash.systemName)
                    }
                } label: {
                    Image(systemName: Glyph.ellipsis.systemName)
                        .font(.system(size: 17, weight: .semibold))
                }
            }
        }
        .alert("Переименовать группу", isPresented: $showRename) {
            TextField("Имя группы", text: $renameText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Сохранить") { rename() }
            Button("Отмена", role: .cancel) {}
        }
        .confirmationDialog("Удалить группу?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) { deleteGroup() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Приложения из группы останутся, но перестанут быть связаны общей сетью.")
        }
        .sheet(item: Binding(
            get: { shareText.map { SharePayload(title: shareTitle, text: $0) } },
            set: { if $0 == nil { shareText = nil } }
        )) { payload in
            QRShareSheet(title: payload.title, text: payload.text)
        }
        .task {
            controller.refreshGroups()
        }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                GlyphTile(glyph: .folder, tint: .pink, size: .lg)
                VStack(alignment: .leading, spacing: 3) {
                    Text(groupName)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(SteadColors.label)
                    Text(subtitle)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                }
                Spacer(minLength: 0)
            }
            Button {
                Task { await toggleGroup() }
            } label: {
                HStack(spacing: 7) {
                    if busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: runningCount == 0 ? Glyph.play.systemName : Glyph.stop.systemName)
                            .font(.system(size: 13, weight: .semibold))
                    }
                    Text(runningCount == 0 ? "Запустить группу" : (runningCount == members.count ? "Остановить группу" : "Запустить остальные"))
                        .font(.system(size: 15, weight: .semibold))
                }
            }
            .buttonStyle(PrimaryButtonStyle(tint: runningCount == 0 ? SteadColors.green : SteadColors.red))
            .disabled(busy || members.isEmpty || !controller.canLocalOperate)
        }
        .padding(16)
        .steadCard()
        .padding(.top, 12)
    }

    private func memberRow(_ item: AppItem) -> some View {
        Button {
            path.append(.detail(item.id))
        } label: {
            HStack(spacing: 12) {
                GlyphTile(glyph: item.glyph, tint: item.tint, size: .sm)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.displayName)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(SteadColors.label)
                        .lineLimit(1)
                    Text(memberLine(item))
                        .font(.system(size: 12.5))
                        .foregroundStyle(SteadColors.label2)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                StatusDot(state: item.isRunning ? .ok : (item.hasError ? .error : .off), size: 8)
                Menu {
                    Button {
                        if item.isRunning { controller.stopContainer(item.row) } else { controller.startContainer(item.row) }
                    } label: {
                        Label(item.isRunning ? "Остановить" : "Запустить",
                              systemImage: item.isRunning ? Glyph.stop.systemName : Glyph.play.systemName)
                    }
                    Button(role: .destructive) {
                        Task { await removeFromGroup(item) }
                    } label: {
                        Label("Убрать из группы", systemImage: "folder.badge.minus")
                    }
                } label: {
                    Image(systemName: Glyph.ellipsis.systemName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.label2)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func memberLine(_ item: AppItem) -> String {
        if let port = item.hostPorts.first { return "\(item.image) · порт \(port)" }
        return item.image
    }

    private var addMenu: some View {
        Menu {
            if candidates.isEmpty {
                Text("Все приложения уже в группе")
            } else {
                ForEach(candidates) { item in
                    Button(item.displayName) {
                        Task { await addToGroup(item) }
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 15, weight: .semibold))
                Text("Добавить приложение")
                    .font(.system(size: 15, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
        }
        .buttonStyle(SecondaryButtonStyle())
        .disabled(candidates.isEmpty || !controller.canLocalOperate)
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text)
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.red)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button("Скрыть") { actionError = nil }
                .font(SteadFont.caption)
        }
        .padding(12)
        .steadCard()
        .padding(.top, 10)
    }

    private func toggleGroup() async {
        busy = true
        actionError = nil
        let target = group ?? LocalGroup(name: groupName)
        let error: String?
        if runningCount == 0 {
            error = await controller.startGroup(target)
        } else {
            error = await controller.stopGroup(target)
        }
        if let error, !error.isEmpty { actionError = error }
        busy = false
    }

    private func addToGroup(_ item: AppItem) async {
        actionError = nil
        if let error = await controller.setContainerGroup(item.row, to: groupName), !error.isEmpty {
            actionError = error
        }
    }

    private func removeFromGroup(_ item: AppItem) async {
        actionError = nil
        if let error = await controller.setContainerGroup(item.row, to: nil), !error.isEmpty {
            actionError = error
        }
    }

    private func rename() {
        let newName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard newName != groupName else { return }
        Task {
            actionError = nil
            if let error = await controller.renameGroup(name: groupName, to: newName), !error.isEmpty {
                actionError = error
            } else {
                dismiss()
            }
        }
    }

    private func deleteGroup() {
        Task {
            actionError = nil
            if let error = await controller.deleteGroup(name: groupName), !error.isEmpty {
                actionError = error
            } else {
                dismiss()
            }
        }
    }

    private func shareRecipe() {
        let current = group ?? LocalGroup(name: groupName)
        guard let text = controller.exportRecipe(for: current), !text.isEmpty else {
            actionError = controller.recipeError ?? "Не удалось собрать рецепт группы"
            return
        }
        shareTitle = groupName
        shareText = text
    }
}

struct SharePayload: Identifiable {
    let title: String
    let text: String
    var id: String { title + text }
}

// MARK: - Плитка группы на главном экране (папка макета 5.11)

struct GroupBlockView: View {
    let group: LocalGroup
    let members: [AppItem]
    let onOpen: () -> Void

    private var runningCount: Int { members.filter { $0.isRunning }.count }

    private var summary: String {
        guard !members.isEmpty else { return "0 приложений" }
        return "\(members.count) · работают \(runningCount)"
    }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    GlyphTile(glyph: .folder, tint: .pink, size: .sm)
                    Spacer(minLength: 0)
                    if members.isEmpty {
                        StatusDot(state: .off, size: 9)
                    } else if runningCount == members.count {
                        StatusDot(state: .ok, size: 9)
                    } else if runningCount > 0 {
                        StatusDot(state: .busy, size: 9)
                    } else {
                        StatusDot(state: .off, size: 9)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                        .lineLimit(1)
                    Text(summary)
                        .font(.system(size: 12))
                        .foregroundStyle(SteadColors.label2)
                        .lineLimit(1)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .steadCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Клон группы (макет `s-clonegroup`)

struct CloneGroupScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Environment(\.dismiss) private var dismiss
    let groupName: String
    @Binding var path: [AppRoute]

    @State private var newName = ""
    @State private var busy = false
    @State private var errorText: String?

    private var members: [AppItem] {
        controller.containerRows.compactMap { row in
            guard let localID = row.localID,
                  let local = controller.localContainers.first(where: { $0.id == localID }),
                  local.groupID == groupName else { return nil }
            return AppItem(row: row, local: local)
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 14) {
                        GlyphTile(glyph: .folder, tint: .pink, size: .lg)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(groupName)
                                .font(.system(size: 19, weight: .bold))
                                .foregroundStyle(SteadColors.label)
                            Text("\(members.count) приложений · будут созданы заново с новыми именами")
                                .font(SteadFont.caption)
                                .foregroundStyle(SteadColors.label2)
                        }
                        Spacer(minLength: 0)
                    }
                    if !members.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(members) { item in
                                Text("· \(item.displayName) → \(item.row.displayName)-\(newName.isEmpty ? "копия" : newName)")
                                    .font(SteadFont.small)
                                    .foregroundStyle(SteadColors.label2)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .steadCard()
                .padding(.top, 12)

                PlainSectionLabel(text: "Имя копии")
                TextField("Например, monitoring", text: $newName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()

                if let errorText, !errorText.isEmpty {
                    Text(errorText)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 12)
                }

                Button {
                    clone()
                } label: {
                    HStack(spacing: 8) {
                        if busy { ProgressView().controlSize(.small) }
                        Text("Создать копию группы")
                    }
                }
                .buttonStyle(PrimaryButtonStyle(tint: submitEnabled ? SteadColors.blue : SteadColors.bg4))
                .disabled(!submitEnabled)
                .padding(.top, 18)
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
        .navigationTitle("Копия группы")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var submitEnabled: Bool {
        busy == false && controller.canLocalOperate && !newName.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func clone() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        busy = true
        errorText = nil
        Task {
            let error = await controller.cloneGroup(name: groupName, to: name)
            busy = false
            if let error, !error.isEmpty {
                errorText = error
            } else {
                path.removeLast()
            }
        }
    }
}

// MARK: - Клон приложения (макет `s-clone`)

struct CloneContainerScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Environment(\.dismiss) private var dismiss
    let itemID: String
    @Binding var path: [AppRoute]

    @State private var newName = ""
    @State private var errorText: String?
    @State private var loaded = false

    private var item: AppItem? {
        guard let row = controller.containerRows.first(where: { $0.id == itemID }) else { return nil }
        let local = row.localID.flatMap { id in controller.localContainers.first { $0.id == id } }
        return AppItem(row: row, local: local)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if let item {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 14) {
                            GlyphTile(glyph: item.glyph, tint: item.tint, size: .lg)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.displayName)
                                    .font(.system(size: 19, weight: .bold))
                                    .foregroundStyle(SteadColors.label)
                                Text(item.image)
                                    .font(SteadFont.mono)
                                    .foregroundStyle(SteadColors.label2)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .steadCard()
                    .padding(.top, 12)

                    PlainSectionLabel(text: "Имя копии")
                    TextField("Оставьте пустым — придумаю сам", text: $newName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .steadField()

                    if let errorText, !errorText.isEmpty {
                        Text(errorText)
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 12)
                    }

                    Button("Создать копию") {
                        clone(item)
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!controller.canLocalOperate || item.local == nil)
                    .padding(.top, 18)
                } else {
                    Text("Приложение не найдено")
                        .font(SteadFont.sub)
                        .foregroundStyle(SteadColors.label2)
                        .padding(.top, 40)
                }
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
        .navigationTitle("Копия приложения")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func clone(_ item: AppItem) {
        errorText = nil
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let error = controller.cloneContainer(item.row, newName: trimmed) {
            errorText = error
            return
        }
        if let error = controller.operationError, !error.isEmpty {
            errorText = error
            return
        }
        path.removeLast()
    }
}
