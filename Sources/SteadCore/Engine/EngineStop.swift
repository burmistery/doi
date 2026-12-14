// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Ограниченная остановка движка: `quit` → ожидание потока с пределом.
///
/// Поток QEMU, который не вышел сам, нельзя ни убить, ни дождаться без предела:
/// `pthread_join` на нём навсегда занимал очередь движка, и после отказа QMP
/// приложение больше ничего не могло — ни остановиться, ни загрузиться заново
/// (замер 13.12: `restart()` встал на `host.stop()`, «среда загружается»
/// осталась на экране, а `docker-api.log` не пополнялся).
///
/// Предел продублирован в `shim.c` (`STEAD_STOP_TIMEOUT_MS`): там он
/// исполняется, здесь — объясняется человеку и проверяется тестом.
public enum EngineStop {
    /// Сколько ждём выхода потока движка после `quit`.
    public static let timeout: TimeInterval = 5

    /// Честная строка для экрана и журнала: движок не вышел за предел.
    ///
    /// Ключ и число, а не слова: приложение подставит текст на своём языке.
    public static func timeoutMessage(timeout: TimeInterval = timeout) -> LocalizedMessage {
        LocalizedMessage("engine.stop.timeout", .number(Int(timeout)))
    }

    /// Второй QEMU в том же процессе поднять нельзя: он занял бы те же порты
    /// (QMP-монитор и hostfwd Docker API), а на занятом порту QEMU вызывает
    /// `exit()` — это смерть приложения, а не ошибка запуска.
    public static func mayStartAnother(previousEngineRunning: Bool) -> Bool {
        !previousEngineRunning
    }

    /// Что сказать человеку, если запуск нового движка невозможен.
    /// `nil` — запускать можно, отказ не нужен.
    ///
    /// Единственный безвыходный случай: поток QEMU жив и держит порты, и убить
    /// его нечем — второго движка в этом процессе не поднять. Поэтому фраза
    /// остаётся, но с объяснением, что именно произошло: «перезапустите» здесь
    /// было бы обещанием, которого приложение не выполнит.
    ///
    /// Отказ — одна строка каталога (`engine.stop.refusal`), а не склейка
    /// «причина» + «совет»: перевод иначе не смог бы поменять порядок частей.
    public static func refusal(previousEngineRunning: Bool) -> LocalizedMessage? {
        guard !mayStartAnother(previousEngineRunning: previousEngineRunning) else { return nil }
        return LocalizedMessage("engine.stop.refusal", .number(Int(timeout)))
    }
}
