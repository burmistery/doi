// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Одна кнопка остановки: мягкая попытка превращается в принудительную.
///
/// Раньше рядом с «Остановить» жила вторая кнопка «добить» (иконка молнии), и
/// по карточке нельзя было понять, какая за что. Теперь кнопка одна, а ступень
/// остановки — её состояние:
///
/// 1. `stop` — контейнер работает, кнопка предлагает мягкую остановку;
/// 2. `stopping` — стоп-сигнал отправлен, на кнопке идёт счёт секунд;
/// 3. `forceReady` — мягкая не уложилась в ``softGrace`` секунд, та же кнопка
///    предлагает SIGKILL. Автоматически не добиваем: решает человек;
/// 4. `forcing` — SIGKILL отправлен, ждём выхода;
/// 5. `failed` — ни SIGKILL, ни `rm -f` не помогли: та же кнопка предлагает
///    «Пересоздать», а рядом словами стоит причина;
/// 6. `stopped` — контейнер встал, кнопка снова «Запустить».
///
/// Переходы — чистая функция от времени, поэтому их можно проверить без
/// устройства и без движка (`StopButtonTests`).
public enum StopButton: Equatable, Sendable {
    /// Контейнер работает: нажатие — мягкая остановка (SIGTERM).
    case stop
    /// Мягкая остановка идёт с момента `since`.
    case stopping(since: Date)
    /// Мягкая не уложилась в срок: нажатие — принудительная остановка.
    case forceReady(since: Date)
    /// SIGKILL отправлен, ждём, пока контейнер встанет.
    case forcing
    /// Не встал даже принудительно: нажатие — «Пересоздать».
    case failed(StopRefusal)
    /// Контейнер остановлен: кнопка предлагает запуск.
    case stopped

    /// Сколько ждём мягкую остановку, прежде чем предложить принудительную.
    public static let softGrace: TimeInterval = 10

    /// Куда ведёт нажатие по активной кнопке.
    public enum Action: Equatable, Sendable {
        case start
        case stop
        case force
        /// Удалить контейнер и создать заново из настроек сервиса.
        case recreate
    }

    /// Ступень на момент `now`: после ``softGrace`` секунд мягкая остановка
    /// сама становится предложением добить.
    public func advanced(at now: Date) -> StopButton {
        guard case .stopping(let since) = self,
              now.timeIntervalSince(since) >= Self.softGrace else { return self }
        return .forceReady(since: since)
    }

    /// Нажимать ли кнопку сейчас: пока идёт остановка — нечего, предложение
    /// принудительной доступно, как и запуск/обычная остановка.
    ///
    /// «Не удалось остановить» — тоже доступное предложение: единственный
    /// выход из него — пересоздание, и кнопка должна работать.
    public var isEnabled: Bool {
        switch self {
        case .stop, .forceReady, .stopped, .failed: return true
        case .stopping, .forcing: return false
        }
    }

    /// Остановка идёт прямо сейчас (мягкая или принудительная).
    ///
    /// Отказ принудительной остановки тоже здесь: контейнер мог остаться
    /// работающим, и показывать его «остановленным» нельзя.
    public var isStopping: Bool {
        switch self {
        case .stopping, .forceReady, .forcing, .failed: return true
        case .stop, .stopped: return false
        }
    }

    /// Что сделает нажатие.
    public var action: Action {
        switch self {
        case .stop: return .stop
        case .forceReady: return .force
        case .failed: return .recreate
        case .stopped: return .start
        case .stopping, .forcing: return .stop
        }
    }

    /// Подпись на кнопке. Счёт секунд — от `since`, поэтому подпись не зависит
    /// от того, как часто модель перечитывает состояние.
    public func title(at now: Date) -> LocalizedMessage {
        switch self {
        case .stop: return .text("stop.title.stop")
        case .stopping(let since):
            return LocalizedMessage("stop.title.stopping", .number(Self.seconds(since, now)))
        case .forceReady: return .text("stop.title.force")
        case .forcing: return .text("stop.title.forcing")
        case .failed: return .text("stop.title.recreate")
        case .stopped: return .text("stop.title.start")
        }
    }

    /// Строка статуса рядом с кнопкой. `nil` — состояние называют другие поля
    /// карточки (запуск, остановлен, причина выхода).
    public func status(at now: Date) -> LocalizedMessage? {
        switch self {
        case .stopping: return .text("stop.status.waiting")
        case .forceReady: return LocalizedMessage("stop.status.grace", .number(Int(Self.softGrace)))
        case .forcing: return .text("stop.title.forcing")
        case .failed(let refusal):
            return LocalizedMessage("stop.status.failed", .message(refusal.message))
        case .stop, .stopped: return nil
        }
    }

    /// Подсказка про принудительную остановку: одна строка, не алерт — данные
    /// внутри могут не сохраниться, и об этом надо сказать до нажатия.
    ///
    /// У «Пересоздать» подсказка другая и главное в ней: папки с данными
    /// остаются, удаляется только контейнер.
    public var hint: LocalizedMessage? {
        switch self {
        case .forceReady: return .text("stop.hint.data")
        case .failed: return .text("stop.hint.recreate")
        case .stopping, .forcing, .stop, .stopped: return nil
        }
    }

    /// Значок кнопки: привычная «стоп» до остановки, молния — принудительная,
    /// круговые стрелки — пересоздание.
    public var symbol: String {
        switch self {
        case .stop: return "stop.circle.fill"
        case .stopping: return "stop.circle.fill"
        case .forceReady: return "bolt.circle.fill"
        case .forcing: return "bolt.circle.fill"
        case .failed: return "arrow.triangle.2.circlepath"
        case .stopped: return "play.circle.fill"
        }
    }

    /// Секунды с начала остановки, целые: «7 с» на 7.9 с.
    private static func seconds(_ since: Date, _ now: Date) -> Int {
        max(0, Int(now.timeIntervalSince(since)))
    }
}
