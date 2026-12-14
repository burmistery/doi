// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Индикатор Docker в панели навигации — в одной строке с «+» и меню вкладки.
///
/// Владелец, сборка 14.12: «Ты сдвинул индикатор Docker вниз под поиск. Мне
/// нравилось прошлое расположение **на самом верху**, просто надо сделать его
/// единым блоком с „+“ и кнопкой настроек». Полосой под панелью навигации
/// (`safeAreaInset`) индикатор оказывался ниже поля поиска: поиск занимает
/// верхнюю полосу экрана. Здесь он штатный элемент панели (`.topBarLeading`) —
/// выше поиска и в той же строке, что кнопки справа.
///
/// Слова, цвет и секунды приходят из ``EngineStatus``: «работает» на
/// «Контейнерах» и на «Образах» — одно и то же состояние, а не две догадки.
/// Тап открывает окно «Состояние» с подробностями и кнопками; у выключенного
/// Docker рядом стоит «Запустить» — ручной подъём остаётся (`t_e9bce67f`, п. 5).
///
/// Ширина заранее не задаётся: подпись одна строка, при крупном шрифте
/// сжимается и обрезается — но кнопки справа она не перекрывает, потому что
/// живёт в отдельном слоте панели, а не поверх неё.
struct EngineStatusIndicator: View {
    @Environment(AppModel.self) private var model
    @State private var showingStatus = false

    /// Точка растёт вместе с текстом: на крупном шрифте маленькая точка теряется.
    @ScaledMetric(relativeTo: .footnote) private var dotSize: CGFloat = 8

    var body: some View {
        HStack(spacing: 6) {
            statusButton
            // Кнопка рядом, а не внутри строки: у строки своё действие —
            // открыть «Состояние».
            if model.engineStatus.offersStart {
                Button {
                    model.startDocker()
                } label: {
                    Text(L("card.start"))
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .fixedSize()
                .accessibilityHint(L("engine.start.hint"))
                .accessibilityIdentifier("engineStatusStart")
            }
        }
        .sheet(isPresented: $showingStatus) {
            EngineStatusSheet()
        }
    }

    /// Строка состояния: цветная точка, слова и знак «открыть».
    private var statusButton: some View {
        Button {
            showingStatus = true
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(color)
                    .frame(width: dotSize, height: dotSize)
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
        .accessibilityHint(L("engine.status.open"))
    }

    /// Пока идёт подъём, секунды тикают сами: между опросами демона число иначе
    /// стояло бы на месте (дефект 13.12 — подпись шла рывками раз в 3 с).
    ///
    /// Короткая подпись — из ``EngineStatus/stripTitle``: в панели навигации
    /// места мало, а длинная причина отказа целиком живёт в окне «Состояние»
    /// (и в подписи для VoiceOver).
    @ViewBuilder
    private var statusText: some View {
        if case .syncing = model.engineStatus {
            // Пока шлюз закрыт, индикатор показывает и режим, и этап.
            Text(coreText(model.engineStatus.title))
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.6)
        } else if let anchor = model.bootTickAnchor, case .starting = model.engineStatus {
            TickingText(anchor: anchor) { _ in coreText(model.engineStatus.stripTitle) }
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.7)
                .accessibilityLabel("Docker: \(coreText(model.engineStatus.title))")
        } else {
            Text(coreText(model.engineStatus.stripTitle))
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.7)
        }
    }

    private var color: Color {
        switch model.engineStatus {
        case .running: return SteadTheme.running
        case .starting, .stopping, .syncing: return SteadTheme.attention
        case .failed: return SteadTheme.failed
        case .stopped, .paused: return .secondary
        }
    }
}

/// Верхний блок вкладки: индикатор Docker в панели навигации или — пока Docker
/// ни разу не настраивался — баннер настройки.
///
/// Владелец: «Теперь 2 окна, которые говорят, что Docker не запущен, причём одно
/// под другим и выглядят почти одинаково». Отсюда правило из
/// ``EngineTopNotice``: два блока одновременно не показываются никогда. Пока
/// настройки не было, вверху один баннер с кнопкой; после неё — один индикатор,
/// а у выключенного Docker рядом с ним «Запустить».
///
/// Баннер стоит **в потоке**, под панелью навигации: он сжимает содержимое, а не
/// рисуется поверх него (владелец: «вылезло окно, что docker не настроен», и оно
/// опять поверх текста „Контейнеры“»). Поэтому модификатор применяется внутри
/// `NavigationStack` каждой вкладки (`RootView`), а не над `TabView`.
struct EngineTopBlock: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content
            // Индикатор — элемент панели навигации, а не отдельная полоса: он
            // оказывается на самом верху, в одной строке с кнопками вкладки.
            .toolbar {
                if model.showsStatusStrip {
                    ToolbarItem(placement: .topBarLeading) {
                        EngineStatusIndicator()
                    }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if model.showsSetupBanner {
                    SetupBannerView()
                }
            }
    }
}

