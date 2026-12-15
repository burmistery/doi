import Foundation

/// Решение по состоянию гостя после восстановления из золотого снапшота.
public enum RestoreDecision: Equatable, Sendable {
    /// Ещё загружается состояние (`inmigrate`) или монитор пока не ответил.
    case pending
    /// Гость стоит на паузе — нужно послать `cont`.
    case resume
    /// Восстановление завершено, гость работает.
    case done
    /// Снять паузу пытались, но гость так и остался на паузе.
    case failed(String)
}

/// Правило «что делать по состоянию гостя» при восстановлении из снапшота.
///
/// Вынесено отдельно, потому что раньше решение принималось по устаревшему
/// состоянию: увидев `paused`, код слал `cont`, а затем проверял всё ещё
/// старое `paused` и тут же отдавал ошибку «гость не вышел из паузы»,
/// хотя гость уже работал. Правило учитывает, была ли попытка снятия паузы.
public enum RestoreResume {
    public static func next(state: String, resumeAttempted: Bool) -> RestoreDecision {
        if state.isEmpty || state == "inmigrate" {
            return .pending
        }
        if state == "paused" {
            if resumeAttempted {
                return .failed("гость не вышел из паузы")
            }
            return .resume
        }
        return .done
    }
}
