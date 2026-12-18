import SwiftUI
import SteadCore

// Корневой экран приложения Stead: экран запуска ядра, экран ошибки и
// вкладки макета (`docs/design/stead-ui.html`). Канон дизайнера — 5 вкладок
// без подписей: Приложения, Библиотека, Помощник (центральная), Хранилище,
// Профиль. Помощник (LLM) ждёт бэкенд, пока 4 вкладки.

enum SteadTab: Hashable, CaseIterable {
    case apps, library, storage, settings

    var glyph: Glyph {
        switch self {
        case .apps: return .box
        case .library: return .grid
        case .storage: return .db
        case .settings: return .sliders
        }
    }

    var title: String {
        switch self {
        case .apps: return "Приложения"
        case .library: return "Библиотека"
        case .storage: return "Хранилище"
        case .settings: return "Профиль"
        }
    }
}

enum SteadAppearance: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: return "Как в системе"
        case .light: return "Светлое"
        case .dark: return "Тёмное"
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
        if controller.status.isBusy {
            BootView()
        } else if controller.status.phase == .failed {
            EngineErrorView()
        } else {
            MainTabs(tab: $tab)
        }
    }
}

struct SteadBackground: View {
    var body: some View {
        ZStack {
            SteadColors.bg
            RadialGradient(
                colors: [Color(hex: 0x0ea5e9, alpha: 0.18), .clear],
                center: .topTrailing,
                startRadius: 10,
                endRadius: 460
            )
            RadialGradient(
                colors: [Color(hex: 0x2563eb, alpha: 0.15), .clear],
                center: .bottomLeading,
                startRadius: 10,
                endRadius: 460
            )
        }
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
            SteadTabBar(tab: $tab)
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
                    tab = item
                } label: {
                    Image(systemName: item.glyph.systemName)
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(tab == item ? SteadColors.label : SteadColors.label2)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(
                            tab == item ? Color.white.opacity(0.14) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 23, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 62)
        .glassPill(radius: 31)
        .padding(.horizontal, 26)
        .padding(.bottom, 20)
    }
}
