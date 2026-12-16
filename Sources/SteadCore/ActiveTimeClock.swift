import Foundation

/// Часы активного времени запуска ВМ: время, пока приложение в фоне и ВМ
/// стоит на паузе, не должно засчитываться таймаутам ожидания Docker API.
///
/// Все методы потокобезопасны: ожидания крутятся в фоновых задачах, а
/// постановку и снятие паузы делает главный поток по событию `scenePhase`.
public final class ActiveTimeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var pausedAt: Date?
    private var pausedTotal: TimeInterval = 0

    public init() {}

    /// Начать новый отсчёт: накопленные ранее паузы забываются.
    public func reset() {
        lock.lock()
        pausedAt = nil
        pausedTotal = 0
        lock.unlock()
    }

    /// Отметить уход в фон. Повторный вызов до `resume` ничего не меняет.
    @discardableResult
    public func suspend(at now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard pausedAt == nil else { return false }
        pausedAt = now
        return true
    }

    /// Отметить возврат на экран. Возвращает `false`, если пауза не шла.
    @discardableResult
    public func resume(at now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let start = pausedAt else { return false }
        pausedTotal += max(0, now.timeIntervalSince(start))
        pausedAt = nil
        return true
    }

    public var isSuspended: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pausedAt != nil
    }

    /// Сколько активного времени прошло с `start`. Пока пауза идёт, значение
    /// замирает на моменте постановки на паузу.
    public func activeElapsed(since start: Date, now: Date = Date()) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        var paused = pausedTotal
        if let at = pausedAt {
            paused += max(0, now.timeIntervalSince(at))
        }
        return max(0, now.timeIntervalSince(start) - paused)
    }
}
