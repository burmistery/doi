// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Можно ли сейчас запускать контейнер, и если нет — почему.
///
/// Docker одна на приложение: пока `dockerd` не ответил, «Запустить» в карточке
/// нечего делать — запрос уходит в никуда. Раньше неактивность была молчаливой
/// («нажал — ничего не произошло»), а причина висела на самой карточке строкой
/// «среда загружается · 42 с». Секунды подъёма среды с карточек убраны (их
/// показывает баннер над списком), а причина неактивности приходит к кнопке
/// короткой подсказкой — слова подбираются здесь, чтобы карточка не выдумывала
/// свой текст на каждое состояние.
///
/// Docker выключенный — не запрет: он поднимается вместе с первым контейнером
/// (`EngineDemand`), поэтому `.stopped` разрешает запуск.
public enum StartBlock: Equatable, Sendable {
    /// Среда готова: кнопка активна.
    case allowed
    /// Среда поднимается.
    case starting
    /// Среда на паузе.
    case paused
    /// Среда не поднялась: причина — в баннере над списком.
    case failed
    /// Идёт восстановление и сбор состояния (шлюз готовности закрыт).
    case restoring

    public static func of(_ state: EngineState, syncing: Bool = false) -> StartBlock {
        if syncing { return .restoring }
        switch state {
        case .ready: return .allowed
        case .preparing, .booting: return .starting
        case .paused: return .paused
        case .failed: return .failed
        // Docker по требованию: выключенный движок не запрет, а повод поднять
        // его вместе с первым контейнером (`EngineDemand`). Кнопка активна —
        // иначе человек видел бы серую кнопку и не знал, как начать.
        case .stopped: return .allowed
        }
    }

    /// Кнопка активна у готовой среды и у выключенной: её нажатие поднимает
    /// Docker.
    public var isAllowed: Bool { self == .allowed }

    /// Короткая причина, почему кнопка серая. `nil` — кнопка активна и
    /// объяснять нечего.
    ///
    /// Это же слово уходит в `accessibilityHint`: незрячий пользователь не
    /// видит серый цвет и обязан узнать причину на слух.
    public var hint: String? {
        switch self {
        case .allowed: return nil
        case .starting: return "Docker загружается"
        case .paused: return "Docker на паузе"
        case .failed: return "Docker не запустился"
        case .restoring: return Self.restoringHint
        }
    }

    /// Подсказка кнопки, пока шлюз готовности закрыт: «идёт восстановление,
    /// подождите». Та же фраза — в тосте, когда нажатие всё же дошло до модели.
    public static let restoringHint = "идёт восстановление, подождите"
}
