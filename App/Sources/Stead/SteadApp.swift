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

    var body: some View {
        NavigationStack {
            CatalogView()
                .navigationTitle("Сервисы")
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        EngineBadge(state: model.engineState)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink {
                            ResourcesView()
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink {
                            DiagnosticsView()
                        } label: {
                            Image(systemName: "stethoscope")
                        }
                    }
                }
        }
        .task {
            // Диагностика при старте: цифры попадают в syslog, поэтому
            // проблему видно, даже если до экрана не дошли.
            model.runDiagnostics()
            await model.startIfNeeded()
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
