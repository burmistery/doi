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
            .padding(.bottom, 128)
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
                GlyphTile(glyph: item.glyph, tint: item.tint, size: .sm, image: item.image)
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

// MARK: - Плитка группы на главном экране (папка макета `s-apps`)

/// Блок группы в сетке приложений: квадрат 1:1, папка из четырёх мини-плиток
/// (до трёх приложений + счётчик), точка состояния, снизу питание группы и
/// неактивный прочерк, подпись под блоком.
struct GroupBlockView: View {
    let group: LocalGroup
    let members: [AppItem]
    let onOpen: () -> Void
    let onToggle: () -> Void
    var isDropTarget = false

    @EnvironmentObject private var controller: EngineController

    private var runningCount: Int { members.filter { $0.isRunning }.count }
    private var anyRunning: Bool { runningCount > 0 }
    private var allRunning: Bool { !members.isEmpty && runningCount == members.count }

    private var dotState: StatusDot.State {
        if allRunning { return .ok }
        if anyRunning { return .busy }
        return .off
    }

    private var canToggle: Bool {
        !members.isEmpty && controller.canLocalOperate && !controller.busy && !controller.dockerSyncing
    }

    var body: some View {
        GeometryReader { geo in
            let s = geo.size.width
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    Button(action: onOpen) {
                        Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button(action: onOpen) {
                        folderIcon(s)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(group.name)
                    Button(action: onOpen) {
                        StatusDot(state: dotState, size: 11)
                    }
                    .buttonStyle(.plain)
                    .position(x: s * 0.86, y: s * 0.145 + 5.5)
                }
                .frame(width: s, height: s * 0.6)

                HStack(spacing: 0) {
                    Button(action: onToggle) {
                        ZStack {
                            Rectangle().fill(Color.black.opacity(canToggle ? 0.5 : 0.42))
                            Image(systemName: anyRunning ? Glyph.stop.systemName : Glyph.play.systemName)
                                .font(.system(size: s * 0.4 * 0.42, weight: .bold))
                                .foregroundStyle(canToggle ? Color.white : Color.white.opacity(0.25))
                        }
                        .overlay(alignment: .top) {
                            Rectangle().fill(Color.white.opacity(0.16)).frame(height: 0.5)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canToggle)
                    .accessibilityLabel(anyRunning ? "Остановить группу" : "Запустить группу")

                    ZStack {
                        Rectangle().fill(Color.black.opacity(0.42))
                        Image(systemName: Glyph.dash.systemName)
                            .font(.system(size: s * 0.4 * 0.5, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.25))
                    }
                    .overlay(alignment: .top) {
                        Rectangle().fill(Color.white.opacity(0.16)).frame(height: 0.5)
                    }
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(Color.white.opacity(0.14))
                            .frame(width: 0.5)
                            .padding(.vertical, s * 0.4 * 0.2)
                    }
                }
                .frame(width: s, height: s * 0.4)
            }
            .frame(width: s, height: s)
        }
        .aspectRatio(1, contentMode: .fit)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.white.opacity(0.05))
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: 0xFF375F).opacity(0.26), Color(hex: 0xBF5AF2).opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(isDropTarget ? SteadColors.blue : Color(hex: 0xFF375F).opacity(0.5), lineWidth: isDropTarget ? 2 : 1)
        )
        .scaleEffect(isDropTarget ? 1.04 : 1)
        .animation(.easeOut(duration: 0.15), value: isDropTarget)
    }

    /// Папка: сетка 2×2 из мини-плиток участников и счётчика.
    private func folderIcon(_ s: CGFloat) -> some View {
        let side = s * 0.6
        let gap: CGFloat = 5
        let cell = (side - gap * 3) / 2
        let icons = Array(members.prefix(3))
        return ZStack {
            LazyVGrid(
                columns: [
                    GridItem(.fixed(cell), spacing: gap),
                    GridItem(.fixed(cell), spacing: gap)
                ],
                spacing: gap
            ) {
                ForEach(Array(icons.enumerated()), id: \.offset) { _, member in
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(member.tint.gradient)
                        .frame(width: cell, height: cell)
                        .overlay(
                            Image(systemName: member.glyph.systemName)
                                .font(.system(size: cell * 0.5, weight: .semibold))
                                .foregroundStyle(.white)
                        )
                }
                if icons.count < 3 {
                    ForEach(icons.count..<3, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                            .frame(width: cell, height: cell)
                    }
                }
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(white: 0.08).opacity(0.82))
                    .frame(width: cell, height: cell)
                    .overlay(
                        Text("\(members.count)")
                            .font(.system(size: cell * 0.62, weight: .bold))
                            .foregroundStyle(.white)
                    )
            }
            .frame(width: side, height: side)
        }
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
            .padding(.bottom, 128)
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
                            GlyphTile(glyph: item.glyph, tint: item.tint, size: .lg, image: item.image)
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
            .padding(.bottom, 128)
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
