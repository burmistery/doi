// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import SteadCore
import UserNotifications
import os

/// Переключатель «Уведомлять о приостановке»: по syslog видно, дошло ли
/// нажатие до модели и что ответила система — снаружи тумблер молчит
/// одинаково и когда тап не дошёл, и когда его отменила система.
let notifyLog = Logger(subsystem: "dev.stead.app", category: "notify")

/// Уведомление на экране блокировки о том, что среда приостановлена.
///
/// Индикатор в Dynamic Island (Live Activity) — это WidgetKit-расширение внутри
/// .app, а наш тулчейн (xtool 1.24) расширения не собирает. Локальное
/// уведомление не требует ни расширения, ни entitlements, но говорит правду:
/// «среда приостановлена», а не «docker работает».
///
/// Что решает этот тип, а что — ядро: **что** написать (заголовок, текст,
/// идентификаторы, троттлинг) решает ``PauseNotice`` и проверяется тестами;
/// здесь только разговор с системой — разрешение, постановка запроса, снятие
/// старого сообщения. Разделение не формальное: без него ни текст, ни правило
/// повторов не проверить ничем, кроме телефона в руках.
///
/// Изоляции нет намеренно: здесь только `UserDefaults` и `UNUserNotificationCenter`,
/// оба потоко-безопасны, а значение читается ещё и из инициализатора
/// представления, где главный актор не гарантирован.
enum PauseNotifier {
    private static let enabledKey = "notify.pause.enabled"
    private static let lastPausedKey = "notify.pause.lastSent"
    private static let throttle = PauseNotice.Throttle()

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// Когда в прошлый раз ставили уведомление о паузе — по нему работает
    /// правило «не чаще раза в N минут».
    private static var lastPausedAt: Date? {
        get { UserDefaults.standard.object(forKey: lastPausedKey) as? Date }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: lastPausedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: lastPausedKey)
            }
        }
    }

    /// Ставит обработчик показа уведомлений. Зовётся один раз при запуске.
    ///
    /// Без него iOS выбрасывает уведомление, пришедшее в тот момент, когда
    /// приложение ещё считает себя на экране, — а уход в фон как раз идёт через
    /// `.inactive`. Симптом ровно тот, на который жаловался владелец: пауза
    /// встаёт, уведомления нет, в журнале пусто.
    static func install() {
        UNUserNotificationCenter.current().delegate = PauseNotificationPresenter.shared
        notifyLog.notice("install: enabled \(isEnabled, privacy: .public)")
        Task {
            // Состояние разрешения при запуске — в syslog: со стороны телефона
            // «уведомлений нет» и «разрешение не дано» выглядят одинаково.
            let permission = await permission()
            notifyLog.notice("permission at launch \(permission.rawValue, privacy: .public)")
        }
    }

    /// Что система уже решила про разрешение — без запроса диалога.
    /// Нужно экрану: если уведомления запрещены, тумблер не включить, и это
    /// надо сказать словами, а не молчанием.
    static func permission() async -> NotifySwitch.Permission {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    /// Спросить разрешение у системы: диалог покажется, только если его ещё
    /// не показывали. Ответ — то же решение, что читает ``permission()``.
    static func requestPermission() async -> NotifySwitch.Permission {
        do {
            _ = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
        } catch {
            // Без строки в логе отказ системы неотличим от «пользователь
            // запретил»: тумблер в обоих случаях просто не включается.
            notifyLog.error("requestAuthorization: \(error.localizedDescription, privacy: .public)")
        }
        return await permission()
    }

    /// Поставить уведомление о приостановке **заранее** — до паузы.
    ///
    /// Уход в фон даёт считанные секунды, и запрос, поставленный после паузы,
    /// система может уже не принять. Поэтому сначала обещание «Docker
    /// приостановлен» (если пауза не встанет, ``notifyPauseFailed(reason:)``
    /// заменит его правдой), а тексты и троттлинг — из ``PauseNotice``.
    ///
    /// - Returns: поставленное уведомление или `nil` — тумблер выключен,
    ///   приостанавливать нечего или прошлое сообщение было меньше N минут назад.
    @discardableResult
    static func schedulePaused(serviceCount: Int) -> PauseNotice? {
        guard isEnabled else {
            notifyLog.notice("paused notice skipped: switch is off")
            return nil
        }
        guard let notice = PauseNotice.paused(services: serviceCount) else {
            notifyLog.notice("paused notice skipped: no running services")
            return nil
        }
        let now = Date()
        guard notice.shouldPost(now: now, lastPausedAt: lastPausedAt, throttle: throttle) else {
            // Не «на всякий случай» на каждом переходе: повтор раньше N минут
            // приучает не читать уведомления вовсе.
            notifyLog.notice("paused notice throttled")
            return nil
        }
        lastPausedAt = now
        post(notice)
        return notice
    }

    /// Пауза не встала: вместо обещания — правда с причиной.
    ///
    /// Это важнее успеха: успех означает «контейнеры ждут возврата», а неудача —
    /// что их либо уже нет, либо они жгут батарею в фоне. Поэтому уведомление
    /// ставится мимо троттлинга и снимает уже показанное «приостановлен»:
    /// два противоположных сообщения на экране хуже одного неудобного.
    static func notifyPauseFailed(reason: String?) {
        guard isEnabled else { return }
        let notice = PauseNotice.failed(reason: reason)
        cancelPaused()
        post(notice)
    }

    /// Паузы не будет: обещание снимаем, чтобы не сообщать о том, чего не было.
    static func cancelPaused() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [PauseNotice.pausedIdentifier])
        center.removeDeliveredNotifications(withIdentifiers: [PauseNotice.pausedIdentifier])
    }

    /// Убирает уведомления, когда среда снова работает: старых сообщений на
    /// экране блокировки быть не должно.
    static func clear() {
        let center = UNUserNotificationCenter.current()
        let identifiers = [PauseNotice.pausedIdentifier, PauseNotice.failedIdentifier]
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    /// Отдать запрос системе и сказать в лог, чем это кончилось.
    ///
    /// Молчание `add` — главная причина, по которой такие уведомления «не
    /// приходят»: отказ (нет разрешения, пустой триггер) виден только в
    /// обработчике ошибки.
    private static func post(_ notice: PauseNotice) {
        let content = UNMutableNotificationContent()
        content.title = coreText(notice.title)
        content.body = coreText(notice.body)
        // Пауза — справка о состоянии, поэтому без звука. Неудача — событие:
        // о ней и звук уместен.
        content.sound = notice.isCritical ? .default : nil
        content.threadIdentifier = "stead.pause"
        let request = UNNotificationRequest(
            identifier: notice.identifier,
            content: content,
            // Минимальная задержка: `UNTimeIntervalNotificationTrigger` не
            // принимает ноль. Приложение к этому моменту уже уходит в фон, и
            // запрос должен сработать сам, даже если процесс усыпят.
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        )
        let identifier = notice.identifier
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                notifyLog.error("add \(identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
            } else {
                notifyLog.notice("posted \(identifier, privacy: .public)")
            }
        }
    }
}

/// Показ уведомлений, пришедших в тот момент, когда приложение ещё считает
/// себя на экране.
///
/// Запрос ставится за секунду до ухода в фон, и переход `.inactive` →
/// `.background` занимает столько же. Без делегата iOS выбрасывает такое
/// уведомление целиком — вместе с обещанием, что Docker стоит на паузе.
/// Показываем только свои сообщения: чужих у Stead нет.
final class PauseNotificationPresenter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = PauseNotificationPresenter()

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let identifier = notification.request.identifier
        guard identifier == PauseNotice.pausedIdentifier
            || identifier == PauseNotice.failedIdentifier
        else { return [] }
        return [.banner, .list]
    }
}

