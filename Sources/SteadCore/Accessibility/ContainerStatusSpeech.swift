// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Состояние контейнера словами — то, что читает VoiceOver.
///
/// Почему отдельный тип, а не строка в карточке: слова состояния проверяются
/// тестом. Красная точка и зелёная рамка незрячему не говорят ничего, а «упал»,
/// «остановлен», «запускается…» — говорят. Пока эта логика жила в `View`, её
/// единственной проверкой был взгляд на телефон.
///
/// Текста здесь нет: ядро отдаёт ``LocalizedMessage`` — ключ каталога и
/// аргументы, как и остальные сообщения ядра. Так один и тот же код говорит
/// по-русски и по-английски, а тест сравнивает ключи, а не формулировку.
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

        public init(
            state: ContainerStatus? = nil,
            hasService: Bool = true,
            stopping: Bool = false,
            suspended: Bool = false,
            reachable: Bool = true,
            hostPort: Int? = nil,
            failed: Bool = false
        ) {
            self.state = state
            self.hasService = hasService
            self.stopping = stopping
            self.suspended = suspended
            self.reachable = reachable
            self.hostPort = hostPort
            self.failed = failed
        }
    }

    /// Состояние словами. Порядок веток — приоритет: остановка важнее того, что
    /// демон ответил секунду назад, отказ — важнее прошлого состояния.
    ///
    /// Фазы действий («запуск…», «пересоздаю…») сюда не входят: это слова
    /// экрана, а не состояние из Docker. Карточка складывает их сама.
    public static func message(_ facts: Facts) -> LocalizedMessage {
        if !facts.hasService {
            return .text(facts.state?.isRunning == true ? "card.status.runningWithoutService" : "card.status.stopped")
        }
        if facts.stopping { return .text("card.status.stopping") }
        if facts.failed { return .text("card.status.startFailed") }
        if facts.suspended { return .text("card.status.dockerPaused") }
        if facts.state?.isRunning == true, !facts.reachable { return .text("card.status.starting") }
        guard let state = facts.state else { return .text("card.status.stopped") }
        switch state {
        case .running:
            guard let port = facts.hostPort else { return .text("card.status.running") }
            return LocalizedMessage("card.status.runningPort", .text(String(port)))
        case .restarting: return .text("card.status.restarting")
        case .paused: return .text("card.status.paused")
        case .created, .exited: return .text("card.status.stopped")
        case .removing: return .text("card.status.removing")
        case .dead: return .text("card.status.dead")
        }
    }

    /// Одна связная подпись карточки: имя, состояние, образ и параметры.
    ///
    /// VoiceOver обходит карточку одним элементом — иначе незрячий слышит
    /// «Кнопка, Кнопка, Кнопка» и не знает, к какому контейнеру они относятся.
    /// Слова состояния и признак выбранности приходят готовыми: их переводит
    /// каталог, а не ядро.
    public static func cardLabel(
        name: String,
        status: String,
        detail: String?,
        options: String?,
        selectedWord: String?
    ) -> String {
        var parts = ["\(name), \(status)"]
        if let detail, !detail.isEmpty { parts.append(detail) }
        if let options, !options.isEmpty { parts.append(options) }
        if let selectedWord { parts.append(selectedWord) }
        return parts.joined(separator: ". ")
    }
}
