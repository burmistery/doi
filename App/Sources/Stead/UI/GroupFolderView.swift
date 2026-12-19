import SwiftUI
import SteadCore

/// Окно группы поверх списка приложений (макет `s-group`): те же квадратные
/// блоки, что и на `s-apps`, сетка, запуск/остановка всей группы и меню группы.
/// Состав меняется только перетаскиванием: приложение приносят на папку,
/// а из окна группы выносят за его пределы.
struct GroupFolderView: View {
    @EnvironmentObject private var controller: EngineController
    let groupName: String
    var onClose: (() -> Void)? = nil
    let onOpenDetail: (String) -> Void
    let onClone: () -> Void
    var isOverlay = true

    @State private var showRename = false
    @State private var renameText = ""
    @State private var confirmDelete = false
    @State private var actionError: String?
    @State private var busy = false
    @State private var shareText: String?
    @State private var shareTitle = ""
    @State private var browser: BrowserTarget?
    @State private var gridWidth: CGFloat = 0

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

    private var running: [AppItem] {
        members.filter { $0.isRunning || $0.isBusyPending }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private var stopped: [AppItem] {
        members.filter { !$0.isRunning && !$0.isBusyPending }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private var runningCount: Int { members.filter { $0.isRunning }.count }
    private var anyRunning: Bool { runningCount > 0 }

    private var subtitle: String {
        let count = members.count
        let noun: String
        if count % 10 == 1 && count % 100 != 11 { noun = "приложение" }
        else if (2...4).contains(count % 10) && !(12...14).contains(count % 100) { noun = "приложения" }
        else { noun = "приложений" }
        if count == 0 { return "0 приложений" }
        if anyRunning { return "\(count) \(noun) · работают вместе" }
        return "\(count) \(noun) · остановлены"
    }

    private var columns: [GridItem] {
        let width = gridWidth > 0 ? gridWidth : 340
        let tile: CGFloat = isOverlay ? 96 : 113
        let count = max(1, min(8, Int((width + 10) / (tile + 10))))
        return Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: count)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                header
                if let actionError, !actionError.isEmpty {
                    errorBanner(actionError)
                }
                lanAccessRow
                if members.isEmpty {
                    Text("В группе нет приложений. Перетащите приложение на папку.")
                        .font(SteadFont.sub)
                        .foregroundStyle(SteadColors.label2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                } else {
                    if !running.isEmpty {
                        SectionLabel(text: "Работают")
                        grid(running)
                    }
                    if !running.isEmpty && !stopped.isEmpty {
                        Rectangle()
                            .fill(SteadColors.label3.opacity(0.35))
                            .frame(height: 1)
                            .padding(.top, 22)
                            .padding(.bottom, 2)
                    }
                    if !stopped.isEmpty {
                        SectionLabel(text: "Остановлены", second: !running.isEmpty)
                        grid(stopped)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 18)
        }
        .scrollIndicators(.hidden)
        .background(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .fill(Color(hex: 0x2A1620).opacity(0.42))
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(Color(hex: 0xFF375F).opacity(0.45), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.5), radius: 28, y: 14)
        .sheet(item: $browser) { target in
            SafariSheet(url: target.url).ignoresSafeArea()
        }
        .sheet(item: Binding(
            get: { shareText.map { SharePayload(title: shareTitle, text: $0) } },
            set: { if $0 == nil { shareText = nil } }
        )) { payload in
            QRShareSheet(title: payload.title, text: payload.text)
                .environmentObject(controller)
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
        .task {
            controller.refreshGroups()
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            GlyphTile(glyph: .folder, tint: .pink, size: .lg)
            VStack(alignment: .leading, spacing: 2) {
                Text(groupName)
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(subtitle)
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Button {
                Task { await toggleGroup() }
            } label: {
                HStack(spacing: 5) {
                    if busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: anyRunning ? Glyph.stop.systemName : Glyph.play.systemName)
                            .font(.system(size: 11, weight: .bold))
                    }
                    Text(anyRunning ? "Остановить" : "Запустить")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(SteadColors.label)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(
                    (anyRunning ? SteadColors.red : SteadColors.green).opacity(0.22),
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(
                        (anyRunning ? SteadColors.red : SteadColors.green).opacity(0.45),
                        lineWidth: 0.5
                    )
                )
            }
            .buttonStyle(.plain)
            .disabled(busy || members.isEmpty || !controller.canLocalOperate)

            Menu {
                Button {
                    renameText = groupName
                    showRename = true
                } label: {
                    Label("Переименовать", systemImage: Glyph.pencil.systemName)
                }
                Button {
                    onClone()
                } label: {
                    Label("Клонировать", systemImage: "doc.on.doc")
                }
                Button {
                    shareRecipe()
                } label: {
                    Label("Поделиться рецептом", systemImage: Glyph.share.systemName)
                }
                .disabled(!groupShareAvailable)
                Divider()
                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    Label("Удалить группу", systemImage: Glyph.trash.systemName)
                }
            } label: {
                Image(systemName: Glyph.ellipsis.systemName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SteadColors.label2)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
        }
        .padding(.bottom, 10)
    }

    private var groupShareAvailable: Bool {
        let list = controller.localContainers.filter { $0.groupID == groupName }
        return !list.isEmpty && list.allSatisfy { $0.lanAccess }
    }

    private var lanAccessRow: some View {
        let isOn = GroupLanAccess.isOn(groupName)
        return HStack(spacing: 8) {
            HStack(spacing: 4) {
                Text("Доступ с других устройств")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(SteadColors.label)
                HelpBadge(help: "group-lan-access")
            }
            Spacer(minLength: 6)
            Toggle("", isOn: Binding(
                get: { isOn },
                set: { value in applyGroupLan(value) }
            ))
            .labelsHidden()
            .tint(SteadColors.green)
            .disabled(members.isEmpty || !controller.canLocalOperate)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(SteadColors.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.bottom, 6)
    }

    private func applyGroupLan(_ enabled: Bool) {
        actionError = GroupLanAccess.set(enabled, group: groupName, controller: controller)
    }

    private func grid(_ list: [AppItem]) -> some View {
        LazyVGrid(columns: columns, spacing: 22) {
            ForEach(list) { item in
                memberCell(item)
            }
        }
        .padding(.top, 2)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: GroupGridWidthKey.self, value: proxy.size.width)
            }
        )
        .onPreferenceChange(GroupGridWidthKey.self) { width in
            if abs(width - gridWidth) > 0.5 { gridWidth = width }
        }
    }

    private func memberCell(_ item: AppItem) -> some View {
        VStack(spacing: 7) {
            AppBlockView(
                item: item,
                onOpenDetail: { onOpenDetail(item.id) },
                onToggle: {},
                onOpenBrowser: {
                    guard let url = item.browserURL(lanAddress: DeviceNetwork.lanAddress()) else { return }
                    browser = BrowserTarget(url: url)
                },
                groupMode: true
            )
            Button {
                onOpenDetail(item.id)
            } label: {
                Text(item.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
        }
        .contentShape(Rectangle())
        .contextMenu {
            if item.isRunning, let url = item.browserURL(lanAddress: DeviceNetwork.lanAddress()) {
                Button {
                    browser = BrowserTarget(url: url)
                } label: {
                    Label("Открыть в браузере", systemImage: Glyph.arrowNE.systemName)
                }
            }
            Button {
                if item.isRunning || controller.isStartingContainer(item.row) {
                    controller.stopContainer(item.row)
                } else {
                    controller.startContainer(item.row)
                }
            } label: {
                Label((item.isRunning || controller.isStartingContainer(item.row)) ? "Остановить" : "Запустить",
                      systemImage: (item.isRunning || controller.isStartingContainer(item.row)) ? Glyph.stop.systemName : Glyph.play.systemName)
            }
            Button {
                onOpenDetail(item.id)
            } label: {
                Label("Открыть", systemImage: Glyph.chev.systemName)
            }
        }
        .draggable(item.id)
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
        .padding(.bottom, 8)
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

    private func rename() {
        let newName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard newName != groupName else { return }
        Task {
            actionError = nil
            if let error = await controller.renameGroup(name: groupName, to: newName), !error.isEmpty {
                actionError = error
            } else {
                onClose?()
            }
        }
    }

    private func deleteGroup() {
        Task {
            actionError = nil
            if let error = await controller.deleteGroup(name: groupName), !error.isEmpty {
                actionError = error
            } else {
                onClose?()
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

private struct GroupGridWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Групповой доступ «с других устройств»: включённая настройка группы главнее
/// индивидуальной (при включении все участники получают доступ, а их прежние
/// значения запоминаются); при изъятии приложения из группы возвращается его
/// собственное значение.
enum GroupLanAccess {
    private static let prefKey = "stead.groupLanPrefs.v1"
    private static let savedKey = "stead.groupLanSaved.v1"

    static func isOn(_ group: String) -> Bool {
        (prefs()[group] ?? false)
    }

    private static func prefs() -> [String: Bool] {
        UserDefaults.standard.dictionary(forKey: prefKey) as? [String: Bool] ?? [:]
    }

    private static func saved() -> [String: [String: Bool]] {
        guard let data = UserDefaults.standard.data(forKey: savedKey),
              let decoded = try? JSONDecoder().decode([String: [String: Bool]].self, from: data) else { return [:] }
        return decoded
    }

    private static func persist(prefs: [String: Bool], saved: [String: [String: Bool]]) {
        UserDefaults.standard.set(prefs, forKey: prefKey)
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: savedKey)
        }
    }

    @MainActor
    private static func members(of group: String, controller: EngineController) -> [(LocalContainer, ContainerRow)] {
        controller.localContainers.compactMap { local in
            guard local.groupID == group,
                  let row = controller.containerRows.first(where: { $0.localID == local.id }) else { return nil }
            return (local, row)
        }
    }

    @MainActor
    static func set(_ enabled: Bool, group: String, controller: EngineController) -> String? {
        var p = prefs()
        var s = saved()
        let list = members(of: group, controller: controller)
        if enabled {
            var map = s[group] ?? [:]
            for (local, _) in list where map[local.id] == nil {
                map[local.id] = local.lanAccess
            }
            s[group] = map
            p[group] = true
            persist(prefs: p, saved: s)
            for (_, row) in list {
                controller.setContainerLanAccess(row, enabled: true)
                if let error = controller.operationError, !error.isEmpty { return error }
            }
        } else {
            let map = s.removeValue(forKey: group) ?? [:]
            p.removeValue(forKey: group)
            persist(prefs: p, saved: s)
            for (local, row) in list {
                controller.setContainerLanAccess(row, enabled: map[local.id] ?? false)
                if let error = controller.operationError, !error.isEmpty { return error }
            }
        }
        return nil
    }

    @MainActor
    static func prepareAdded(_ local: LocalContainer, row: ContainerRow, group: String, controller: EngineController) -> String? {
        guard isOn(group) else { return nil }
        var p = prefs()
        var s = saved()
        var map = s[group] ?? [:]
        if map[local.id] == nil { map[local.id] = local.lanAccess }
        s[group] = map
        p[group] = true
        persist(prefs: p, saved: s)
        controller.setContainerLanAccess(row, enabled: true)
        if let error = controller.operationError, !error.isEmpty { return error }
        return nil
    }

    @MainActor
    static func restoreRemoved(localID: String, group: String, row: ContainerRow?, controller: EngineController) {
        var s = saved()
        guard let map = s[group], let original = map[localID] else { return }
        s[group]?[localID] = nil
        persist(prefs: prefs(), saved: s)
        if let row {
            controller.setContainerLanAccess(row, enabled: original)
        }
    }
}
