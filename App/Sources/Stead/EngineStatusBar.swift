// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Полоса состояния Docker — одна строка в общем верхнем блоке экрана.
///
/// Владелец: «полоска состояния наверху перекрывает кнопки создания контейнера и
/// настроек. Сделай их одним блоком». Раньше полоса стояла `safeAreaInset` на
/// `TabView`, то есть **выше** панели навигации: она рисовалась поверх заголовка
/// «Контейнеры» и кнопок «Создать»/«Настройки» — и при крупном шрифте накрывала
/// их целиком. Теперь блок вставляется внутри `NavigationStack` каждой вкладки
/// (`RootView`): панель навигации со заголовком и кнопками остаётся системной,
/// полоса прижата к ней снизу и залита той же подложкой `.bar`, поэтому верх
/// читается одним блоком — индикатор слева, кнопки справа, ничего не наезжает.
///
/// Слова, цвет и секунды приходят из ``EngineStatus``: «работает» на
/// «Контейнерах» и на «Образах» — одно и то же состояние, а не две догадки.
/// Тап открывает окно «Состояние» с подробностями и кнопками; у выключенного
/// Docker рядом стоит «Запустить» — ручной подъём остаётся (`t_e9bce67f`, п. 5).
///
/// Высота полосы — из ``EngineStatusStripLayout``: она не зависит от того, какое
/// сейчас состояние, иначе подпись `Ошибка: Docker не отвечает` дёргала бы
/// содержимое экрана при каждой смене статуса.
struct EngineStatusStrip: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showingStatus = false

    /// Высота строки подписи при текущем размере текста. Через `@ScaledMetric`, а
    /// не по нарисованному тексту: высота полосы не должна зависеть от того, что
    /// именно в подписи написано.
    @ScaledMetric(relativeTo: .footnote) private var lineHeight: CGFloat = 18

    var body: some View {
        let lines = EngineStatusStripLayout.labelLines(
            accessibilityText: typeSize.isAccessibilitySize
        )
        let height = EngineStatusStripLayout.height(
            lineHeight: Double(lineHeight),
            lines: lines
        )

        HStack(spacing: CGFloat(EngineStatusStripLayout.gap)) {
            statusButton
                .lineLimit(lines)
                // Подпись уступает кнопке: состояние читается и сокращённым
                // («Ошибка: Docker не отвеч…»), а кнопка обязана остаться целой.
                .truncationMode(.tail)
                .layoutPriority(0)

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
                // Натуральная ширина: кнопка не сжимается ни при каком шрифте.
                .fixedSize()
                .layoutPriority(1)
            }
        }
        .padding(.horizontal, CGFloat(EngineStatusStripLayout.horizontalPadding))
        // Фиксированная высота: смена статуса не двигает список под полосой.
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .sheet(isPresented: $showingStatus) {
            EngineStatusSheet()
        }
    }

    /// Строка состояния: цветная точка, слова и знак «открыть».
    private var statusButton: some View {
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

/// Верхний блок вкладки: полоса состояния и — пока Docker не настроен — баннер
/// настройки.
///
/// Баннер стоит **в потоке**, под панелью навигации: он сжимает содержимое, а не
/// рисуется поверх него. Владелец: после перезапуска «вылезло окно, что docker не
/// настроен», и оно опять поверх текста „Контейнеры“». Отсюда и правило: блок
/// вставляется `safeAreaInset` внутри вкладки, а не над `TabView`.
///
/// Оба элемента залиты своими подложками и прижаты друг к другу: полоса — `.bar`,
/// как панель навигации над ней, баннер — акцентом.
struct EngineTopBlock: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                EngineStatusStrip()
                if model.showsSetupBanner {
                    SetupBannerView()
                }
            }
        }
    }
}

extension View {
    /// Верхний блок экрана — одним вызовом на каждой вкладке (`RootView`).
    ///
    /// Модификатор, а не вьюха в `RootView`: `safeAreaInset` обязан стоять
    /// **внутри** `NavigationStack`, иначе полоса снова окажется над панелью
    /// навигации и накроет заголовок с кнопками.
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
