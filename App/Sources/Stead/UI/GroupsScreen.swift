import SwiftUI
import SteadCore

// Группа приложений (папка, макет 5.11 `s-group`): участники, запуск и
// остановка всей группы, переименование, клон, рецепт и удаление.

struct GroupScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Environment(\.dismiss) private var dismiss
    let groupName: String
    @Binding var path: [AppRoute]

    var body: some View {
        GroupFolderView(
            groupName: groupName,
            onClose: { dismiss() },
            onOpenDetail: { path.append(.detail($0)) },
            onOpenTerminal: { path.append(.terminal($0)) },
            onOpenFiles: { path.append(.volumeFiles(volume: $0, path: "/")) },
            onEdit: { path.append(.edit($0)) },
            isOverlay: false
        )
        .padding(.horizontal, SteadMetrics.screenPadding)
        .padding(.top, 12)
        .padding(.bottom, 40)
        .navigationTitle(groupName)
        .navigationBarTitleDisplayMode(.inline)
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
    var selectionMode = false

    @EnvironmentObject private var controller: EngineController

    private var groupTint: GlyphTint { GroupAppearance.tint(for: group.name) }
    private var tintColor: Color { groupTint.blockColor }
    private var runningCount: Int { members.filter { $0.isRunning }.count }
    private var anyRunning: Bool { runningCount > 0 }
    private var allRunning: Bool { !members.isEmpty && runningCount == members.count }

    /// Достаточно, чтобы работало хотя бы одно приложение группы, — тогда
    /// точка всей группы зелёная.
    private var dotState: StatusDot.State {
        anyRunning ? .ok : .off
    }

    private var canToggle: Bool {
        !selectionMode && !members.isEmpty && controller.canLocalOperate && !controller.busy && !controller.dockerSyncing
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
                    .accessibilityLabel(loc(anyRunning ? "Остановить группу" : "Запустить группу"))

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
            .clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: 0,
                    bottomLeadingRadius: 20,
                    bottomTrailingRadius: 20,
                    topTrailingRadius: 20,
                    style: .continuous
                )
            )
        }
        .aspectRatio(1, contentMode: .fit)
        // Фон как у всех блоков приложений (стекло + градиент цвета группы),
        // но в форме папки macOS: со «шляпкой» сверху слева (макет `s-apps`,
        // `.block.grp`), цветная обводка 2 pt и свечение-тень в цвет группы.
        .background(alignment: .top) {
            GeometryReader { geo in
                let s = geo.size.width
                let tab: CGFloat = 10
                FolderBlockShape(tabHeight: tab, bodyRadius: 20)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        FolderBlockShape(tabHeight: tab, bodyRadius: 20)
                            .fill(Color.white.opacity(0.05))
                    )
                    .overlay(
                        FolderBlockShape(tabHeight: tab, bodyRadius: 20)
                            .fill(
                                LinearGradient(
                                    colors: [tintColor.opacity(0.28), tintColor.opacity(0.06)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                    )
                    .overlay(
                        FolderBlockShape(tabHeight: tab, bodyRadius: 20)
                            .stroke(
                                isDropTarget ? SteadColors.blue : tintColor.opacity(0.95),
                                lineWidth: isDropTarget ? 2.5 : 2
                            )
                    )
                    .shadow(color: (isDropTarget ? SteadColors.blue : tintColor).opacity(0.55), radius: 8, x: 0, y: 2)
                    .shadow(color: .black.opacity(0.32), radius: 12, y: 8)
                    .frame(width: s, height: s + tab)
                    .offset(y: -tab)
            }
        }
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
                ForEach(icons, id: \.id) { member in
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(member.tint.gradient)
                        .frame(width: cell, height: cell)
                        .overlay(
                            Image(systemName: member.glyph.systemName)
                                .font(.system(size: cell * 0.5, weight: .semibold))
                                .foregroundStyle(.white)
                        )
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
            return AppItem(row: row, local: local, engineReady: controller.status.isReady)
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 14) {
                        GlyphTile(glyph: .folder, tint: GroupAppearance.tint(for: groupName), size: .lg)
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
        return AppItem(row: row, local: local, engineReady: controller.status.isReady)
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
