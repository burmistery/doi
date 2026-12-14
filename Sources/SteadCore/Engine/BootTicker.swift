// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что показывают секундомеры подъёма среды.
///
/// Два числа идут от разных меток: «сколько ждём демона» — от старта ожидания,
/// «сколько нет ответа» — от последнего признака прогресса. Оба считаются на
/// момент показа (``bannerText(at:)``, ``badgeText(at:)``), поэтому редкий
/// опрос раз в 3 секунды цифру не задерживает: подпись тикает своим таймером,
/// а опрос лишь сдвигает метки.
public struct BootTicker: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// Идёт загрузка: показываем, сколько уже ждём.
        case loading
        /// Прогресса нет дольше ``stallLimit``: счётчик секунд молчать не может.
        case stalled
    }

    /// Откуда ждём демона. От этого зависят слова на экране: «Docker
    /// загружается» и «восстановление из сохранённого состояния» — разные
    /// ожидания, и второе человек должен видеть названным, а не догадываться
    /// по секундомеру (13.12: 51 с ожидания после `snapshot.restore` выглядели
    /// как зависание).
    public enum Mode: Equatable, Sendable {
        /// Обычная загрузка с нуля.
        case loading
        /// Гость поднят из файла состояния, ждём ответа демона.
        case restoring
    }

    /// Секундомер ожидания демона: умеет стоять на паузе, пока приложение в фоне.
    public var timer: Stopwatch
    /// Когда последний раз был признак прогресса.
    public var progressAt: Date
    /// Сколько тишины превращает «загружается» в «нет ответа».
    public var stallLimit: TimeInterval
    /// Номер попытки подъёма: виден в бейдже среды.
    public var attempt: Int
    /// Загрузка с нуля или восстановление из сохранённого состояния.
    public var mode: Mode
    /// Этап загрузки: по нему подпись называет, чего именно ждём.
    public var stage: BootStage

    public init(
        timer: Stopwatch,
        progressAt: Date,
        stallLimit: TimeInterval = 60,
        attempt: Int = 1,
        mode: Mode = .loading,
        stage: BootStage = .kernel
    ) {
        self.timer = timer
        self.progressAt = progressAt
        self.stallLimit = stallLimit
        self.attempt = attempt
        self.mode = mode
        self.stage = stage
    }

    /// Сколько целых секунд ждём демона на момент `now`.
    public func waited(at now: Date) -> Int { timer.seconds(at: now) }

    /// Сколько целых секунд нет прогресса на момент `now`.
    public func silent(at now: Date) -> Int {
        Int(max(0, now.timeIntervalSince(progressAt)))
    }

    public func kind(at now: Date) -> Kind {
        TimeInterval(silent(at: now)) >= stallLimit ? .stalled : .loading
    }

    /// Подпись баннера над списком: «Docker загружается · 40 с» / «нет ответа 65 с…».
    ///
    /// Во время восстановления слова другие: человек видит, что приложение
    /// продолжает сохранённое состояние и ждёт именно Docker, а не молчаливое
    /// «загружается» — иначе 50 секунд ожидания демона выглядят зависанием.
    ///
    /// Пока этап назван консолью гостя (службы, containerd, dockerd), подпись
    /// называет его: в запуске #118 общий счётчик говорил «N с» там, где
    /// человеку нужно было знать, что загрузка идёт и на чём именно стоит.
    public func bannerText(at now: Date) -> LocalizedMessage {
        switch (mode, kind(at: now)) {
        case (.loading, .loading):
            guard stage != .kernel else {
                return LocalizedMessage("boot.ticker.loading", .message(Elapsed.message(waited(at: now))))
            }
            return LocalizedMessage(
                "boot.ticker.stage",
                .message(stage.title),
                .message(Elapsed.message(waited(at: now)))
            )
        case (.loading, .stalled):
            guard stage != .kernel else {
                return LocalizedMessage("boot.ticker.stalled", .message(Elapsed.message(silent(at: now))))
            }
            return LocalizedMessage(
                "boot.ticker.stage.stalled",
                .message(stage.title),
                .message(Elapsed.message(silent(at: now)))
            )
        case (.restoring, .loading):
            return LocalizedMessage("boot.ticker.restoring.loading", .message(Elapsed.message(waited(at: now))))
        case (.restoring, .stalled):
            return LocalizedMessage("boot.ticker.restoring.stalled", .message(Elapsed.message(silent(at: now))))
        }
    }

    /// Подпись бейджа среды: те же секунды, другая шапка.
    public func badgeText(at now: Date) -> LocalizedMessage {
        switch (mode, kind(at: now)) {
        case (.loading, .loading):
            return LocalizedMessage("boot.badge.loading", .message(Elapsed.message(waited(at: now))), .number(attempt))
        case (.loading, .stalled):
            return LocalizedMessage("boot.badge.stalled", .message(Elapsed.message(silent(at: now))))
        case (.restoring, .loading):
            return LocalizedMessage("boot.badge.restoring.loading", .message(Elapsed.message(waited(at: now))))
        case (.restoring, .stalled):
            return LocalizedMessage("boot.badge.restoring.stalled", .message(Elapsed.message(silent(at: now))))
        }
    }

    /// Метка для таймера отображения: от неё идут тики подписи.
    public var tickAnchor: Date { timer.tickAnchor }
}
