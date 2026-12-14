// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Состояние контейнера словами — то, что читает VoiceOver.
///
/// Почему отдельный тип, а не строка в карточке: слова состояния проверяются
/// тестом. Красная точка и зелёная рамка незрячему не говорят ничего, а «упал»,
/// «остановлен», «запускается…» — говорят. Пока эта логика жила в `View`, её
/// единственной проверкой был взгляд на телефон.
public enum ContainerStatusSpeech {
    /// Всё, что карточка знает о контейнере. Без SwiftUI: собирается в тесте
    /// руками, без модели и без устройства.
    public struct Facts: Equatable, Sendable {
        public var state: ContainerStatus?
        /// У контейнера есть сервис в каталоге. У «сироты» ни запуска, ни логов,
        /// только удаление — и состояние звучит иначе.
        public var hasService: Bool
        /// Остановка уже идёт: второе нажатие добивает контейнер.
        public var stopping: Bool
        /// Текст фазы действия («запуск…», «останавливаю…»), пока оно идёт.
        public var phase: String?
        /// Среда приостановлена системой, и демон этого ещё не опроверг.
        public var suspended: Bool
        /// Порт уже отвечает. `false` при запущенном контейнере — «запускается…»,
        /// а не «работает»: обещать готовность раньше времени дороже, чем
        /// показать правду лишние две секунды.
        public var reachable: Bool
        /// Порт на хосте — его называют в подписи, если он есть.
        public var hostPort: Int?
        /// Запуск не удался: карточка предлагает лечение, а состояние говорит
        /// словами, а не только красной рамкой.
        public var failed: Bool
        /// Идёт лечение — пересоздание или сброс состояния.
        public var recovering: Bool

        public init(
            state: ContainerStatus? = nil,
            hasService: Bool = true,
            stopping: Bool = false,
            phase: String? = nil,
            suspended: Bool = false,
            reachable: Bool = true,
            hostPort: Int? = nil,
            failed: Bool = false,
            recovering: Bool = false
        ) {
            self.state = state
            self.hasService = hasService
            self.stopping = stopping
            self.phase = phase
            self.suspended = suspended
            self.reachable = reachable
            self.hostPort = hostPort
            self.failed = failed
            self.recovering = recovering
        }
    }

    /// Состояние словами. Порядок веток — приоритет: фаза действия и остановка
    /// важнее того, что демон ответил секунду назад.
    public static func text(_ facts: Facts) -> String {
        if !facts.hasService {
            return facts.state?.isRunning == true ? "работает без сервиса" : "остановлен"
        }
        if facts.stopping { return "останавливаю…" }
        if let phase = facts.phase { return phase }
        if facts.recovering { return "пересоздаю…" }
        if facts.failed { return "не удалось запустить" }
        if facts.suspended { return "Docker на паузе" }
        if facts.state?.isRunning == true, !facts.reachable { return "запускается…" }
        guard let state = facts.state else { return "остановлен" }
        switch state {
        case .running:
            guard let port = facts.hostPort else { return "работает" }
            return "порт \(port) · работает"
        case .restarting: return "перезапускается"
        case .paused: return "на паузе"
        case .created, .exited: return "остановлен"
        case .removing: return "удаляется"
        case .dead: return "упал"
        }
    }

    /// Одна связная подпись карточки: имя, состояние, образ и параметры.
    ///
    /// VoiceOver обходит карточку одним элементом — иначе незрячий слышит
    /// «Кнопка, Кнопка, Кнопка» и не знает, к какому контейнеру они относятся.
    public static func cardLabel(
        name: String,
        status: String,
        detail: String?,
        options: String?,
        selected: Bool?
    ) -> String {
        var parts = ["\(name), \(status)"]
        if let detail, !detail.isEmpty { parts.append(detail) }
        if let options, !options.isEmpty { parts.append(options) }
        if let selected { parts.append(selected ? "выбран" : "не выбран") }
        return parts.joined(separator: ". ")
    }
}
