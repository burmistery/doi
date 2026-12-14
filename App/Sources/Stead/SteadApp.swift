// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

@main
struct SteadApp: App {
    @State private var model = AppModel.shared
    /// Язык интерфейса: смена языка меняет `generation`, дерево вьюх
    /// пересобирается целиком — тексты берутся из каталога заново.
    @State private var localization = Localization()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(localization)
                .id(localization.generation)
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selection = SteadTab.containers
    /// Сырой текст ошибки для экрана «Подробности»: домен, код, адрес демона.
    @State private var detailsText: String?

    var body: some View {
        TabView(selection: $selection) {
            NavigationStack {
                ContainersView()
            }
            .tabItem { Label(L("tab.containers"), systemImage: "shippingbox") }
            .tag(SteadTab.containers)

            NavigationStack {
                ImagesView()
            }
            .tabItem { Label(L("tab.images"), systemImage: "square.stack.3d.up") }
            // Бейдж — число записей загрузки (идёт, ждёт данных, прервано):
            // из той же модели, что строка списка и блок прогресса. Ноль не
            // показывается, поэтому пустая вкладка выглядит как раньше.
            .badge(model.downloads.records.count)
            .tag(SteadTab.images)

            NavigationStack {
                VolumesView()
            }
            .tabItem { Label(L("tab.volumes"), systemImage: "externaldrive") }
            .tag(SteadTab.volumes)

            NavigationStack {
                SettingsView()
            }
            .tabItem { Label(L("tab.settings"), systemImage: "gearshape") }
            .tag(SteadTab.settings)
        }
        // Одна строка состояния Docker над всеми вкладками (``EngineStatus``):
        // работает / не запущен / запускается / останавливается / ошибка. Баннер
        // первого запуска живёт там же — он тоже общий, а не для одной вкладки.
        .safeAreaInset(edge: .top, spacing: 0) {
            EngineStatusHeader()
        }
        // Кнопка «Войти в Docker Hub» у отказа загрузки: переключаем вкладку и
        // обнуляем просьбу, чтобы она не сработала второй раз.
        .onChange(of: model.requestedTab) { _, tab in
            guard let tab else { return }
            selection = tab
            model.requestedTab = nil
        }
        .task {
            // Накопленный журнал запросов чистится до того, как экран «Логи»
            // его покажет: строки до маскирования лежат в файле открытым
            // текстом, а файл читают и в интерфейсе, и через apps pull.
            await Task.detached(priority: .utility) {
                LoggingDockerTransport.scrubAccumulated()
            }.value
            // Сервис в сети публикуем сразу: имя телефона видно ещё до того,
            // как поднялась среда, — порты доезжают в TXT позже.
            model.refreshBonjour()
            // Диагностика при старте: цифры попадают в syslog, поэтому
            // проблему видно, даже если до экрана не дошли.
            await model.runDiagnostics()
            // Docker не запускается сам: приложение открывается с состоянием
            // «не запущен», а списки берутся из хранилища iPhone (`launch`).
            await model.launch()
            model.refreshBonjour()
        }
        .onChange(of: model.servicePorts) { _, _ in
            // Порт опубликовали или сняли — состав сервиса в сети изменился.
            model.refreshBonjour()
        }
        .overlay(alignment: .bottom) {
            // Итог действия, который не ошибка: «Запуск отменён». Тихо, внизу,
            // само гаснет — алерт для этого слишком громкий.
            if let toast = model.toast {
                Text(toast)
                    .font(.footnote)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.bottom, 64)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.toast)
        // Всплывающий итог действия виден две секунды и исчезает: беззвучный и
        // мимолётный текст для незрячего — это тишина. Проговариваем его.
        .onChange(of: model.toast) { _, toast in
            guard let toast, !toast.isEmpty else { return }
            AccessibilityNotification.Announcement(toast).post()
        }
        .alert(
            L("alert.image.title"),
            isPresented: Binding(
                get: { model.downloadOffer != nil },
                set: { if !$0 { model.dismissDownloadOffer() } }
            ),
            presenting: model.downloadOffer
        ) { offer in
            Button(L("alert.image.download")) {
                model.beginDownloadAndStart(offer)
            }
            Button(L("common.cancel"), role: .cancel) { model.dismissDownloadOffer() }
        } message: { offer in
            Text(L("alert.image.message", offer.reference, offer.serviceTitle))
        }
        // Неудачное удаление: причина словами и рабочая кнопка «Повторить».
        // Красная кнопка без объяснения — то, из-за чего человек жал второй раз.
        .alert(
            L("alert.delete.title"),
            isPresented: Binding(
                get: { model.deleteFailure != nil },
                set: { if !$0 { model.dismissDeleteFailure() } }
            ),
            presenting: model.deleteFailure
        ) { failure in
            Button(L("common.retry")) {
                Task { await model.retryDelete(failure) }
            }
            Button(L("common.close"), role: .cancel) { model.dismissDeleteFailure() }
        } message: { failure in
            Text(L("alert.delete.message", failure.message))
        }
        .alert(
            L("alert.action.title"),
            isPresented: Binding(
                get: { model.failureMessage != nil },
                set: { if !$0 { model.failureMessage = nil } }
            )
        ) {
            if model.failureDetails != nil {
                Button(L("common.details")) { detailsText = model.failureDetails }
            }
            Button(L("common.close"), role: .cancel) { model.failureMessage = nil }
        } message: {
            Text(model.failureMessage ?? "")
        }
        .sheet(
            isPresented: Binding(
                get: { detailsText != nil },
                set: { if !$0 { detailsText = nil } }
            )
        ) {
            ErrorDetailsView(text: detailsText ?? "")
        }
        .onChange(of: model.engineState) { _, state in
            // Среда догрузилась уже после открытия вкладок: без этого списки
            // оставались пустыми до ручного потягивания вниз.
            guard state == .ready else { return }
            // Запуск по ярлыку, отложенный на время загрузки, выполняется здесь:
            // намерение человека не теряется и второго тапа не требует.
            model.runPendingShortcutStarts()
            Task { await model.refreshEngineState() }
        }
        // Ярлык, App Intent и ссылка из мессенджера приходят одним путём.
        .onOpenURL { url in
            model.handle(url)
        }
        // Итог запуска группы по ярлыку, когда поднялись не все: «2 из 3» с
        // именами, а не «группа запущена».
        .alert(
            L("alert.action.title"),
            isPresented: Binding(
                get: { model.groupReport != nil },
                set: { if !$0 { model.groupReport = nil } }
            ),
            presenting: model.groupReport
        ) { _ in
            Button(L("common.close"), role: .cancel) { model.groupReport = nil }
        } message: { report in
            Text(coreText(report.message))
        }
        .onChange(of: scenePhase) { _, phase in
            // Уход в фон — это остановка для пользователя: iOS приостановит и
            // приложение, и гостя. Возврат — повод спросить демон, а не поверить
            // прошлому состоянию.
            switch phase {
            case .inactive:
                // Снимок сцены для списка задач iOS делает до `.background`;
                // гость обязан стоять уже к этому моменту (0x8BADF00D 13.12).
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

struct EngineBadge: View {
    var state: EngineState
    /// Секундомер подъёма: пока он есть, бейдж тикает раз в секунду, как и
    /// баннер над списком — одна подпись, одно правило.
    var ticker: BootTicker? = nil

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            if let ticker, state == .booting || state == .preparing {
                // Пока грузится, секунды важнее слова: по ним видно, что работа
                // идёт. Тикает только эта подпись, а не весь экран.
                TickingText(
                    anchor: ticker.tickAnchor,
                    spoken: { "Docker: \(coreText(ticker.badgeText(at: $0)))" }
                ) { coreText(ticker.badgeText(at: $0)) }
                .font(.caption.monospacedDigit())
                .foregroundStyle(SteadTheme.secondaryText)
            } else {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(SteadTheme.secondaryText)
                    .accessibilityLabel("Docker: \(title)")
            }
        }
    }

    private var title: String {
        switch state {
        case .stopped: return L("engine.state.stopped")
        case .preparing: return L("engine.state.preparing")
        case .booting: return L("engine.state.booting")
        case .ready: return L("engine.state.ready")
        case .paused: return L("engine.state.paused")
        case .failed: return L("engine.state.failed")
        }
    }

    private var color: Color {
        switch state {
        case .ready: return SteadTheme.running
        case .preparing, .booting: return SteadTheme.attention
        case .failed: return SteadTheme.failed
        default: return .secondary
        }
    }
}