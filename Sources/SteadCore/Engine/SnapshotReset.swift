// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Этап сброса снимков: что приложение делает прямо сейчас.
public enum SnapshotResetStage: Equatable, Sendable {
    /// Удаляю временные снимки и возвращаюсь к золотому (или к холодной
    /// загрузке, если золотого нет).
    case resettingTemporaries
    /// Все снимки удалены, движок поднимается заново, после готовности Docker
    /// будет снят новый золотой.
    case creatingGolden

    /// Подпись этапа на экране «Состояние».
    public var title: LocalizedMessage {
        switch self {
        case .resettingTemporaries: return .text("state.snapshots.stage.resetting")
        case .creatingGolden: return .text("state.snapshots.stage.creating")
        }
    }
}

/// Почему сброс снимков не дошёл до конца — словами для человека.
public enum SnapshotResetFailure: Equatable, Sendable {
    /// Не удалось открыть каталог среды: сбрасывать нечего.
    case noDirectory
    /// Движок не поднялся или не ответил после сброса.
    case engineNotReady
    /// Docker запустился, но новый золотой снимок не записался.
    case goldenNotCreated

    public var message: LocalizedMessage {
        switch self {
        case .noDirectory: return .text("state.snapshots.error.no.directory")
        case .engineNotReady: return .text("state.snapshots.error.engine")
        case .goldenNotCreated: return .text("state.snapshots.error.golden")
        }
    }
}

/// Состояние кнопок сброса на экране «Состояние».
///
/// Пока операция идёт (`isRunning`), обе кнопки недоступны, а строка статуса
/// показывает этап. Ошибка снимает этап и остаётся под кнопками до следующего
/// запуска сброса — алертов нет.
public struct SnapshotResetState: Equatable, Sendable {
    public private(set) var stage: SnapshotResetStage?
    public private(set) var failure: SnapshotResetFailure?

    public init() {}

    /// Операция ещё идёт: кнопки недоступны.
    public var isRunning: Bool { stage != nil }

    /// Можно ли начинать новый сброс.
    public var canStart: Bool { stage == nil }

    public var stageTitle: LocalizedMessage? { stage?.title }

    public var errorMessage: LocalizedMessage? { failure?.message }

    /// Начать операцию с первого этапа. Повторный вызов во время уже идущей
    /// операции ничего не меняет: вторую сборку поверх первой не запускаем.
    public mutating func begin(_ stage: SnapshotResetStage) {
        guard self.stage == nil else { return }
        self.stage = stage
        failure = nil
    }

    /// Перейти к следующему этапу уже начатой операции.
    public mutating func advance(to stage: SnapshotResetStage) {
        guard self.stage != nil else { return }
        self.stage = stage
    }

    /// Операция завершилась успешно: этап снят, ошибка очищена.
    public mutating func succeed() {
        stage = nil
        failure = nil
    }

    /// Операция не удалась: этап снят, кнопки снова доступны, под ними —
    /// человеческий текст причины.
    public mutating func fail(_ failure: SnapshotResetFailure) {
        stage = nil
        self.failure = failure
    }
}
