import SwiftUI
import UIKit
import SteadCore

// Вкладка «Приложения» (макет 5.2): сетка блоков в две колонки, секции
// «Работают» и «Остановлены», поиск, «+» и строка состояния ядра.

enum AppRoute: Hashable {
    case detail(String)
    case edit(String)
    case create(image: String, name: String)
    case engineSettings
    case engineLog
    case about
    case imageDetail(String)
    case registries
    case registry(String?)
    case terminal(String)
    case group(String)
    case cloneGroup(String)
    case cloneItem(String)
    case buildImage
    case volumes
    case volumeFiles(volume: String, path: String)
    case volumeEdit(volume: String, path: String)
    case diagnostics
}

/// Одна строка приложения: контейнер приложения (локальная запись) и живое
/// состояние из Docker.
struct AppItem: Identifiable, Equatable {
    let row: ContainerRow
    let local: LocalContainer?

    var id: String { row.id }
    var image: String { row.image.isEmpty ? (local?.imageReference ?? "") : row.image }
    var labels: [String: String] { local?.labels ?? [:] }

    var displayName: String {
        AppCatalog.displayName(name: row.displayName, image: image, labels: labels)
    }

    var glyph: Glyph { AppCatalog.glyph(for: image) }
    var tint: GlyphTint { AppCatalog.tint(for: image) }

    var hostPorts: [Int] {
        guard let local else { return [] }
        return local.ports.compactMap { $0.hostPort }
    }

    var webPort: Int? {
        WebPorts.webHostPort(ports: hostPorts, image: image)
    }

    var isRunning: Bool { row.isRunning }
    var isBusyPending: Bool { row.isPending }

    var shortNote: String { AppCatalog.shortNote(for: image) }

    var statusText: String {
        if isRunning { return "Работает" }
        if row.stateLabel == "pending" { return "Создаётся…" }
        if let error = row.error, !error.isEmpty { return "Не запустилось" }
        return "Остановлено"
    }

    var hasError: Bool {
        if let local, let error = local.error, !error.isEmpty { return true }
        let state = row.stateLabel.lowercased()
        if let error = row.error, !error.isEmpty { return true }
        return state == "exited" && local?.state == .failed
    }

    /// Адрес для открытия в браузере: из локальной сети или только localhost.
    func browserURL(lanAddress: String?) -> URL? {
        guard let port = webPort else { return nil }
        let host: String
        if let local, !local.lanAccess {
            host = "localhost"
        } else {
            host = lanAddress ?? "localhost"
        }
        return URL(string: "http://\(host):\(port)")
    }
}