extension View {
    /// Верхний блок экрана — одним вызовом на каждой вкладке (`RootView`).
    ///
    /// Модификатор, а не вьюха в `RootView`: и панель навигации, и
    /// `safeAreaInset` обязаны стоять **внутри** `NavigationStack`, иначе баннер
    /// окажется над панелью навигации и накроет заголовок с кнопками.
    func engineTopBlock() -> some View {
        modifier(EngineTopBlock())
    }
}

/// Баннер первого запуска: Docker ещё ни разу не доходил до готовности.
///
/// «Docker ещё не настроен — запустить настройку» с кнопкой. Настройка — это
/// первая загрузка среды и базовая точка отката, поэтому пока идёт подъём,
/// баннер показывает прогресс и время, а не просто спиннер.
///
/// Баннер — **единственный** блок про ненастроенный Docker: строки состояния
/// рядом нет (``EngineTopNotice``), иначе владелец видел два окна об одном и том
/// же одно под другим.
///
/// Показывается один раз за жизнь установки: флаг «настроен» лежит на диске
/// (`AppModel.dockerConfiguredOnDisk`), а не в памяти процесса, поэтому
/// перезапуск приложения баннер не возвращает.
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
                    Text(L("engine.setup.first.note"))
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                Spacer(minLength: 0)
            } else if model.engineState == .failed {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(SteadTheme.failed)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("engine.setup.failed.title"))
                        .font(.footnote.weight(.semibold))
                    Text(model.bootFailure.map { coreText($0.headline) } ?? L("engine.failure.not.started"))
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                Button(L("common.retry")) { model.startDocker() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("engine.setup.not.ready"))
                        .font(.footnote.weight(.semibold))
                    Text(L("engine.setup.explain"))
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button(L("engine.setup.start")) { model.startDocker() }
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
                    LabeledContent(L("common.state")) {
                        Text(coreText(model.engineStatus.title))
                            .accessibilityIdentifier("engineStatusDetail")
                    }
                    LabeledContent(
                        L("engine.docker.reply"),
                        value: model.dockerVersion.map { L("engine.docker.version", $0) } ?? L("engine.docker.no.reply")
                    )
                    if let at = model.dockerLastOKAt {
                        LabeledContent(L("engine.docker.last.reply"), value: LogsScreen.time(at))
                    }
                    if let running = model.runLog.currentRunID {
                        LabeledContent(L("engine.docker.current.run"), value: "№\(running)")
                    }
                    if let failure = model.engineStatus.failureReason {
                        Text(coreText(failure))
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.failed)
                    }
                } header: {
                    Text("Docker")
                } footer: {
                    Text(L("engine.docker.footer"))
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
                        .accessibilityLabel(L("engine.idle.label"))

                        Button(L("engine.idle.stop.now.button")) {
                            model.stopIdleEngineNow()
                        }
                        .accessibilityIdentifier("idleStopNow")
                        .accessibilityHint(L("engine.idle.stop.hint"))
                    } header: {
                        Text(L("engine.idle.section"))
                    } footer: {
                        Text(L("engine.idle.footer"))
                    }
                }

                Section {
                    if model.engineState != .ready {
                        Button(L("engine.action.start")) {
                            model.startDocker()
                        }
                        .accessibilityIdentifier("engineStartManual")
                    }
                    Button(L("engine.action.restart")) {
                        Task { await model.restart() }
                    }
                    .disabled(model.isPreparingGuest)
                    NavigationLink(L("engine.action.state.logs")) {
                        StateFactsView()
                    }
                }
            }
            .navigationTitle(L("common.state"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("common.done")) { dismiss() }
                }
            }
        }
    }
}
