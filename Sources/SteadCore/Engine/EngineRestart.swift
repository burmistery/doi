// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Каким путём идти кнопке «Перезапустить среду» из состояния `failed`.
///
/// Путей два, и они не равнозначны:
///
/// - движок жив (встала загрузка, гость завис, среда на паузе) — горячая
///   перезагрузка `system_reset` + `cont`: тот же QEMU, тот же образ;
/// - движок завершился — остановка с **выгрузкой библиотеки** и новый запуск.
///   Второй `qemu_init` в том же образе библиотеки зовёт `abort()` («ran out of
///   space in drive_config_groups»: статические таблицы QEMU рассчитаны на один
///   запуск, крэши 13.12 12:26 и 12:29), поэтому выгрузка не украшение, а
///   условие запуска. Если она не удалась, запуск честно откажет —
///   ``BootFailure/Kind/restartBlocked``.
///
/// Отдельный тип, а не `if` в модели экрана: это решение проверяется тестом, и
/// по нему же пишется строка журнала — в разборе прогона видно, каким путём
/// пошёл перезапуск.
public enum EngineRestart: Equatable, Sendable {
    /// Что делать с движком.
    public enum Plan: Equatable, Sendable {
        /// Движок жив: перезагружаем гостя, не пересоздавая QEMU.
        case resetGuest
        /// Движка нет: останавливаем (это выгружает библиотеку) и запускаем заново.
        case coldStart
    }

    /// `alive` — ответ движка: `true` жив, `false` завершился, `nil` — ещё не
    /// запускался. Мёртвый движок и незапущенный — один и тот же путь:
    /// `qemu_init` в этом процессе ещё не звался, запускать можно.
    public static func plan(alive: Bool?) -> Plan {
        alive == true ? .resetGuest : .coldStart
    }

    /// Строка журнала запуска: по ней видно, каким путём пошёл перезапуск.
    public static func journalLine(for plan: Plan) -> String {
        switch plan {
        case .resetGuest:
            return "перезапуск: гость перезагружен (system_reset)"
        case .coldStart:
            return "перезапуск: движок запускается заново"
        }
    }
}
