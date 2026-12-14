// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что приложение обязано знать о среде, прежде чем разрешать операции.
///
/// Владелец: «запустили приложение, пока ничего делать не можем; как только
/// получили всю информацию о текущем состоянии Docker, образов, контейнеров и
/// т.д. — тогда уже можем работать». Пока идёт восстановление и сбор этих
/// фактов, кнопки «Запустить/Остановить/Удалить/Создать» недоступны.
public enum StateFact: String, Equatable, Hashable, Sendable, CaseIterable {
    /// Демон ответил на `/version`.
    case daemon
    /// Список контейнеров прочитан.
    case containers
    /// Список образов прочитан.
    case images
    /// Очередь импорта и загрузок известна.
    case imports
    /// Активные операции учтены.
    case operations

    public var message: LocalizedMessage {
        switch self {
        case .daemon: return .text("state.fact.daemon")
        case .containers: return .text("state.fact.containers")
        case .images: return .text("state.fact.images")
        case .imports: return .text("state.fact.imports")
        case .operations: return .text("state.fact.operations")
        }
    }
}

/// Чем занято приложение при открытии: возврат из паузы или холодный старт.
public enum RecoveryEntry: String, Equatable, Sendable, CaseIterable {
    /// Гость стоял на паузе после фона — снимаем паузу и ждём демон.
    case resumeFromPause
    /// Гостя нет — поднимаем движок с нуля (или из снимка).
    case coldBoot
    /// Восстановление из файла состояния.
    case restoreSnapshot

    public var message: LocalizedMessage {
        switch self {
        case .resumeFromPause: return .text("state.gate.phase.resume")
        case .coldBoot: return .text("state.gate.phase.cold")
        case .restoreSnapshot: return .text("state.gate.phase.restore")
        }
    }
}

/// Шлюз готовности: один вход в восстановление и сбор состояния до конца.
///
/// Правила, проверяемые тестами, а не глазами на устройстве:
///
/// 1. Вход в восстановление один: пока шлюз закрыт, второй `beginEntry`
///    отвергается (никаких «возврат из паузы» параллельно с «запуск по
///    нажатию»).
/// 2. Шлюз закрывается только тогда, когда собраны **все** факты: статус
///    демона, контейнеры, образы, очередь импорта/загрузок, активные операции.
/// 3. Пока шлюз закрыт, операции запрещены: нажатие не запускает второй подъём,
///    а получает подсказку «идёт восстановление, подождите».
public struct ReadinessGate: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Обычный режим: шлюз открыт, операции разрешены.
        case open
        /// Идёт восстановление (возврат из паузы или холодный старт).
        case recovering(RecoveryEntry)
        /// Восстановление кончилось, собираем состояние; в `remaining` — чего
        /// ещё не хватает.
        case collecting(remaining: Set<StateFact>)

        public var isBlocking: Bool {
            if case .open = self { return false }
            return true
        }
    }

    public private(set) var phase: Phase = .open
    /// Сколько раз входили в восстановление за жизнь шлюза (одно открытие
    /// приложения).
    public private(set) var entries = 0

    public init() {}

    /// Закрывает шлюз на время восстановления.
    ///
    /// - Returns: `true` — вход принят; `false` — шлюз уже закрыт, второй вход
    ///   не начинается (в журнал идёт «запуск отложен: идёт восстановление»).
    @discardableResult
    public mutating func beginEntry(_ entry: RecoveryEntry) -> Bool {
        guard !phase.isBlocking else { return false }
        phase = .recovering(entry)
        entries += 1
        return true
    }

    /// Переходит к сбору состояния. Собирать нечего (`facts` пуст) — шлюз
    /// сразу открывается.
    @discardableResult
    public mutating func startCollecting(
        facts: Set<StateFact> = Set(StateFact.allCases)
    ) -> Bool {
        guard phase.isBlocking else { return false }
        if facts.isEmpty {
            phase = .open
        } else {
            phase = .collecting(remaining: facts)
        }
        return true
    }

    /// Отмечает собранный факт. Когда собран последний — шлюз открывается.
    @discardableResult
    public mutating func collect(_ fact: StateFact) -> Bool {
        guard case .collecting(var remaining) = phase else { return false }
        guard remaining.remove(fact) != nil else { return false }
        phase = remaining.isEmpty ? .open : .collecting(remaining: remaining)
        return true
    }

    /// Закрывает шлюз аварийно (отказ среды, остановка): интерфейс не должен
    /// застрять в «Получаю состояние…» навсегда.
    public mutating func finish() {
        phase = .open
    }

    /// Шлюз закрыт: операции недоступны.
    public var isBlocked: Bool { phase.isBlocking }

    /// Шлюз открыт: «Запустить/Остановить/Удалить/Создать» разрешены.
    public var allowsOperations: Bool { !phase.isBlocking }

    /// Идёт именно сбор состояния (а не ожидание восстановления).
    public var isCollecting: Bool {
        if case .collecting = phase { return true }
        return false
    }

    /// Чего ещё не хватает для открытия шлюза.
    public var remainingFacts: Set<StateFact> {
        if case .collecting(let remaining) = phase { return remaining }
        return []
    }

    /// Этап для индикатора: что именно происходит.
    public var phaseTitle: LocalizedMessage {
        switch phase {
        case .open:
            return .text("state.gate.phase.collecting")
        case .recovering(let entry):
            return entry.message
        case .collecting:
            return .text("state.gate.phase.collecting")
        }
    }

    /// Полная строка индикатора: «Получаю состояние… (этап)».
    public var statusTitle: LocalizedMessage {
        LocalizedMessage("engine.status.collecting.phase", .message(phaseTitle))
    }

    /// Короткая строка для панели навигации.
    public static var stripTitle: LocalizedMessage {
        .text("engine.status.collecting")
    }

    /// Почему нажатие на «Запустить» сейчас ничего не сделает.
    public static var blockedOperationMessage: LocalizedMessage {
        .text("start.blocked.restoring")
    }
}
