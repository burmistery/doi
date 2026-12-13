// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Окно, из которого нажали «Перезапустить».
///
/// Кнопка живёт в трёх местах: экран «Состояние», «Настройки» → «Среда» и баннер
/// отказа над списком контейнеров. Источник нужен только журналу: ответ на
/// нажатие от окна не зависит — иначе у одной кнопки появляется своя ветка
/// логики, которая однажды перестаёт работать (`t_d3dafdd1`: на «Состоянии»
/// кнопка была заблокирована флагом распаковки, а баннер в это же время работал).
public enum RestartSource: String, Sendable, CaseIterable {
    /// Экран «Состояние» (`LogScreens.swift`, `StateFactsView`).
    case statusWindow
    /// Баннер «Среда не запустилась» над списком контейнеров (`Views.swift`).
    case failureBanner
    /// «Настройки» → «Среда» (`Views.swift`, `SettingsView`).
    case settings

    /// Подпись для журнала запуска: видно, откуда пришло нажатие.
    public var label: String {
        switch self {
        case .statusWindow: return "окно состояния"
        case .failureBanner: return "баннер отказа"
        case .settings: return "настройки"
        }
    }
}

/// Почему перезапуск не начался. Текст человеческий: что случилось и что делать.
public enum RestartRefusal: String, Sendable, Equatable, Hashable {
    /// Движок уже запускался в этом процессе и умер: второй `qemu_init` зовёт abort().
    case engineDead
    /// Среда распаковывается: запуск движка поверх распаковки писал бы в тот же образ.
    case environmentPreparing

    public var message: String {
        switch self {
        case .engineDead:
            return "Движок среды завершился. Закройте приложение и откройте заново — только так среда поднимется снова."
        case .environmentPreparing:
            return "Среда ещё распаковывается — перезапуск станет доступен, когда подготовка закончится."
        }
    }
}

/// Что делать по нажатию «Перезапустить».
public enum RestartDecision: Equatable, Sendable, Hashable {
    /// Перезапуск уже идёт: второе нажатие не запускает второй.
    case alreadyRunning
    /// Живой движок: сброс машины (`system_reset` + `cont`), без нового `qemu_init`.
    case resetGuest
    /// Движок в этом процессе ещё не заводился: остановить и пройти путь запуска.
    case coldStart
    /// Не начинать: причина словами.
    case refuse(RestartRefusal)
}

/// Одно правило перезапуска среды на все окна.
///
/// Держит две вещи, которые легко развести по разным кнопкам: ответ на нажатие
/// (``decision(liveness:preparing:)``) и признак «перезапуск уже идёт»
/// (``begin()``/``finish()``). Второе нажатие из любого окна возвращает `false`
/// и не плодит второй перезапуск.
public struct EngineRestart: Sendable {
    /// Что известно о процессе движка на момент нажатия.
    public struct Liveness: Equatable, Sendable {
        /// Движок уже загружался в этом процессе приложения.
        public var everStarted: Bool
        /// Жив ли он сейчас; `nil` — ещё не запускали.
        public var alive: Bool?

        public init(everStarted: Bool, alive: Bool?) {
            self.everStarted = everStarted
            self.alive = alive
        }
    }

    /// Идёт перезапуск: по этому признаку кнопки всех окон показывают
    /// «перезапускаю…» и не принимают второе нажатие.
    public private(set) var isInFlight = false

    public init() {}

    /// Ответ на нажатие. Источник нажатия сюда не передаётся намеренно: окон
    /// три, а путь один — иначе расхождение и появляется.
    public static func decision(liveness: Liveness, preparing: Bool) -> RestartDecision {
        if preparing { return .refuse(.environmentPreparing) }
        if liveness.everStarted, liveness.alive != true {
            return .refuse(.engineDead)
        }
        if liveness.alive == true { return .resetGuest }
        return .coldStart
    }

    /// Переход состояния, который даёт решение. Тест сверяет по нему окна:
    /// нажатие в «Состоянии» и в баннере обязано вести в одно и то же.
    public static func resultingState(
        for decision: RestartDecision,
        from state: EngineState
    ) -> EngineState {
        switch decision {
        case .alreadyRunning, .refuse:
            return state
        case .resetGuest:
            // Сброс живого гостя: среда сразу снова поднимается и ждёт демона.
            return .booting
        case .coldStart:
            // Холодный путь начинается с подготовки — той же, что при первом запуске.
            return .preparing
        }
    }

    /// Занимает перезапуск. `false` — он уже идёт, второе нажатие ничего не делает.
    public mutating func begin() -> Bool {
        guard !isInFlight else { return false }
        isInFlight = true
        return true
    }

    public mutating func finish() {
        isInFlight = false
    }

    /// Подпись кнопки: во время перезапуска она говорит, что происходит.
    public static func buttonTitle(_ idle: String, inFlight: Bool) -> String {
        inFlight ? "Перезапускаю…" : idle
    }
}
