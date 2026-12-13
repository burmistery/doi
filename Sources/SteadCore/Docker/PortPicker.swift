// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Подбор порта на телефоне — только арифметика, без запросов к движку.
///
/// Раньше на каждое нажатие в поле порта приложение спрашивало у демона список
/// контейнеров (запрос через сеть гостя), и на «80» это выглядело как «слишком
/// долго ищет свободные порты». Здесь занятость приходит готовым множеством из
/// снимка контейнеров: ответ — единицы микросекунд, и его видно сразу.
///
/// Правило: сначала тот же номер (`80` → `80:80`), иначе **ближайший** свободный
/// — вверх на один, вниз на один, и так далее. Так «занят 80» даёт 81 или 79, а
/// не случайный порт из пула.
public enum PortPicker {
    /// Порты, которые вообще можно публиковать.
    public static let validPorts = 1...65_535

    /// Свободный порт: `preferred`, если он свободен, иначе ближайший к нему.
    ///
    /// `searchRadius` ограничивает поиск, чтобы даже полностью занятый диапазон
    /// отвечал мгновенно: ответ `nil` значит «рядом свободного нет» — вызывающий
    /// берёт далёкий порт из пула.
    public static func nearestFree(
        preferred: Int,
        taken: Set<Int>,
        range: ClosedRange<Int> = validPorts,
        searchRadius: Int = 4096
    ) -> Int? {
        // Номер вне диапазона (например, 79 при пуле 8000–8010) — начинаем от
        // ближней границы: иначе поиск ушёл бы наружу и вернул «нет свободных».
        let anchor = min(max(preferred, range.lowerBound), range.upperBound)
        if !taken.contains(anchor) {
            return anchor
        }
        guard searchRadius > 0 else { return nil }
        var distance = 1
        while distance <= searchRadius {
            let up = anchor + distance
            if up <= range.upperBound, !taken.contains(up) {
                return up
            }
            let down = anchor - distance
            if down >= range.lowerBound, !taken.contains(down) {
                return down
            }
            distance += 1
        }
        return nil
    }
}
