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
/// Изоляции нет намеренно: здесь только `UserDefaults` и `UNUserNotificationCenter`,
/// оба потоко-безопасны, а значение читается ещё и из инициализатора
/// представления, где главный актор не гарантирован.
enum PauseNotifier {
    private static let enabledKey = "notify.pause.enabled"
    private static let identifier = "stead.pause"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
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

    /// Поставить уведомление о приостановке: один вызов на переход в фон.
    static func notifyPaused(serviceCount: Int) {
        guard isEnabled, serviceCount > 0 else { return }
        let content = UNMutableNotificationContent()
        content.title = "Docker приостановлен"
        if serviceCount == 1 {
            content.body = "Контейнер остановился, пока Stead в фоне. Вернись в приложение, чтобы он заработал."
        } else {
            content.body = "Остановилось контейнеров: \(serviceCount). Вернись в приложение, чтобы они заработали."
        }
        // Звука нет: это справка о состоянии, а не событие.
        content.sound = nil
        let request = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        )
        UNUserNotificationCenter.current().add(request)
    }

    /// Убирает уведомление, когда среда снова работает: старых сообщений на
    /// экране блокировки быть не должно.
    static func clear() {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
    }
}
