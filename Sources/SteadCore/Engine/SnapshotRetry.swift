// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Когда оборванную съёмку состояния стоит повторить.
///
/// Один автоматический повтор — часть ответа «отказ не приговор», но повторять
/// всё подряд нельзя: у приложения в фоне около тридцати секунд, а одна съёмка
/// ограничена 25 с (`STEAD_SNAPSHOT_TIMEOUT_MS` в `App/Sources/QEMUShim/shim.c`).
/// Второй заход без запаса времени гарантированно оставит `.part` и потратит
/// единственную попытку — поэтому решение считается по остатку фонового
/// времени, а не по надежде.
///
/// Правило чистое и живёт в ядре: «повторять или нет» проверяется тестом, а не
/// прогоном на телефоне.
public enum SnapshotRetry {
    /// Сколько секунд фонового времени нужно, чтобы повтор имел шанс: предел
    /// одной съёмки (25 с) плюс запас на паузу гостя и запись отпечатка.
    public static let minimumBackgroundSeconds: Double = 35

    /// Сколько длилась неудачная попытка, после которой повтор ещё имеет смысл,
    /// если фоновое время неизвестно (не iOS). Быстрый отказ оставил время
    /// второму заходу, долгий — уже нет.
    public static let quickFailureSeconds: Double = 10

    /// Причины, которые повтор лечит: запись оборвалась или была отменена.
    ///
    /// Не повторяем «нет места» (второй заход его не создаст), «нужен qcow2» и
    /// «движка нет»: это не случайность, а состояние, и тратить на них
    /// фоновое время — значит остаться без снимка вовсе.
    public static func isRetryable(_ failure: SnapshotSaveFailure) -> Bool {
        switch failure {
        case .writeFailed, .cancelled:
            return true
        case .timeout, .noSpace, .engineRefused, .engineGone,
             .needsQcow2, .backgroundExpired, .busy, .engineStale,
             .monitorGone, .unknown, .sharedDirectory:
            return false
        }
    }

    /// Повторять ли попытку.
    ///
    /// - Parameters:
    ///   - failure: чем кончилась неудачная попытка.
    ///   - alreadyRetried: повтор уже был — второй раз не повторяем никогда.
    ///   - remainingBackgroundSeconds: остаток фонового времени; `nil` — система
    ///     его не сообщает (не iOS).
    ///   - attemptSeconds: сколько длилась неудачная попытка.
    public static func shouldRetry(
        _ failure: SnapshotSaveFailure,
        alreadyRetried: Bool,
        remainingBackgroundSeconds: Double?,
        attemptSeconds: Double
    ) -> Bool {
        guard !alreadyRetried, isRetryable(failure) else { return false }
        guard let remaining = remainingBackgroundSeconds else {
            return attemptSeconds < quickFailureSeconds
        }
        return remaining >= minimumBackgroundSeconds
    }
}
