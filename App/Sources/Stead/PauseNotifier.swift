// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import UserNotifications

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

    /// Запрос разрешения. Если пользователь отказал, тумблер возвращается в
    /// выключенное состояние: обещать уведомления, которых не будет, нельзя.
    static func requestAuthorization() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        if !granted { isEnabled = false }
        return granted
    }

    /// Поставить уведомление о приостановке: один вызов на переход в фон.
    static func notifyPaused(serviceCount: Int) {
        guard isEnabled, serviceCount > 0 else { return }
        let content = UNMutableNotificationContent()
        content.title = "Среда приостановлена"
        if serviceCount == 1 {
            content.body = "Сервис остановился, пока Stead в фоне. Вернись в приложение, чтобы он заработал."
        } else {
            content.body = "Остановилось сервисов: \(serviceCount). Вернись в приложение, чтобы они заработали."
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
