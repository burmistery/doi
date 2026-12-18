// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors
//
// Отметка «был на первой версии»: даёт право на подарочную иконку SteadFirst.
// Правило маркетинга 19.12: отметка ставится один раз при первом запуске, если
// дата запуска не позже `firstVersionWindowEnd` (константа в SteadConfig,
// проставляется при отправке сборки в App Store = дата публикации + календарный
// месяц). Fail closed: константа пустая или неверная — отметка не ставится.

import Foundation

public enum FirstVersionBadge {
    /// Ключ в UserDefaults (локальная копия отметки).
    public static let localDefaultsKey = "stead.firstVersion"
    /// Ключ в iCloud key-value (NSUbiquitousKeyValueStore), чтобы отметка
    /// пережила удаление приложения и перешла на другое устройство Apple ID.
    public static let iCloudKey = "stead.firstVersion"

    /// Конец окна из строки «YYYY-MM-DD» (начало дня по локальному календарю).
    /// Пустая или неверная строка — nil (fail closed).
    public static func windowEndDate(_ raw: String, calendar: Calendar = .current) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = 12 // полдень, чтобы не зависеть от перехода на летнее время
        let cal = calendar
        guard let date = cal.date(from: components) else { return nil }
        let check = cal.dateComponents([.year, .month, .day], from: date)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        return cal.startOfDay(for: date)
    }

    /// Открыто ли окно первой версии на дату `now`. Пустая/неверная константа
    /// или дата запуска позже конца окна — false.
    public static func isWindowOpen(now: Date = Date(), windowEndRaw: String, calendar: Calendar = .current) -> Bool {
        guard let end = windowEndDate(windowEndRaw, calendar: calendar) else { return false }
        return calendar.startOfDay(for: now) <= end
    }

    /// Нужно ли поставить отметку при запуске. Уже поставленная отметка не
    /// снимается никогда; fail closed при отсутствии/ошибке константы.
    public static func shouldMark(
        now: Date = Date(),
        windowEndRaw: String,
        alreadyMarked: Bool = false,
        calendar: Calendar = .current
    ) -> Bool {
        if alreadyMarked { return false }
        return isWindowOpen(now: now, windowEndRaw: windowEndRaw, calendar: calendar)
    }
}
