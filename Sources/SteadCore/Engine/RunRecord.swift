// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Машинный код события запуска движка.
///
/// Зачем код, если в журнале уже есть слова. «Среда упала» отвечает на вопрос
/// «что», но не на вопрос «из-за чего»: по тексту нельзя ни искать, ни
/// сравнивать запуски, ни отличить «образ повреждён» от «гость не смонтировал
/// образ» — а это разные действия человека. Код пишется в строку журнала рядом
/// с причиной, поэтому скопированный кусок журнала самодостаточен.
///
/// Коды стабильны: их можно искать в журнале и в отчётах, они не меняются от
/// переформулировки подписи на экране.
public enum RunEventCode: String, Sendable, Equatable, CaseIterable {
    /// Движок подняли: первый запуск, перезапуск, смена ресурсов.
    case start = "RUN-START"
    /// Остановлен вручную — «Остановить среду», «Перезапустить движок».
    case stopManual = "RUN-STOP-MANUAL"
    /// Предыдущий запуск жил, когда начали новый.
    case stopReplaced = "RUN-STOP-REPLACED"
    /// Приложение закрыли, не остановив среду.
    case stopAbandoned = "RUN-STOP-ABANDONED"
    /// Логи стёрли кнопкой «Очистить все логи».
    case stopCleared = "RUN-STOP-CLEARED"
    /// Docker выключен сам: работающих контейнеров не осталось
    /// (`EngineDemand/idleStopDelay`).
    case stopIdle = "RUN-STOP-IDLE"
    /// Среда восстановлена из файла состояния — загрузки с нуля не было.
    ///
    /// Отдельный код, а не `RUN-START`: по журналу нужно отличать быстрый
    /// перезаход от подъёма с нуля — иначе «среда грузилась 100 с» и «среда
    /// грузилась 3 с» выглядят одним и тем же событием.
    case restore = "RUN-RESTORE"
    /// Снимок был, но не подошёл: среда загружена с нуля, и это сказано вслух.
    case restoreDiscarded = "RUN-RESTORE-DISCARDED"
    /// Причина отказа не опознана: остаётся хвост журнала.
    case failureUnknown = "RUN-FAILED"
    /// Поток движка завершился: код выхода или сигнал.
    case bootExit = "BOOT-EXIT"
    /// Файла образа нет там, где его ждёт движок.
    case bootImageMissing = "BOOT-IMG-MISSING"
    /// Файл образа есть, но пустой.
    case bootImageEmpty = "BOOT-IMG-EMPTY"
    /// Образ есть, но это не файловая система.
    case bootImageCorrupt = "BOOT-IMG-CORRUPT"
    /// Диск данных существует, но блоки не читаются.
    case bootDataDisk = "BOOT-DATA-DISK"
    /// Свободного места меньше, чем нужно.
    case bootNoSpace = "BOOT-NO-SPACE"
    /// Движок не отвечает на управляющие команды или не загрузился.
    case bootAccelerator = "BOOT-ACCEL"
    /// Гость не смог смонтировать образ.
    case bootMount = "BOOT-MOUNT"
    /// Нет признаков прогресса дольше предела.
    case bootTimeout = "BOOT-TIMEOUT"
    /// Среда подавала признаки жизни, но не стала готова.
    case bootTooLong = "BOOT-TOO-LONG"
}

/// Запись о событии запуска: что случилось, под каким кодом и на каком
/// основании.
///
/// `source` — файл улики (`qemu.log`, `console.log`, `guest.img`): по нему
/// человек или разработчик идёт смотреть подробности, и это единственное
/// «файл:строка», которое не устаревает вместе с номерами строк в исходниках.
public struct RunRecord: Equatable, Sendable {
    public var code: RunEventCode
    /// Что случилось, словами.
    public var text: String
    /// Файл улики: `qemu.log`, `console.log`, путь образа. `nil` — улика в
    /// самом вердикте приложения.
    public var source: String?
    /// Сырая деталь: строка лога, код выхода, путь.
    public var detail: String?

    public init(code: RunEventCode, text: String, source: String? = nil, detail: String? = nil) {
        self.code = code
        self.text = text
        self.source = source
        self.detail = detail
    }