struct AppsScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var tab: SteadTab
    @State private var path: [AppRoute] = []
    @State private var query = ""
    @State private var showPlus = false
    @State private var showScanner = false
    @State private var browser: BrowserTarget?
    @State private var toast: String?

    private var groups: [LocalGroup] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return controller.containerGroups
            .filter { needle.isEmpty || $0.name.lowercased().contains(needle) }
            .sorted { lhs, rhs in
                lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }

    private var items: [AppItem] {
        controller.containerRows.map { row in
            let local = row.localID.flatMap { id in controller.localContainers.first { $0.id == id } }
            return AppItem(row: row, local: local)
        }
        .filter { item in
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !needle.isEmpty else { return true }
            return item.displayName.lowercased().contains(needle) || item.image.lowercased().contains(needle)
        }
        .sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    private var isEmpty: Bool {
        controller.containerRows.isEmpty && controller.containerGroups.isEmpty
    }

    private var running: [AppItem] { items.filter { $0.isRunning || $0.isBusyPending } }
    private var stopped: [AppItem] { items.filter { !$0.isRunning && !$0.isBusyPending } }

    private func members(of group: LocalGroup) -> [AppItem] {
        controller.containerRows.compactMap { row in
            guard let local = row.localID.flatMap({ id in controller.localContainers.first { $0.id == id } }),
                  local.groupID == group.name else { return nil }
            return items.first { $0.id == row.id }
        }
    }

    private var runningCells: [GridCell] {
        let memberIDs = Set(running.map(\.id))
        let cells = groups.compactMap { group -> GridCell? in
            let list = members(of: group)
            guard list.contains(where: { memberIDs.contains($0.id) || $0.isBusyPending }) else { return nil }
            return .group(group, list)
        }
        return cells + running.map { GridCell.app($0) }
    }

    private var stoppedCells: [GridCell] {
        let activeGroupNames = Set(groups.filter { group in
            members(of: group).contains { $0.isRunning || $0.isBusyPending }
        }.map(\.name))
        let cells = groups.compactMap { group -> GridCell? in
            guard !activeGroupNames.contains(group.name) else { return nil }
            return .group(group, members(of: group))
        }
        return cells + stopped.map { GridCell.app($0) }
    }

    private enum GridCell: Identifiable {
        case group(LocalGroup, [AppItem])
        case app(AppItem)

        var id: String {
            switch self {
            case .group(let group, _): return "group-\(group.name)"
            case .app(let item): return "app-\(item.id)"
            }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 0) {
                    header
                    if isEmpty {
                        emptyState
                    } else {
                        search
                        if !runningCells.isEmpty {
                            SectionLabel(text: "Работают")
                            grid(runningCells)
                        }
                        if !stoppedCells.isEmpty {
                            SectionLabel(text: "Остановлены", second: !runningCells.isEmpty)
                            if !runningCells.isEmpty {
                                Rectangle()
                                    .fill(Color.primary.opacity(0.08))
                                    .frame(height: 0.5)
                                    .padding(.bottom, 2)
                            }
                            grid(stoppedCells)
                        }
                        if runningCells.isEmpty && stoppedCells.isEmpty {
                            Text("Ничего не найдено")
                                .font(SteadFont.sub)
                                .foregroundStyle(SteadColors.label2)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 48)
                        }
                    }
                }
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.bottom, 112)
            }
            .scrollIndicators(.hidden)
            .safeAreaPadding(.top, 8)
            .overlay(alignment: .topTrailing) {
                if showPlus {
                    plusMenu
                }
            }
            .overlay(alignment: .bottom) {
                if let toast { ToastView(text: toast) }
            }
            .overlay {
                if showPlus {
                    Color.black.opacity(0.001)
                        .ignoresSafeArea()
                        .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { showPlus = false } }
                }
            }
            .navigationDestination(for: AppRoute.self) { route in
                destination(route)
            }
            .sheet(item: $browser) { target in
                SafariSheet(url: target.url)
                    .ignoresSafeArea()
            }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { text in
                    importScanned(text)
                }
                .environmentObject(controller)
            }
            .sheet(isPresented: $controller.containerLogsVisible, onDismiss: {
                controller.stopContainerLogs()
            }) {
                ContainerLogsSheet()
                    .environmentObject(controller)
            }
            .task {
                controller.refreshGroups()
            }
        }
    }

    private func importScanned(_ text: String) {
        Task {
            let error = await controller.importRecipe(text)
            if let error, !error.isEmpty {
                showToast(error)
            } else {
                showToast("Приложение добавлено")
            }
        }
    }

    private func importFromClipboard() {
        showPlus = false
        let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else {
            showToast("В буфере обмена нет текста")
            return
        }
        Task {
            let error = await controller.importRecipe(text)
            showToast(error ?? "Приложение добавлено из рецепта")
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.15)) { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            withAnimation(.easeInOut(duration: 0.25)) { toast = nil }
        }
    }

    @ViewBuilder
    private func destination(_ route: AppRoute) -> some View {
        switch route {
        case .detail(let id):
            AppDetailScreen(itemID: id, path: $path)
        case .edit(let id):
            ContainerFormScreen(mode: .edit(localID: id), path: $path)
        case .create(let image, let name):
            ContainerFormScreen(mode: .create(image: image, name: name), path: $path)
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
        case .imageDetail(let reference):
            ImageDetailScreen(reference: reference, path: $path)
        case .terminal(let id):
            TerminalScreen(itemID: id, path: $path)
        case .group(let name):
            GroupScreen(groupName: name, path: $path)
        case .cloneGroup(let name):
            CloneGroupScreen(groupName: name, path: $path)
        case .cloneItem(let id):
            CloneContainerScreen(itemID: id, path: $path)
        case .buildImage:
            BuildImageScreen(path: $path)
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

    private var header: some View {
        LargeHeader(title: "Приложения", compact: true) {
            HStack(spacing: 10) {
                Button {
                    path.append(.engineSettings)
                } label: {
                    engineStrip
                }
                .buttonStyle(.plain)
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        showPlus.toggle()
                    }
                } label: {
                    Image(systemName: Glyph.plus.systemName)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                        .frame(width: 40, height: 40)
                        .glassPill(radius: 20)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Добавить приложение")
            }
        }
    }

    private var engineStrip: some View {
        HStack(spacing: 8) {
            StatusDot(state: engineDotState, size: 10)
            Image(systemName: Glyph.chev.systemName)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(SteadColors.label2.opacity(0.85))
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .glassPill(radius: 20)
        .accessibilityLabel("Параметры ядра")
    }

    private var engineDotState: StatusDot.State {
        switch controller.status.indicator {
        case .idle: return .off
        case .busy: return .busy
        case .ready: return .ok
        case .failed: return .error
        }
    }

    private var search: some View {
        SearchField(placeholder: "Поиск по приложениям", text: $query)
            .padding(.top, 12)
    }

    private func grid(_ cells: [GridCell]) -> some View {
        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
            spacing: 22
        ) {
            ForEach(cells) { cell in
                switch cell {
                case .group(let group, let members):
                    GroupBlockView(
                        group: group,
                        members: members,
                        onOpen: { path.append(.group(group.name)) }
                    )
                case .app(let item):
                    VStack(spacing: 7) {
                        AppBlockView(
                            item: item,
                            onOpenDetail: { path.append(.detail(item.id)) },
                            onToggle: { toggle(item) },
                            onOpenBrowser: { openBrowser(item) }
                        )
                        Button {
                            path.append(.detail(item.id))
                        } label: {
                            Text(item.displayName)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(SteadColors.label)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.top, 2)
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(SteadColors.bg3)
                    .frame(width: 92, height: 92)
                Image(systemName: Glyph.box.systemName)
                    .font(.system(size: 40, weight: .semibold))
                    .foregroundStyle(SteadColors.label2)
            }
            .padding(.top, 84)
            Text("Пока пусто")
                .font(SteadFont.headline)
                .foregroundStyle(SteadColors.label)
                .padding(.top, 18)
            Text("Установите первое приложение из библиотеки или добавьте то, которым с вами поделились: по QR-коду, из буфера или вручную.")
                .font(SteadFont.sub)
                .foregroundStyle(SteadColors.label2)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
                .padding(.bottom, 8)
        }
        .padding(.horizontal, 6)
    }

    private var plusMenu: some View {
        VStack(alignment: .leading, spacing: 0) {
            MenuRow(glyph: .qr, tint: .purple, title: "Сканировать QR") {
                showPlus = false
                showScanner = true
            }
            MenuRow(glyph: .clip, tint: .blue, title: "Из буфера") {
                importFromClipboard()
            }
            MenuRow(glyph: .pencil, tint: .gray, title: "Вручную") {
                showPlus = false
                path.append(.create(image: "", name: ""))
            }
        }
        .padding(5)
        .frame(width: 228, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.45), radius: 22, y: 10)
        .padding(.top, 50)
        .padding(.trailing, 4)
        .transition(.scale(scale: 0.85, anchor: .topTrailing).combined(with: .opacity))
    }

    private func toggle(_ item: AppItem) {
        if item.isRunning {
            controller.stopContainer(item.row)
        } else {
            controller.startContainer(item.row)
        }
    }

    private func openBrowser(_ item: AppItem) {
        guard let url = item.browserURL(lanAddress: DeviceNetwork.lanAddress()) else { return }
        browser = BrowserTarget(url: url)
    }
}

struct MenuRow: View {
    let glyph: Glyph
    let tint: GlyphTint
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tint.gradient)
                    .frame(width: 26, height: 26)
                    .overlay(
                        Image(systemName: glyph.systemName)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                    )
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(SteadColors.label)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Блок приложения

struct AppBlockView: View {
    let item: AppItem
    let onOpenDetail: () -> Void
    let onToggle: () -> Void
    let onOpenBrowser: () -> Void

    @EnvironmentObject private var controller: EngineController

    private var tintColor: Color {
        let c = item.tint.rgb
        return Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: 1)
    }

    var body: some View {
        GeometryReader { geo in
            let side = geo.size.width
            VStack(spacing: 0) {
                // Верх: иконка слева, порт/состояние справа.
                HStack(alignment: .top, spacing: 4) {
                    Button(action: onOpenDetail) {
                        GlyphTile(glyph: item.glyph, tint: item.tint, size: .lg)
                            .frame(width: side * 0.33, height: side * 0.33)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.displayName)
                    Spacer(minLength: 0)
                    Button(action: onOpenDetail) {
                        VStack(spacing: 3) {
                            StatusDot(state: item.isRunning ? .ok : .off, size: 10)
                            if let port = item.webPort {
                                Text("\(port)")
                                    .font(.system(size: 14.5, weight: .bold))
                                    .foregroundStyle(SteadColors.label)
                            }
                            Text(item.shortNote)
                                .font(.system(size: 10.5))
                                .foregroundStyle(SteadColors.label2)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .frame(maxWidth: side * 0.3)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, side * 0.055)
                .padding(.top, side * 0.055)
                .frame(maxWidth: .infinity, alignment: .top)
                .frame(height: side * 0.6, alignment: .top)

                // Низ: питание и «открыть в браузере».
                HStack(spacing: 0) {
                    blockButton(glyph: item.isRunning ? .stop : .play, isOn: item.isRunning, enabled: canToggle,
                                label: item.isRunning ? "Остановить" : "Запустить", action: onToggle)
                    blockButton(glyph: .arrowNE, isOn: canOpenBrowser, enabled: canOpenBrowser,
                                label: "Открыть в браузере", action: onOpenBrowser, dimIcon: !canOpenBrowser)
                }
                .frame(height: side * 0.4)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .background(
            RoundedRectangle(cornerRadius: SteadMetrics.blockRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [tintColor.opacity(0.62), tintColor.opacity(0.22)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .background(
            RoundedRectangle(cornerRadius: SteadMetrics.blockRadius, style: .continuous)
                .fill(.ultraThinMaterial.opacity(0.4))
        )
        .overlay(
            RoundedRectangle(cornerRadius: SteadMetrics.blockRadius, style: .continuous)
                .strokeBorder(tintColor.opacity(0.65), lineWidth: 1.2)
        )
        .clipShape(RoundedRectangle(cornerRadius: SteadMetrics.blockRadius, style: .continuous))
    }

    private var canToggle: Bool {
        if item.isRunning { return controller.canStopContainer(item.row) }
        return controller.canStartContainer(item.row)
    }

    private var canOpenBrowser: Bool {
        item.isRunning && item.webPort != nil
    }

    @ViewBuilder
    private func blockButton(glyph: Glyph, isOn: Bool, enabled: Bool, label: String, action: @escaping () -> Void, dimIcon: Bool = false) -> some View {
        Button(action: action) {
            ZStack {
                Rectangle()
                    .fill(Color.black.opacity(0.5))
                Image(systemName: glyph.systemName)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(
                        !enabled && dimIcon
                            ? Color.white.opacity(0.25)
                            : (glyph == .play ? SteadColors.green : Color.white)
                    )
            }
            .overlay(alignment: .top) {
                Rectangle().fill(Color.white.opacity(0.14)).frame(height: 0.7)
            }
            .overlay(alignment: .leading) {
                if glyph == .arrowNE {
                    Rectangle().fill(Color.white.opacity(0.14)).frame(width: 0.7)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

// MARK: - Сеть iPhone

enum DeviceNetwork {
    /// IPv4-адрес телефона в локальной сети (Wi-Fi) — для адреса приложения.
    static func lanAddress() -> String? {
        var address: String?
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(pointer) }
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(item.pointee.ifa_flags)
            let family = item.pointee.ifa_addr.pointee.sa_family
            guard family == UInt8(AF_INET),
                  (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING),
                  (flags & IFF_LOOPBACK) == 0 else { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(item.pointee.ifa_addr, socklen_t(item.pointee.ifa_addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                let bytes = hostname.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                let value = String(decoding: bytes, as: UTF8.self)
                if !value.isEmpty {
                    address = value
                    if value.hasPrefix("192.168.") || value.hasPrefix("10.") || value.hasPrefix("172.") { break }
                }
            }
        }
        return address
    }
}
