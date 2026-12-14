// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Общий индикатор Docker над всеми вкладками.
///
/// Владелец: «на всех вкладках наверху общий индикатор: работает Docker или
/// нет». Одна строка на весь экран, а не своя подпись в каждом разделе: слова,
/// цвет и секунды приходят из ``EngineStatus``, поэтому «работает» на
/// «Контейнерах» и на «Образах» — это одно и то же состояние, а не две догадки.
///
/// Тап по строке открывает окно «Состояние» с подробностями и кнопками; у
/// выключенного Docker рядом стоит «Запустить» — ручной подъём остаётся
/// (`t_e9bce67f`, пункт 5).
struct EngineStatusHeader: View {
    @Environment(AppModel.self) private var model
    @State private var showingStatus = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    showingStatus = true
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(color)
                            .frame(width: 8, height: 8)
                        statusText
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(SteadTheme.secondaryText)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("engineStatusBar")
                .accessibilityLabel("Docker: \(coreText(model.engineStatus.title))")
                .accessibilityHint("Открыть состояние Docker")

                Spacer(minLength: 0)

                // Кнопка рядом, а не внутри строки: у строки своё действие —
                // открыть «Состояние».
                if model.engineStatus.offersStart {
                    Button("Запустить") {
                        model.startDocker()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .accessibilityIdentifier("engineStatusStart")
                    .accessibilityHint("Поднять Docker без контейнера")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .background(.bar)

            if model.showsSetupBanner {
                SetupBannerView()
            }
        }
        .sheet(isPresented: $showingStatus) {
            EngineStatusSheet()
        }
    }

    /// Пока идёт подъём, секунды тикают сами: между опросами демона число иначе
    /// стояло бы на месте (дефект 13.12 — подпись шла рывками раз в 3 с).
    @ViewBuilder
    private var statusText: some View {
        if let anchor = model.bootTickAnchor, case .starting = model.engineStatus {
            TickingText(anchor: anchor) { _ in coreText(model.engineStatus.title) }
                .font(.footnote.weight(.medium))
                .accessibilityLabel("Docker: \(coreText(model.engineStatus.title))")
        } else {
            Text(coreText(model.engineStatus.title))
                .font(.footnote.weight(.medium))
                .lineLimit(1)
        }
    }

    private var color: Color {
        switch model.engineStatus {
        case .running: return SteadTheme.running
        case .starting, .stopping: return SteadTheme.attention
        case .failed: return SteadTheme.failed
        case .stopped, .paused: return .secondary
        }
    }
}

/// Баннер первого запуска: Docker ещё ни разу не доходил до готовности.
///
/// «Docker ещё не настроен — запустить настройку» с кнопкой. Настройка — это
/// первая загрузка среды и базовая точка отката, поэтому пока идёт подъём,
/// баннер показывает прогресс и время, а не просто спиннер.
struct SetupBannerView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if model.engineProgressVisible {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    if let anchor = model.bootTickAnchor {
                        TickingText(anchor: anchor) { model.engineLoadingLabel(at: $0) }
                            .font(.footnote.weight(.semibold))
                    } else {
                        Text(model.engineLoadingLabel(at: Date()))
                            .font(.footnote.weight(.semibold))
                    }
                    Text("Первая загрузка Docker и точка отката — обычно около двух минут.")
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                Spacer(minLength: 0)
            } else if model.engineState == .failed {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(SteadTheme.failed)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Настройка не завершилась")
                        .font(.footnote.weight(.semibold))
                    Text(model.bootFailure.map { coreText($0.headline) } ?? "Docker не запустился")
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                Button("Повторить") { model.startDocker() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Docker ещё не настроен")
                        .font(.footnote.weight(.semibold))
                    Text("Загрузим Docker и снимем точку отката — это разовая настройка.")
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button("Настроить") { model.startDocker() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityIdentifier("setupStart")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.12))
        .accessibilityIdentifier("setupBanner")
    }
}

/// Окно «Состояние»: подробности и кнопки.
///
/// Открывается тапом по индикатору на любой вкладке. Здесь же живут ручные
/// действия: «Запустить Docker», «Перезапустить», переход к полному экрану
/// состояния и логам. Автозапуска это не возвращает — кнопка нажимается руками.
struct EngineStatusSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Состояние") {
                        Text(coreText(model.engineStatus.title))
                            .accessibilityIdentifier("engineStatusDetail")
                    }
                    LabeledContent(
                        "Ответ Docker",
                        value: model.dockerVersion.map { "версия \($0)" } ?? "нет ответа"
                    )
                    if let at = model.dockerLastOKAt {
                        LabeledContent("Последний ответ", value: LogsScreen.time(at))
                    }
                    if let running = model.runLog.currentRunID {
                        LabeledContent("Текущий запуск", value: "№\(running)")
                    }
                    if let failure = model.engineStatus.failureReason {
                        Text(coreText(failure))
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.failed)
                    }
                } header: {
                    Text("Docker")
                } footer: {
                    Text("Docker запускается только вместе с первым контейнером и выключается через минуту после остановки последнего. Списки контейнеров, образов и папок видны и без него.")
                }

                // Окно простоя: работающих контейнеров нет, Docker гаснет через
                // минуту (`EngineDemand.idleStopDelay`). Пока идёт окно, человек
                // видит, сколько осталось, и может погасить сразу — не дожидаясь
                // снимка по таймеру.
                if let since = model.idleStopSince {
                    Section {
                        TickingText(anchor: since) { date in
                            coreText(EngineDemand.idleStopLabel(remaining: model.idleStopRemaining(at: date) ?? 0))
                        }
                        .accessibilityIdentifier("idleStopCountdown")
                        .accessibilityLabel("Docker выключится по простою")

                        Button("Остановить сейчас") {
                            model.stopIdleEngineNow()
                        }
                        .accessibilityIdentifier("idleStopNow")
                        .accessibilityHint("Не ждать конца окна и выключить Docker со снимком состояния")
                    } header: {
                        Text("Простой")
                    } footer: {
                        Text("Работающих контейнеров нет. Запустите контейнер — остановка отменится.")
                    }
                }

                Section {
                    if model.engineState != .ready {
                        Button("Запустить Docker") {
                            model.startDocker()
                        }
                        .accessibilityIdentifier("engineStartManual")
                    }
                    Button("Перезапустить Docker") {
                        Task { await model.restart() }
                    }
                    .disabled(model.isPreparingGuest)
                    NavigationLink("Состояние и логи") {
                        StateFactsView()
                    }
                }
            }
            .navigationTitle("Состояние")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") { dismiss() }
                }
            }
        }
    }
}
