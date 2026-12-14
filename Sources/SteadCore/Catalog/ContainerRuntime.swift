// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Фактическое состояние контейнера сервиса — то, что человек видит в
/// настройках.
///
/// Отдельный тип, а не `Bool`: «сервис когда-то запускали» и «контейнер жив
/// сейчас» — разные вопросы. Раньше настройки показывали «запущен» для
/// остановленного контейнера, потому что отвечали на первый из них.
public enum ContainerRuntimeState: String, Equatable, Sendable {
    case running
    case stopped
    /// Движок не готов или снимок гостя ещё не прочитан: честнее сказать
    /// «неизвестно», чем угадать.
    case unknown

    /// Подпись состояния на карточке: ключ каталога, а не слово.
    ///
    /// Слово выбирает приложение (`coreText(...)`): ядро не знает языка.
    public var title: LocalizedMessage {
        switch self {
        case .running: return .text("state.running.word")
        case .stopped: return .text("state.not.running.word")
        case .unknown: return .text("state.unknown.word")
        }
    }

    /// Настройки остановленного контейнера править можно: значения сохраняются
    /// и применятся при следующем запуске (контейнер будет пересоздан).
    ///
    /// У запущенного — нельзя, и это не запрет ради запрета: docker не меняет
    /// конфигурацию живого контейнера, а пересоздание стёрло бы его состояние
    /// без спроса. Неизвестное состояние не повод запрещать: значение всё равно
    /// попадёт в тело запроса при запуске.
    public var allowsSettingsEdit: Bool {
        self != .running
    }
}

public enum ContainerRuntime {
    /// Ответ на вопрос «что с контейнером» по снимку гостя.
    ///
    /// - Parameters:
    ///   - engineReady: движок готов отвечать (иначе состояние неизвестно).
    ///   - containerExists: у сервиса есть контейнер в снимке.
    ///   - containerIsRunning: этот контейнер сейчас работает.
    public static func state(
        engineReady: Bool,
        containerExists: Bool,
        containerIsRunning: Bool
    ) -> ContainerRuntimeState {
        guard engineReady else { return .unknown }
        guard containerExists else { return .stopped }
        return containerIsRunning ? .running : .stopped
    }
}