    /// Строка журнала: человеческий заголовок записи — только слова.
    ///
    /// ADR 0006: в журнале человек читает, что произошло, без машинных кодов.
    /// Код и улика не выброшены, а лежат отдельной строкой «Подробности»
    /// (``detailsLine``): их видно под раскрытием, и они уезжают с копией
    /// журнала, но не мешают первому взгляду.
    public var line: String {
        "итог: \(text)"
    }

    /// Техническая часть записи: код, файл улики, сырая деталь.
    public var details: String {
        var parts = ["код \(code.rawValue)"]
        if let source, !source.isEmpty { parts.append("источник \(source)") }
        if let detail, !detail.isEmpty { parts.append("деталь: \(detail)") }
        return parts.joined(separator: " · ")
    }

    /// Строка «Подробности» в формате журнала: `подробности: код BOOT-EXIT ·
    /// источник qemu.log · деталь: …`.
    public var detailsLine: String {
        "\(RunRecord.detailsPrefix) \(details)"
    }

    /// Есть ли в строке код события.
    public func matches(_ line: String) -> Bool {
        line.contains("код \(code.rawValue)")
    }
}

extension RunRecord {
    /// Префикс технической строки записи в журнале.
    public static let detailsPrefix = "подробности:"

    /// Техническая ли строка журнала: код, улика, деталь.
    ///
    /// Строки такого вида экран журнала прячет под раскрытие «Подробности».
    public static func isDetailsLine(_ line: String) -> Bool {
        RunLogLine.text(of: line).hasPrefix(detailsPrefix)
    }

    /// Разделяет строки запуска на то, что читает человек, и «Подробности».
    ///
    /// Порядок строк сохраняется: журнал копируют в чат и читают там, поэтому
    /// склейка `summary + details` даёт исходный список без потерь.
    public static func split(_ lines: [String]) -> (summary: [String], details: [String]) {
        var summary: [String] = []
        var details: [String] = []
        for line in lines {
            if isDetailsLine(line) { details.append(line) } else { summary.append(line) }
        }
        return (summary, details)
    }
}

extension RunRecord {
    /// Начало запуска: причина — сам факт подъёма движка.
    public static func start(note: String) -> RunRecord {
        RunRecord(code: .start, text: note)
    }

    /// Конец запуска без отказа: причина уже названа в `RunEndReason`.
    public static func stop(_ reason: RunEndReason) -> RunRecord {
        RunRecord(code: code(for: reason), text: reason.label)
    }

    /// Среда восстановлена из файла состояния: сколько заняло до готовности.
    public static func restore(seconds: Int) -> RunRecord {
        RunRecord(
            code: .restore,
            text: "Docker восстановлена из снимка",
            source: SnapshotFiles.stateName,
            detail: "до ответа демона \(seconds) с"
        )
    }

    /// Снимок был и не подошёл: среда загружена с нуля, и это сказано вслух.
    public static func restoreDiscarded(reason: String) -> RunRecord {
        RunRecord(
            code: .restoreDiscarded,
            text: SnapshotPolicy.incompatibleMessage,
            source: SnapshotFiles.stateName,
            detail: reason
        )
    }

    /// Отказ с известной причиной.
    public static func failure(_ failure: BootFailure, source: String? = nil) -> RunRecord {
        RunRecord(
            code: code(for: failure.kind),
            text: "Docker упал",
            source: source,
            // Опора для «Подробностей»: техническая запись сообщения (ключ и
            // аргументы) — текст на языке приложения соберёт экран.
            detail: failure.detail ?? failure.headline.logText
        )
    }

    /// Отказ по строкам самого запуска.
    ///
    /// Сначала ищем вердикт приложения (`отказ: …`) — в нём код выхода или
    /// сигнал. Если вердикта нет, ищем улику в логе движка и консоли гостя: по
    /// ней видно, на каком файле споткнулись.
    public static func failure(in lines: [String]) -> RunRecord? {
        let texts = lines.map(RunLogLine.text(of:))
        if let verdict = texts.last(where: { $0.hasPrefix(verdictPrefix) }) {
            let headline = String(verdict.dropFirst(verdictPrefix.count))
                .trimmingCharacters(in: .whitespaces)
            return RunRecord(
                code: code(forHeadline: headline),
                text: "Docker упал",
                detail: headline
            )
        }
        for text in texts.reversed() where !text.isEmpty {
            if let failure = EngineLogScan.failure(in: text) {
                return .failure(failure, source: evidenceSource(of: text))
            }
        }
        return nil
    }

