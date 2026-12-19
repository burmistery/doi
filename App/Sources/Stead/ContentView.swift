import SwiftUI
import SteadCore

// Корневой экран приложения Stead: экран запуска ядра, экран ошибки и
// вкладки макета (`docs/design/stead-ui.html`). Канон дизайнера — 5 вкладок
// без подписей: Приложения, Библиотека, Помощник (центральная), Хранилище,
// Профиль. Помощник (LLM) ждёт API `dev` (§1.15), пока 4 вкладки.

enum SteadTab: Hashable, CaseIterable {
    case apps, library, storage, settings

    var glyph: Glyph {
        switch self {
        case .apps: return .box
        case .library: return .grid
        case .storage: return .drive
        case .settings: return .user
        }
    }

    var title: String {
        switch self {
        case .apps: return loc("Приложения")
        case .library: return loc("Библиотека")
        case .storage: return loc("Хранилище")
        case .settings: return loc("Профиль")
        }
    }
}

enum SteadAppearance: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: return loc("Как в системе")
        case .light: return loc("Светлое")
        case .dark: return loc("Тёмное")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var controller: EngineController
    @AppStorage("stead.appearance") private var appearanceRaw = SteadAppearance.system.rawValue
    @State private var tab: SteadTab = .apps

    var body: some View {
        ZStack {
            SteadBackground()
            content
        }
        .preferredColorScheme(SteadAppearance(rawValue: appearanceRaw)?.colorScheme)
        .tint(SteadColors.blue)
    }

    @ViewBuilder
    private var content: some View {
        if controller.status.phase == .failed {
            EngineErrorView()
        } else {
            MainTabs(tab: $tab)
        }
    }
}

struct SteadBackground: View {
    var body: some View {
        SteadColors.bg
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

struct MainTabs: View {
    @Binding var tab: SteadTab

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                switch tab {
                case .apps:
                    AppsScreen(tab: $tab)
                case .library:
                    LibraryScreen(tab: $tab)
                case .storage:
                    StorageTabScreen()
                case .settings:
                    SettingsScreen()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Плавающая панель вкладок занимает нижние ~82 pt: резервируем
            // место, чтобы журнал ядра и меню не залезали под неё и
            // прокручивались до конца.
            .safeAreaPadding(.bottom, 96)

            VStack {
                Spacer(minLength: 0)
                SteadTabBar(tab: $tab)
                    .padding(.horizontal, 26)
                    .padding(.bottom, 20)
            }
            .ignoresSafeArea(.container, edges: .bottom)
        }
    }
}

struct StorageTabScreen: View {
    @State private var path: [AppRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            VolumesScreen(path: $path, rootTitle: "Хранилище", showDeviceFree: true)
                .navigationDestination(for: AppRoute.self) { route in
                    switch route {
                    case .volumeFiles(let volume, let directory):
                        VolumeFilesScreen(volume: volume, path: directory, pathStack: $path)
                    case .volumeEdit(let volume, let file):
                        VolumeEditorScreen(volume: volume, path: file, pathStack: $path)
                    case .diagnostics:
                        DiagnosticsScreen()
                    default:
                        EmptyView()
                    }
                }
        }
    }
}

struct SteadTabBar: View {
    @Binding var tab: SteadTab

    var body: some View {
        HStack(spacing: 0) {
            ForEach(SteadTab.allCases, id: \.self) { item in
                Button {
                    guard tab != item else { return }
                    Haptics.tap()
                    tab = item
                } label: {
                    ZStack {
                        Color.clear
                        Image(systemName: item.glyph.systemName)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(tab == item ? SteadColors.label : SteadColors.label2)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(
                                tab == item ? Color.white.opacity(0.14) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 23, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 23, style: .continuous)
                                    .strokeBorder(
                                        tab == item ? Color.white.opacity(0.28) : Color.clear,
                                        lineWidth: 0.5
                                    )
                            )
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel(item.title)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 62)
        .glassPill(radius: 31)
    }
}
