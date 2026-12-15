// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Этап операции запуска контейнера.
///
/// Один словарь на карточку, строку статуса и журнал: «скачиваю 120 из 377 МБ»
/// и «импортирую» — это состояния одной операции, а не отдельные подсказки
/// разных экранов. Слова живут в каталоге (`start.stage.*`), поэтому этап
/// переводится вместе с остальным интерфейсом.
public enum StartStage: Equatable, Sendable {
    /// Ждёт своей очереди пакетного запуска.
    case queued
    /// Поднимает движок (Docker по требованию).
    case engine
    /// Получает манифест и проверяет digest образа в реестре.
    case digest
    /// Качает слои: сколько уже скачано и сколько всего.
    case downloading(downloaded: Int64, total: Int64)
    /// Распаковывает скачанные слои.
    case extracting
    /// Проверяет целостность скачанного.
    case verifying
    /// Сохраняет образ в хранилище iPhone.
    case saving
    /// Импортирует образ в Docker (`docker load`).
    case importing
    /// Создаёт контейнер в госте.
    case creating
    /// Запускает контейнер.
    case starting
    /// Ждёт, пока сервис внутри контейнера начнёт отвечать.
    case waiting

    /// Подпись этапа для строки рядом с кнопкой.
    public var message: LocalizedMessage {
        switch self {
        case .queued: return .text("start.stage.queued")
        case .engine: return .text("start.stage.engine")
        case .digest: return .text("start.stage.digest")
        case .downloading(let downloaded, let total):
            if total > 0 {
                return LocalizedMessage(
                    "start.stage.downloading",
                    .message(DownloadStatus.megabytes(downloaded)),
                    .message(DownloadStatus.megabytes(total))
                )
            }
            return LocalizedMessage(
                "start.stage.downloading.unknown",
                .message(DownloadStatus.megabytes(downloaded))
            )
        case .extracting: return .text("start.stage.extracting")
        case .verifying: return .text("start.stage.verifying")
        case .saving: return .text("start.stage.saving")
        case .importing: return .text("start.stage.importing")
        case .creating: return .text("start.stage.creating")
        case .starting: return .text("start.stage.starting")
        case .waiting: return .text("start.stage.waiting")
        }
    }
}

/// Одна кнопка запуска: пока идёт любая операция, та же кнопка — «Отменить».
///
/// Раньше у запуска не было состояний: во время скачивания или создания
/// карточка показывала обычное «Запустить» (или просила подтверждения), и
/// отменить операцию из карточки было нельзя. Теперь кнопка — состояние
/// операции:
///
/// 1. `start` — покой, контейнер выключен: «Запустить»;
/// 2. `running(stage, since)` — идёт операция: «Отменить · 2:14», этап словами
///    рядом; нажатие посылает сигнал отмены;
/// 3. `cancelling(since)` — отмена запрошена, ждём, пока задача встанет:
///    «Отменяется…», кнопка не нажимается;
/// 4. `cancelled(at)` — итог `Запуск отменён`: кнопка снова «Запустить», через
///    ``cancelledGrace`` секунд итог сменяется обычным состоянием карточки.
///
/// Переходы — чистая функция от времени, поэтому проверяются без устройства и
/// без движка (`StartButtonTests`).
public enum StartButton: Equatable, Sendable {
    /// Покоящееся состояние: контейнер выключен, кнопка предлагает запуск.
    case start
    /// Идёт операция запуска с момента `since`.
    case running(stage: StartStage, since: Date)
    /// Человек нажал «Отменить», ждём остановки задачи.
    case cancelling(since: Date)
    /// Операция отменена; итог показывается `cancelledGrace` секунд.
    case cancelled(at: Date)

    /// Сколько секунд держится итог «Запуск отменён», прежде чем карточка
    /// вернётся к обычному состоянию. Недолго: сообщение об уже случившемся не
    /// должно висеть, но и пропасть мгновенно (человек не успеет прочитать).
    public static let cancelledGrace: TimeInterval = 4

    /// Что сделает нажатие по кнопке.
    public enum Action: Equatable, Sendable {
        case start
        case cancel
    }

    /// Ступень на момент `now`: итог отмены через ``cancelledGrace`` секунд
    /// снова становится обычным «Запустить».
    public func advanced(at now: Date) -> StartButton {
        guard case .cancelled(let at) = self,
              now.timeIntervalSince(at) >= Self.cancelledGrace else { return self }
        return .start
    }

    /// Нажимать ли кнопку сейчас: во время запроса отмены ждём задачу, а не
    /// посылаем второй сигнал.
    public var isEnabled: Bool {
        if case .cancelling = self { return false }
        return true
    }

    /// Операция запуска идёт прямо сейчас (включая запрос отмены).
    public var isActive: Bool {
        switch self {
        case .running, .cancelling: return true
        case .start, .cancelled: return false
        }
    }

