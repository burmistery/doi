// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Можно ли сейчас запускать контейнер, и если нет — почему.
///
/// Среда одна на приложение: пока `dockerd` не ответил, «Запустить» в карточке
/// нечего делать — запрос уходит в никуда. Раньше неактивность была молчаливой
/// («нажал — ничего не произошло»), а причина висела на самой карточке строкой
/// «среда загружается · 42 с». Секунды подъёма среды с карточек убраны (их
/// показывает баннер над списком), а причина неактивности приходит к кнопке
/// короткой подсказкой — слова подбираются здесь, чтобы карточка не выдумывала
/// свой текст на каждое состояние.
public enum StartBlock: Equatable, Sendable {
    /// Среда готова: кнопка активна.
    case allowed
    /// Среда поднимается.
    case starting
    /// Среда на паузе.
    case paused
    /// Среда не поднялась: причина — в баннере над списком.
    case failed
    /// Среда остановлена: запускать пока нечего.
    case idle

    public static func of(_ state: EngineState) -> StartBlock {
        switch state {
        case .ready: return .allowed
        case .preparing, .booting: return .starting
        case .paused: return .paused
        case .failed: return .failed
        case .stopped: return .idle
        }
    }

    /// Кнопка активна только у готовой среды.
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
        case .idle: return "Пока Docker не готов"
        }
    }
}
