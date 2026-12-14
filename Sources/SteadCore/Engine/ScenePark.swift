// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Правило «что делать с гостем при смене фазы сцены».
///
/// Сторож iOS убил приложение за неотрисованный за 10 с кадр (`0x8BADF00D`,
/// `WatchdogEvent: scene-update`) 13.12 в 00:40, когда гость продолжал жечь
/// CPU в фоне: телефон дошёл до `Thermal State: serious`, а снимок сцены при
/// уходе в фон встал в `CA::Transaction::commit`. Снимок сцены делается **до**
/// того, как приложению приходит `scenePhase == .background`, поэтому пауза
/// только на `.background` уже не успевает — гостя надо останавливать на
/// `.inactive`, первом признаке того, что приложение теряет экран.
///
/// Пауза на `.inactive` не должна быть разрушительной: заглянул в Пункт
/// управления — и вернулся. Поэтому выгружать гостя (теряя запущенные
/// контейнеры) можно только в фоне, где ждать возврата некому.
public struct ScenePark: Equatable, Sendable {
    /// Фаза сцены в тех терминах, которые нужны правилу.
    public enum Phase: String, Equatable, Sendable {
        case active
        case inactive
        case background
    }

    /// Что уже сделали с гостем при уходе с экрана.
    public enum Park: String, Equatable, Sendable {
        case none
        case paused
        case unloaded
    }

    public enum Action: Equatable, Sendable {
        case none
        /// Остановить VCPU. `unloadIfItFails` — выгружать ли гостя, если пауза
        /// не удалась: в фоне да (CPU важнее контейнеров), в `.inactive` нет.
        case pause(unloadIfItFails: Bool)
        case resume
        case restart
    }

    public static func action(phase: Phase, guest: EngineState, parked: Park) -> Action {
        switch phase {
        case .inactive:
            // `.preparing` не трогаем: в этот момент `host.start` ещё ждёт
            // готовности гостя, и пауза превращает загрузку в ложную ошибку.
            guard parked == .none, guest.canPark else { return .none }
            return .pause(unloadIfItFails: false)
        case .background:
            switch parked {
            case .paused, .unloaded:
                return .none
            case .none:
                guard guest.canPark else { return .none }
                return .pause(unloadIfItFails: true)
            }
        case .active:
            switch parked {
            case .paused:
                return .resume
            case .unloaded:
                return .restart
            case .none:
                return .none
            }
        }
    }
}

extension EngineState {
    /// Гость поднят настолько, что пауза имеет смысл и безопасна.
    ///
    /// Только `.ready`. Загрузку на паузу не ставим: в запуске #118 пауза
    /// посреди подъёма (12:02:37, `.booting`) дала второй `OpenRC is starting
    /// up` (12:03:02) сразу после возврата — пауза → `cont` перезапустил гостя,
    /// а не продолжил его. Пока движок не готов, пауза экономит немного CPU
    /// и ломает загрузку, а `.preparing` к тому же ждёт готовности гостя в
    /// `host.start`, где пауза — ложная ошибка старта.
    public var canPark: Bool {
        self == .ready
    }

    /// Гость ещё загружается: пауза сейчас недопустима, и это видно в журнале.
    public var isBooting: Bool {
        self == .preparing || self == .booting
    }
}