    /// Отмена уже запрошена, итог ещё не получен.
    public var isCancelling: Bool {
        if case .cancelling = self { return true }
        return false
    }

    /// Итог отмены показан.
    public var isCancelled: Bool {
        if case .cancelled = self { return true }
        return false
    }

    /// Что сделает нажатие.
    public var action: Action {
        switch self {
        case .start, .cancelled: return .start
        case .running, .cancelling: return .cancel
        }
    }

    /// Подпись кнопки. Секундомер считается от `since`, поэтому цифра не
    /// зависит от того, как часто модель перечитывает состояние.
    public func title(at now: Date) -> LocalizedMessage {
        switch self {
        case .start, .cancelled:
            return .text("card.start")
        case .running(_, let since):
            return LocalizedMessage("start.title.cancel.timed", .text(Self.clock(since, now)))
        case .cancelling:
            return .text("start.title.cancelling")
        }
    }

    /// Строка рядом с кнопкой: этап операции, ход отмены или её итог.
    /// `nil` — говорить нечего (обычное состояние карточки).
    public func status(at now: Date) -> LocalizedMessage? {
        switch self {
        case .start:
            return nil
        case .running(let stage, _):
            return stage.message
        case .cancelling:
            return .text("start.status.cancelling")
        case .cancelled:
            return .text("start.status.cancelled")
        }
    }

    /// Значок кнопки: запуск или крестик отмены.
    public var symbol: String {
        switch self {
        case .start, .cancelled: return "play.circle.fill"
        case .running, .cancelling: return "xmark.circle.fill"
        }
    }

    /// Секундомер в виде `2:14`; после часа — `1:02:03`.
    public static func clock(_ since: Date, _ now: Date) -> String {
        DownloadStatus.clock(max(0, Int(now.timeIntervalSince(since))))
    }
}

/// Что именно нужно прервать по нажатию «Отменить».
///
/// Решение принимает состояние операции, а не экран: кнопка одна, но за ней
/// стоят разные механизмы — очередь пакетного запуска, задача `startService`,
/// скачивание образа или запись слоёв офлайн. Сигнал проверяется тестом для каждого
/// этапа (`StartOperationBoardTests`).
public enum StartCancelTarget: Equatable, Sendable {
    /// Убрать сервис из очереди пакетного запуска: задача ещё не начиналась.
    case queued
    /// Отменить задачу запуска (подъём движка, создание и старт контейнера).
    case launchTask
    /// Отменить скачивание образа.
    case download
    /// Отменить запись слоёв образа.
    case imageWrite
    /// Отменять нечего: операции нет или отмена уже запрошена.
    case none
}

/// Чем кончилась попытка запуска.
///
/// Если человек нажал «Отменить», а контейнер уже успел подняться, честный итог
/// один — «успел, запущен»: показывать «Запуск отменён» при работающем
/// контейнере было бы ложью.
public enum StartResolution: Equatable, Sendable {
    /// Контейнер запущен — «успел, запущен».
    case started
    /// Отмена нажата человеком и принята — «Запуск отменён».
    case cancelled
    /// Ошибка запуска: причина на карточке.
    case failed
    /// Операция прервана не кнопкой (сервис удалили, приложение ушло в фон) —
    /// итоговой строки нет.
    case abandoned
}

/// Операции запуска по сервисам: одна сессия на сервис и переходы кнопки.
///
/// Модель хранит только то, что знает само приложение: когда начался запуск,
/// какой этап идёт и просили ли отменить. Механизмы отмены (задача, загрузка,
/// импорт) живут в `AppModel`, а здесь — правило, что отменять и каким будет
/// итог. Поэтому «кнопка ведёт себя одинаково во всех операциях» — это
/// проверяемое свойство, а не набор веток в `View`.
public struct StartOperationBoard: Equatable, Sendable {
    /// Состояние одного запуска.
    public struct Entry: Equatable, Sendable {
        public var startedAt: Date
        public var stage: StartStage
        public var isCancelling: Bool
        public var cancelAt: Date?
        public var cancelledAt: Date?

        public init(
            startedAt: Date,
            stage: StartStage,
            isCancelling: Bool = false,
            cancelAt: Date? = nil,
            cancelledAt: Date? = nil
        ) {
            self.startedAt = startedAt
            self.stage = stage
            self.isCancelling = isCancelling
            self.cancelAt = cancelAt
            self.cancelledAt = cancelledAt
        }
    }

    public private(set) var entries: [String: Entry]

    public init(entries: [String: Entry] = [:]) {
        self.entries = entries
    }

    /// Начинает операцию. Повторное нажатие во время идущей операции новую
    /// сессию не открывает; итог отмены перекрывается новым запуском.
    @discardableResult
    public mutating func begin(serviceID: String, stage: StartStage, at date: Date) -> Bool {
        if let entry = entries[serviceID], entry.cancelledAt == nil { return false }
        entries[serviceID] = Entry(startedAt: date, stage: stage)
        return true
    }

