// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что именно ставится на экран блокировки, когда приложение уходит в фон.
///
/// Решение живёт в ядре, а не в `PauseNotifier`, по двум причинам. Текст
/// уведомления — это текст интерфейса: он берётся из каталога ключом, чтобы на
/// английском экране не оказалось русской строки (``LocalizedMessage``).
/// И повторять его на каждом переходе в фон нельзя — «не чаще раза в N минут»
/// проверяется здесь, в тесте, а не наблюдением за телефоном.
///
/// Заголовок и тело — `LocalizedMessage`, а не готовая строка: язык выбирает
/// приложение, а не система уведомлений.
public struct PauseNotice: Equatable, Sendable {
    /// Чем кончился уход в фон.
    public enum Kind: String, Equatable, Sendable {
        /// Пауза встала: гость стоит, контейнеры ждут возврата.
        case paused
        /// Пауза не встала: гость либо работает в фоне, либо выгружен.
        case failed
    }

    public let kind: Kind
    public let title: LocalizedMessage
    public let body: LocalizedMessage
    /// Идентификатор запроса в системе. У успеха и неудачи он разный: иначе
    /// неудача заменила бы собой сообщение, которое пользователь уже прочитал,
    /// и на экране не осталось бы следа о том, что Docker стоял на паузе.
    public let identifier: String

    /// Неудача важнее успеха: только она говорит, что контейнеры больше не
    /// ждут возврата. Поэтому она не глушится троттлингом.
    public var isCritical: Bool { kind == .failed }

    public static let pausedIdentifier = "stead.pause"
    public static let failedIdentifier = "stead.pause.failed"

    /// Уведомление «Docker приостановлен».
    ///
    /// - Returns: `nil`, когда приостанавливать нечего: без работающих сервисов
    ///   сообщение было бы уведомлением «на всякий случай», а такие владелец
    ///   просил не присылать.
    public static func paused(services: Int) -> PauseNotice? {
        guard services > 0 else { return nil }
        let body: LocalizedMessage = services == 1
            ? .text("notify.paused.one")
            : LocalizedMessage(key: "notify.paused.many", values: [.number(services)])
        return PauseNotice(
            kind: .paused,
            title: .text("notify.paused.title"),
            body: body,
            identifier: pausedIdentifier
        )
    }

    /// Уведомление «Не удалось приостановить Docker».
    ///
    /// Причина — технический текст (ответ QMP, ошибка сокета): переводить в нём
    /// нечего, поэтому она уходит значением как есть, а рамку вокруг неё даёт
    /// ключ каталога.
    public static func failed(reason: String?) -> PauseNotice {
        let text = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let body: LocalizedMessage = text.isEmpty
            ? .text("notify.pauseFailed.body")
            : LocalizedMessage(key: "notify.pauseFailed.body.reason", values: [.text(text)])
        return PauseNotice(
            kind: .failed,
            title: .text("notify.pauseFailed.title"),
            body: body,
            identifier: failedIdentifier
        )
    }

    /// Правило «не чаще раза в N минут».
    ///
    /// Уведомление о паузе — справка о состоянии, а не событие. Без правила
    /// каждое сворачивание приложения даёт новое сообщение, и его перестают
    /// читать; с правилом важное (неудача) всё равно проходит (``isCritical``).
    public struct Throttle: Equatable, Sendable {
        /// Пятнадцать минут: два сворачивания подряд — одно сообщение,
        /// а вернувшемуся через полчаса уведомление снова приходит.
        public static let pausedInterval: TimeInterval = 15 * 60

        public let interval: TimeInterval

        public init(interval: TimeInterval = Throttle.pausedInterval) {
            self.interval = interval
        }

        /// Можно ли ставить уведомление в момент `now`, если предыдущее
        /// ставили в `lastSent`.
        public func allows(now: Date, lastSent: Date?) -> Bool {
            guard let lastSent else { return true }
            return now.timeIntervalSince(lastSent) >= interval
        }
    }

    /// Ставить ли это уведомление сейчас.
    ///
    /// - Parameters:
    ///   - now: момент ухода в фон.
    ///   - lastPausedAt: когда в прошлый раз ставили уведомление о паузе.
    ///   - throttle: правило повторов.
    public func shouldPost(
        now: Date,
        lastPausedAt: Date?,
        throttle: Throttle = Throttle()
    ) -> Bool {
        isCritical || throttle.allows(now: now, lastSent: lastPausedAt)
    }
}
