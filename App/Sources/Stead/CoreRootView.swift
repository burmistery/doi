// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI

/// Минимальный экран ядра (t_88a51acf): Docker, запуск/остановка/перезапуск,
/// сброс к золотому образу и вход в журнал/диагностику.
///
/// Прежний интерфейс с вкладками (образы, сервисы, контейнеры, тома,
/// настройки) оставлен в `LegacyTabRootView` и `Views.swift`; сюда он не
/// подключён, поэтому импорт образов и запуск контейнеров из UI невозможны.
struct CoreRootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingResetGoldenConfirmation = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent(L("common.state")) {
                        EngineBadge(state: model.engineState, ticker: model.bootTicker)
                    }
                    if let version = model.dockerVersion {
                        LabeledContent(L("logs.daemon.section"), value: version)
                    }
                } header: {
                    Text("Docker")
                } footer: {
                    Text(L("logs.explain"))
                }

                Section {
                    Button(L("core.start")) {
                        model.startDocker()
                    }
                    .disabled(!canStart)

                    Button(L("core.stop")) {
                        Task { await model.stop() }
                    }
                    .disabled(!canStop)

                    Button(L("logs.restart")) {
                        Task { await model.restart() }
                    }
                    .disabled(model.isPreparingGuest)
                }

                Section {
                    Button(role: .destructive) {
                        showingResetGoldenConfirmation = true
                    } label: {
                        Text(L("core.reset.golden"))
                    }
                    .disabled(model.isResettingSnapshots || model.isPreparingGuest)
                    if let stage = model.snapshotResetStage {
                        Text(stage)
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                    }
                    if let error = model.snapshotResetError {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.failed)
                    }
                } footer: {
                    Text(L("core.reset.golden.hint"))
                }

                Section {
                    NavigationLink {
                        LogsScreen()
                    } label: {
                        Label(L("logs.open"), systemImage: "doc.text.magnifyingglass")
                    }
                }
            }
            .navigationTitle(L("core.title"))
            .engineTopBlock()
            .confirmationDialog(
                L("core.reset.golden"),
                isPresented: $showingResetGoldenConfirmation,
                titleVisibility: .visible
            ) {
                Button(L("core.reset.golden"), role: .destructive) {
                    Task { await model.resetToGolden() }
                }
                Button(L("common.cancel"), role: .cancel) {}
            } message: {
                Text(L("core.reset.golden.confirm"))
            }
            .task {
                await Task.detached(priority: .utility) {
                    LoggingDockerTransport.scrubAccumulated()
                }.value
                await model.runDiagnostics()
                await model.launch()
                model.refreshSnapshots()
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .inactive:
                    model.didBecomeInactive()
                case .background:
                    model.didEnterBackground()
                case .active:
                    Task { await model.didReturnToForeground() }
                default:
                    break
                }
            }
        }
    }

    /// Запуск доступен, когда движок остановлен/упал или стоит на паузе.
    private var canStart: Bool {
        switch model.engineState {
        case .stopped, .failed, .paused: return true
        case .preparing, .booting, .ready: return false
        }
    }

    /// Остановка имеет смысл, когда движок поднят или поднимается.
    private var canStop: Bool {
        model.engineState != .stopped
    }
}