    /// Переводит операцию на новый этап. После запроса отмены этап больше не
    /// меняется: кнопка уже говорит «Отменяется…».
    @discardableResult
    public mutating func advance(serviceID: String, to stage: StartStage) -> Bool {
        guard var entry = entries[serviceID],
              entry.cancelledAt == nil,
              !entry.isCancelling else { return false }
        guard entry.stage != stage else { return true }
        entry.stage = stage
        entries[serviceID] = entry
        return true
    }

    /// Идёт ли операция прямо сейчас (включая запрос отмены).
    public func isRunning(serviceID: String) -> Bool {
        guard let entry = entries[serviceID] else { return false }
        return entry.cancelledAt == nil
    }

    /// Есть ли хоть одна идущая операция: по этому строка состояния Docker
    /// знает, что молчание демона — это работа, а не отказ.
    public var hasRunningOperation: Bool {
        entries.values.contains { $0.cancelledAt == nil }
    }

    /// Отмена уже запрошена для сервиса.
    public func isCancelling(serviceID: String) -> Bool {
        entries[serviceID]?.isCancelling ?? false
    }

    /// Этап идущей операции. `nil` — операции нет или она уже отменяется.
    public func stage(for serviceID: String) -> StartStage? {
        guard let entry = entries[serviceID],
              entry.cancelledAt == nil,
              !entry.isCancelling else { return nil }
        return entry.stage
    }

    /// Кнопка карточки на момент `now`. `nil` — операции нет.
    public func button(serviceID: String, at now: Date = Date()) -> StartButton? {
        guard let entry = entries[serviceID] else { return nil }
        if let cancelledAt = entry.cancelledAt {
            let result = StartButton.cancelled(at: cancelledAt)
            return result.advanced(at: now) == .start ? nil : result
        }
        if entry.isCancelling {
            return .cancelling(since: entry.cancelAt ?? now)
        }
        return .running(stage: entry.stage, since: entry.startedAt)
    }

    /// Нажатие «Отменить»: фиксирует запрос и отвечает, что именно прервать.
    /// Повторное нажатие или нажатие без операции — `.none`.
    @discardableResult
    public mutating func requestCancel(serviceID: String, at date: Date) -> StartCancelTarget {
        guard var entry = entries[serviceID],
              entry.cancelledAt == nil,
              !entry.isCancelling else { return .none }
        entry.isCancelling = true
        entry.cancelAt = date
        entries[serviceID] = entry
        return Self.cancelTarget(for: entry.stage)
    }

    /// Задача запуска закончилась. Если контейнер уже работает — «успел,
    /// запущен»; если отмену просили, а контейнер не поднялся — «отменён».
    @discardableResult
    public mutating func finish(
        serviceID: String,
        running: Bool,
        failed: Bool,
        at date: Date
    ) -> StartResolution {
        guard let entry = entries[serviceID] else {
            return running ? .started : (failed ? .failed : .abandoned)
        }
        if running {
            entries[serviceID] = nil
            return .started
        }
        if failed {
            entries[serviceID] = nil
            return .failed
        }
        guard entry.isCancelling else {
            // Задачу оборвали не кнопкой (сервис удалили): итоговой строки нет.
            entries[serviceID] = nil
            return .abandoned
        }
        entries[serviceID] = Entry(
            startedAt: entry.startedAt,
            stage: entry.stage,
            isCancelling: false,
            cancelAt: entry.cancelAt,
            cancelledAt: date
        )
        return .cancelled
    }

    /// Отмена завершилась вне задачи запуска (скачивание, импорт): операция
    /// получает итог «Запуск отменён».
    @discardableResult
    public mutating func finishCancelled(serviceID: String, at date: Date) -> StartResolution {
        guard let entry = entries[serviceID] else { return .abandoned }
        guard entry.cancelledAt == nil else { return .cancelled }
        entries[serviceID] = Entry(
            startedAt: entry.startedAt,
            stage: entry.stage,
            isCancelling: false,
            cancelAt: entry.cancelAt,
            cancelledAt: date
        )
        return .cancelled
    }

    /// Убирает операцию без итога (сервис удалили, предложение скачать).
    public mutating func clear(serviceID: String) {
        entries[serviceID] = nil
    }

    /// Убирает показанный итог отмены, когда его срок вышел.
    public mutating func clearIfExpired(serviceID: String, at date: Date) {
        guard let entry = entries[serviceID], let cancelledAt = entry.cancelledAt else { return }
        if date.timeIntervalSince(cancelledAt) >= StartButton.cancelledGrace {
            entries[serviceID] = nil
        }
    }

    /// Что отменять на этом этапе.
    public static func cancelTarget(for stage: StartStage) -> StartCancelTarget {
        switch stage {
        case .queued:
            return .queued
        case .digest, .downloading, .extracting, .verifying, .saving:
            return .download
        case .importing:
            return .imageWrite
        case .engine, .creating, .starting, .waiting:
            return .launchTask
        }
    }
}
