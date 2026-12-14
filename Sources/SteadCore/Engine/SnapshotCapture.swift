// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Правило «можно ли сейчас снимать состояние машины».
///
/// Снимок имеет смысл только из **рабочего** состояния. Владелец поймал
/// обратное на живом прогоне (запуск #100, 13.12):
///
/// ```
/// 22:53:10 snapshot.restore: состояние поднято из vmstate.bin
/// 22:53:10 Docker: гость загружен, жду docker
/// 22:53:48 приложение ушло в фон            → гость на паузе
/// 22:53:57 snapshot.save: состояние снято   ← демон ответил только в 22:54:01
/// 22:54:01 docker: 29.10.2
/// ```
///
/// Снятое «наполовину поднятое» состояние следующий запуск восстанавливает и
/// висит в ожидании демона — снаружи это «нет ответа» после перезапуска.
///
/// Поэтому одного `engineState == .paused` мало: пауза ставится и посреди
/// загрузки. Нужны два подтверждения жизни — ответ `/version` и читаемый
/// список контейнеров, — а для паузы доказательство, что демон **уже**
/// отвечал до неё (после `QMP stop` спросить его нельзя: гость стоит).
public enum SnapshotCaptureGate {
    /// Чем кончилось решение: `nil` — снимать можно.
    public struct Refusal: Equatable, Sendable {
        /// Машинный код для журнала (`snapshot.save: пропущен — код=…`).
        public var code: String
        /// Причина словами: она же попадает в журнал запусков.
        public var reason: LocalizedMessage

        public init(code: String, reason: LocalizedMessage) {
            self.code = code
            self.reason = reason
        }
    }

    /// В каком состоянии движок на момент съёмки.
    public enum Phase: Equatable, Sendable {
        /// `engineState == .ready`: демон отвечает, спрашиваем живьём.
        case ready(dockerAnswers: Bool, containersReadable: Bool)
        /// Гость на паузе. `wasReady` — демон успевал ответить до паузы.
        case paused(wasReady: Bool)
        /// Всё остальное: распаковка, загрузка ядра, ожидание демона, отказ.
        case notReady(state: String)
    }

    /// Коды причин: стабильны, по ним ищут в журнале.
    public enum Code {
        public static let engineNotReady = "engine-not-ready"
        public static let dockerNotAnswering = "docker-not-answering"
        public static let containersUnreadable = "containers-unreadable"
    }

    public static func refusal(for phase: Phase) -> Refusal? {
        switch phase {
        case .ready(let dockerAnswers, let containersReadable):
            guard dockerAnswers else {
                return Refusal(
                    code: Code.dockerNotAnswering,
                    reason: .text("journal.snapshot.capture.no.version")
                )
            }
            guard containersReadable else {
                return Refusal(
                    code: Code.containersUnreadable,
                    reason: .text("journal.snapshot.capture.containers")
                )
            }
            return nil
        case .paused(let wasReady):
            guard wasReady else {
                return Refusal(
                    code: Code.engineNotReady,
                    reason: .text("journal.snapshot.capture.paused.early")
                )
            }
            return nil
        case .notReady(let state):
            return Refusal(
                code: Code.engineNotReady,
                reason: LocalizedMessage("journal.snapshot.capture.not.ready", .text(state))
            )
        }
    }
}