    /// Префикс строки-вердикта в журнале запуска.
    static let verdictPrefix = "отказ:"

    static func code(for reason: RunEndReason) -> RunEventCode {
        switch reason {
        case .manual: return .stopManual
        case .crashed: return .failureUnknown
        case .replaced: return .stopReplaced
        case .abandoned: return .stopAbandoned
        case .cleared: return .stopCleared
        case .idle: return .stopIdle
        }
    }

    static func code(for kind: BootFailure.Kind) -> RunEventCode {
        switch kind {
        case .engineExited: return .bootExit
        case .imageMissing: return .bootImageMissing
        case .imageEmpty: return .bootImageEmpty
        case .imageCorrupt: return .bootImageCorrupt
        case .dataDiskUnreadable: return .bootDataDisk
        case .noSpace: return .bootNoSpace
        case .acceleratorUnavailable: return .bootAccelerator
        case .mountFailed: return .bootMount
        case .progressTimeout: return .bootTimeout
        case .tookTooLong: return .bootTooLong
        case .unknown: return .failureUnknown
        }
    }

    /// Код по вердикту приложения: подпись ``BootFailure/headline`` без типа.
    ///
    /// Сначала по ключу сообщения — так вердикт читается на любом языке, — затем
    /// по старому русскому тексту: журналы прошлых запусков остаются разборными
    /// (а подписи начинаются по-разному: «на телефоне не хватает места»,
    /// «процесс Docker завершился: код 1», и числа в них не должны менять код).
    static func code(forHeadline headline: String) -> RunEventCode {
        for (key, code) in headlineKeys
        where headline == key || headline.hasPrefix("\(key)(") {
            return code
        }
        for (marker, code) in headlineCodes where headline.contains(marker) {
            return code
        }
        return .failureUnknown
    }

    /// Коды по ключу сообщения: язык вердикта не важен.
    static let headlineKeys: [(String, RunEventCode)] = [
        ("boot.failure.process.exited", .bootExit),
        ("boot.failure.process.code", .bootExit),
        ("boot.failure.process.signal", .bootExit),
        ("boot.failure.image.missing", .bootImageMissing),
        ("boot.failure.image.empty", .bootImageEmpty),
        ("boot.failure.image.corrupt", .bootImageCorrupt),
        ("boot.failure.data.disk", .bootDataDisk),
        ("boot.failure.no.space", .bootNoSpace),
        ("boot.failure.accelerator", .bootAccelerator),
        ("boot.failure.mount", .bootMount),
        ("boot.failure.progress.timeout", .bootTimeout),
        ("boot.failure.too.long", .bootTooLong)
    ]

    /// Старые русские подписи: журналы, записанные до выноса строк в каталог.
    ///
    /// Отказы в порядке проверки: `процесс среды` — раньше `причина неизвестна`.
    static let headlineCodes: [(String, RunEventCode)] = [
        ("процесс Docker завершился", .bootExit),
        ("процесс Docker остановлен", .bootExit),
        ("образ Docker не найден", .bootImageMissing),
        ("файл образа Docker пуст", .bootImageEmpty),
        ("образ Docker повреждён", .bootImageCorrupt),
        ("диск данных не читается", .bootDataDisk),
        ("не хватает места", .bootNoSpace),
        ("Docker не отвечает", .bootAccelerator),
        ("гость не смог смонтировать образ", .bootMount),
        ("загрузка встала", .bootTimeout),
        ("Docker не стал готов", .bootTooLong)
    ]

    /// Откуда строка: журнал QEMU или консоль гостя.
    static func evidenceSource(of text: String) -> String? {
        if text.hasPrefix("qemu:") { return "qemu.log" }
        if text.contains(".img") { return "guest.img" }
        if text.hasPrefix("гость:") || text.hasPrefix("console") { return "console.log" }
        return nil
    }
}
