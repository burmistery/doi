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

    /// Секундомер ожидания демона: умеет стоять на паузе, пока приложение в фоне.
    public var timer: Stopwatch
    /// Когда последний раз был признак прогресса.
    public var progressAt: Date
    /// Сколько тишины превращает «загружается» в «нет ответа».
    public var stallLimit: TimeInterval
    /// Номер попытки подъёма: виден в бейдже среды.
    public var attempt: Int

    public init(
        timer: Stopwatch,
        progressAt: Date,
        stallLimit: TimeInterval = 60,
        attempt: Int = 1
    ) {
        self.timer = timer
        self.progressAt = progressAt
        self.stallLimit = stallLimit
        self.attempt = attempt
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

    /// Подпись баннера над списком: «среда загружается · 40 с» / «нет ответа 65 с…».
    public func bannerText(at now: Date) -> String {
        switch kind(at: now) {
        case .loading: return "Docker загружается · \(Elapsed.text(waited(at: now)))"
        case .stalled: return "нет ответа \(Elapsed.text(silent(at: now)))…"
        }
    }

    /// Подпись бейджа среды: те же секунды, другая шапка.
    public func badgeText(at now: Date) -> String {
        switch kind(at: now) {
        case .loading: return "загрузка · \(Elapsed.text(waited(at: now))) (попытка \(attempt))"
        case .stalled: return "нет ответа \(Elapsed.text(silent(at: now)))…"
        }
    }

    /// Метка для таймера отображения: от неё идут тики подписи.
    public var tickAnchor: Date { timer.tickAnchor }
}
