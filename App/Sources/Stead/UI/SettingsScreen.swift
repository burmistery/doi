import SwiftUI
import UIKit
import SteadCore

// Вкладка «Настройки» (макет 5.7 «Профиль»): имя профиля, состояние ядра,
// хранилище, оформление и «О программе».

struct SettingsScreen: View {
    @EnvironmentObject private var controller: EngineController
    @AppStorage("stead.appearance") private var appearanceRaw = SteadAppearance.system.rawValue
    @State private var path: [AppRoute] = []
    @State private var storage: StorageInfo?

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 0) {
                    LargeHeader(title: "Профиль", compact: true)

                    profileCard
                    engineCard
                    registriesCard
                    storageCard
                    installedCard
                    appearanceCard
                    aboutCard
                }
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.bottom, 130)
            }
            .scrollIndicators(.hidden)
            .safeAreaPadding(.top, 8)
            .navigationDestination(for: AppRoute.self) { route in
                switch route {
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
                case .create(let image, let name):
                    ContainerFormScreen(mode: .create(image: image, name: name), path: $path)
                case .edit(let id):
                    ContainerFormScreen(mode: .edit(localID: id), path: $path)
                case .detail(let id):
                    AppDetailScreen(itemID: id, path: $path)
                case .imageDetail(let reference):
                    ImageDetailScreen(reference: reference, path: $path)
                case .installedImages:
                    InstalledImagesScreen(path: $path)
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
            .task {
                storage = await StorageInfo.load()
            }
        }
    }

    private var profileCard: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(GlyphTint.indigo.gradient)
                    .frame(width: 54, height: 54)
                Image(systemName: Glyph.user.systemName)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("Владелец")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                Text("Аккаунта нет · всё хранится на iPhone")
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .steadCard()
        .padding(.top, 12)
    }

    private var engineCard: some View {
        Button {
            path.append(.engineSettings)
        } label: {
            HStack(spacing: 12) {
                StatusDot(state: engineDot, size: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ядро")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                    if !engineSubtitle.isEmpty {
                        Text(engineSubtitle)
                            .font(SteadFont.small)
                            .foregroundStyle(SteadColors.label2)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: Glyph.chev.systemName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SteadColors.label3)
            }
            .padding(14)
            .steadCard()
        }
        .buttonStyle(.plain)
        .padding(.top, 10)
    }

    private var storageCard: some View {
        VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Хранилище")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                    Spacer()
                    if let storage {
                        Text("свободно \(SteadFormat.bytes(storage.free))")
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                    }
                }
                if let storage {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(SteadColors.bg3)
                            Capsule()
                                .fill(GlyphTint.indigo.gradient)
                                .frame(width: max(6, geo.size.width * storage.usedFraction))
                        }
                    }
                    .frame(height: 8)
                }
            }
            .padding(14)
            .steadCard()
            .padding(.top, 10)
    }

    private var appearanceCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            PlainSectionLabel(text: "Оформление")
            VStack(spacing: 0) {
                ForEach(Array(SteadAppearance.allCases.enumerated()), id: \.element) { index, item in
                    if index > 0 { ListDivider() }
                    Button {
                        appearanceRaw = item.rawValue
                    } label: {
                        HStack {
                            Text(item.title)
                                .font(SteadFont.body)
                                .foregroundStyle(SteadColors.label)
                            Spacer()
                            if appearanceRaw == item.rawValue {
                                Image(systemName: Glyph.check.systemName)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(SteadColors.blue)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(minHeight: 46)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .steadCard()
        }
    }

    private var registriesCard: some View {
        Button {
            path.append(.registries)
        } label: {
            TiledRow(
                glyph: .lock,
                tint: .gray,
                title: "Реестры и входы",
                subtitle: registriesSubtitle,
                chevron: true
            ) { EmptyView() }
            .steadCard()
        }
        .buttonStyle(.plain)
        .padding(.top, 10)
    }

    private var registriesSubtitle: String {
        if let hub = controller.registryAccounts.first(where: { $0.isDockerHub }) {
            let others = controller.registryAccounts.count - 1
            return others > 0 ? "Docker Hub · \(hub.login) и ещё \(others)" : "Docker Hub · \(hub.login)"
        }
        return controller.registryAccounts.isEmpty ? "Docker Hub и свои реестры" : "Своих реестров: \(controller.registryAccounts.count)"
    }

    private var installedRows: [ImageRow] {
        controller.imageRows.filter { $0.inStore || $0.inDocker }
    }

    private var installedCard: some View {
        Button {
            path.append(.installedImages)
        } label: {
            TiledRow(
                glyph: .layers,
                tint: .gray,
                title: "Установленные образы",
                subtitle: installedSubtitle,
                chevron: true
            ) { EmptyView() }
            .steadCard()
        }
        .buttonStyle(.plain)
        .padding(.top, 10)
    }

    private var installedSubtitle: String {
        let count = installedRows.count
        guard count > 0 else { return "образов пока нет" }
        let bytes = installedRows.reduce(0) { $0 + max(0, $1.sizeBytes) }
        let noun: String
        let mod100 = count % 100
        let mod10 = count % 10
        if mod100 >= 11 && mod100 <= 14 {
            noun = "образов"
        } else if mod10 == 1 {
            noun = "образ"
        } else if mod10 >= 2 && mod10 <= 4 {
            noun = "образа"
        } else {
            noun = "образов"
        }
        return "\(count) \(noun) · \(SteadFormat.bytes(bytes))"
    }

    private var aboutCard: some View {
        Button {
            path.append(.about)
        } label: {
            TiledRow(glyph: .info, tint: .gray, title: "О программе", subtitle: "", chevron: true) { EmptyView() }
                .steadCard()
        }
        .buttonStyle(.plain)
        .padding(.top, 18)
    }

    private var engineDot: StatusDot.State {
        switch controller.status.indicator {
        case .idle: return .off
        case .busy: return .busy
        case .ready: return .ok
        case .failed: return .error
        }
    }

    /// Состояние Docker показываем индикатором (StatusDot), без слова
    /// «выключено»: при выключенном Docker подписи нет.
    private var engineSubtitle: String {
        switch controller.status.phase {
        case .ready:
            let active = controller.containerRows.filter { $0.isRunning }.count
            return active == 0 ? "приложений не запущено" : "работает приложений: \(active)"
        case .failed:
            return "не запустился — подробности в журнале"
        case .idle:
            return ""
        default:
            return controller.operationStage.isEmpty ? "запускается…" : controller.operationStage
        }
    }
}

/// Сведения о свободном месте на iPhone (общий системный том).
struct StorageInfo: Equatable {
    let total: Int64
    let free: Int64

    var usedFraction: Double {
        guard total > 0 else { return 0 }
        return max(0, min(1, Double(total - free) / Double(total)))
    }

    static func load() async -> StorageInfo? {
        await Task.detached(priority: .utility) { () -> StorageInfo? in
            let url = URL(fileURLWithPath: NSHomeDirectory())
            guard let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
                  let total = values.volumeTotalCapacity,
                  let free = values.volumeAvailableCapacityForImportantUsage else { return nil }
            return StorageInfo(total: Int64(total), free: free)
        }.value
    }
}
