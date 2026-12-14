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
    ///
    /// 20 с, а не 5: под интерпретатором TCI `quit` и остановка гостя идут
    /// секундами, и пятисекундный предел обрывал остановку на живом движке
    /// (запуск #4, 14.12: «поток держит порты»). Предел продублирован в
    /// `shim.c` (`STEAD_STOP_TIMEOUT_MS`).
    public static let timeout: TimeInterval = 20

    /// Предел подключения к QMP-монитору: движок, чей главный поток занят,
    /// отвечает не сразу, поэтому шов повторяет подключение до 5 с.
    /// Продублирован в `shim.c` (`STEAD_QMP_CONNECT_WAIT_MS`).
    public static let qmpConnectTimeout: TimeInterval = 5

    /// Сколько раз шов повторяет подключение к QMP внутри этого предела.
    public static let qmpConnectAttempts = 5

    /// Сколько раз приложение пробует остановить движок, прежде чем сообщить,
    /// что оно пробует ещё раз (ручной «Перезапустить» — новая попытка).
    public static let stopAttempts = 2

    /// После предела поток QEMU завершается принудительно, а порты освобождаются:
    /// второй Docker в том же процессе обязан подниматься.
    public static let forceTerminatesThread = true

    /// Честная строка для экрана и журнала: движок не вышел за предел.
    ///
    /// Ключ и число, а не слова: приложение подставит текст на своём языке.
    public static func timeoutMessage(timeout: TimeInterval = timeout) -> LocalizedMessage {
        LocalizedMessage("engine.stop.timeout", .number(Int(timeout)))
    }

    /// Второй QEMU в том же процессе поднимать можно только после остановки
    /// предыдущего: пока поток жив, он держит порты монитора и hostfwd.
    public static func mayStartAnother(previousEngineRunning: Bool) -> Bool {
        !previousEngineRunning
    }

    /// Что сказать человеку, если остановка не удалась: приложение пробует ещё
    /// раз само, закрывать его не нужно.
    ///
    /// Отказ — одна строка каталога (`engine.stop.refusal`), а не склейка
    /// «причина» + «совет»: перевод иначе не смог бы поменять порядок частей.
    public static func refusal(previousEngineRunning: Bool) -> LocalizedMessage? {
        guard !mayStartAnother(previousEngineRunning: previousEngineRunning) else { return nil }
        return LocalizedMessage("engine.stop.refusal")
    }
}
