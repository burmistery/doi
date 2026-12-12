// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

@main
struct SteadApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var selection = Tab.containers

    enum Tab: Hashable {
        case containers
        case images
        case volumes
        case settings
    }

    var body: some View {
        TabView(selection: $selection) {
            NavigationStack {
                ContainersView()
            }
            .tabItem { Image(systemName: "shippingbox") }
            .tag(Tab.containers)

            NavigationStack {
                ImagesView()
            }
            .tabItem { Image(systemName: "square.stack.3d.up") }
            .tag(Tab.images)

            NavigationStack {
                VolumesView()
            }
            .tabItem { Image(systemName: "externaldrive") }
            .tag(Tab.volumes)

            NavigationStack {
                SettingsView()
            }
            .tabItem { Image(systemName: "gearshape") }
            .tag(Tab.settings)
        }
        .task {
            // Диагностика при старте: цифры попадают в syslog, поэтому
            // проблему видно, даже если до экрана не дошли.
            model.runDiagnostics()
            await model.startIfNeeded()
        }
        .alert(
            "Нет образа",
            isPresented: Binding(
                get: { model.downloadOffer != nil },
                set: { if !$0 { model.downloadOffer = nil } }
            ),
            presenting: model.downloadOffer
        ) { offer in
            Button("Скачать") {
                Task { await model.confirmDownloadAndStart(offer) }
            }
            Button("Отмена", role: .cancel) { model.downloadOffer = nil }
        } message: { offer in
            Text("Образ \(offer.reference) не скачан в госте. Скачать его и запустить \(offer.serviceTitle)?")
        }
        .alert(
            "Ошибка",
            isPresented: Binding(
                get: { model.failureMessage != nil },
                set: { if !$0 { model.failureMessage = nil } }
            )
        ) {
            Button("Понятно", role: .cancel) { model.failureMessage = nil }
        } message: {
            Text(model.failureMessage ?? "")
        }
        .onChange(of: model.engineState) { _, state in
            // Среда догрузилась уже после открытия вкладок: без этого списки
            // оставались пустыми до ручного потягивания вниз.
            guard state == .ready else { return }
            Task { await model.refreshEngineState() }
        }
    }
}

struct EngineBadge: View {
    var state: EngineState

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityLabel("Среда: \(title)")
    }

    private var title: String {
        switch state {
        case .stopped: return "остановлена"
        case .preparing: return "подготовка"
        case .booting: return "загрузка"
        case .ready: return "готова"
        case .paused: return "на паузе"
        case .failed: return "ошибка"
        }
    }

    private var color: Color {
        switch state {
        case .ready: return .green
        case .preparing, .booting: return .orange
        case .failed: return .red
        default: return .secondary
        }
    }
}