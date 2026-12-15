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
    /// Гость не смог импортировать образы с ro-диска (`ctr import` rc≠0).
    case bootImageImport = "BOOT-IMG-IMPORT"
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
    /// Подъём прерван системой (jetsam): процесс исчез, не дописав журнал.
    case bootAborted = "BOOT-ABORTED"
    /// Гость перезагружается по кругу.
    case bootRebootLoop = "BOOT-REBOOT-LOOP"
    /// Паника ядра гостя.
    case bootKernelPanic = "BOOT-KERNEL-PANIC"
}

/// Запись о событии запуска: что случилось, под каким кодом и на каком
/// основании.
///
/// `source` — файл улики (`qemu.log`, `console.log`, `guest.img`): по нему
/// человек или разработчик идёт смотреть подробности, и это единственное
/// «файл:строка», которое не устаревает вместе с номерами строк в исходниках.
///
/// Запись — **значение, а не строка**: `message` — ключ и аргументы, слова
/// появляются только на экране, на языке приложения. В файл журнала запись
/// попадает двумя строками: слова на языке записи (``line(render:)``) и
/// машиночитаемая часть с кодом и ключом (``detailsLine(render:)``). Разбор
/// журнала (`RunRecord/failure(in:)`, `RunRecord/isDetailsLine(_:)`) идёт по
/// вторым и по ключам, а не по словам, — поэтому смена языка не ломает
/// прочтение прошлых запусков.
public struct RunRecord: Equatable, Sendable {
    public var code: RunEventCode
    /// Что случилось — ключом и аргументами (`LocalizedMessage`), а не словами.
    public var message: LocalizedMessage
    /// Ключ сообщения-причины (`boot.failure.*`), если запись — отказ.
    ///
    /// Пишется в файл отдельным полем (`key=`): по нему код события читается
    /// из журнала на любом языке, а без него пришлось бы угадывать по словам.
    public var causeKey: String?
    /// Файл улики: `qemu.log`, `console.log`, путь образа. `nil` — улика в
    /// самом вердикте приложения.
    public var source: String?
    /// Сырая деталь: строка лога, код выхода, путь. Не переводится
    /// (``LocalizedMessage/untranslated(_:)``), но и словами быть может —
    /// поэтому тоже сообщение.
    public var detail: LocalizedMessage?

    public init(
        code: RunEventCode,
        message: LocalizedMessage,
        causeKey: String? = nil,
        source: String? = nil,
        detail: LocalizedMessage? = nil
    ) {
        self.code = code
        self.message = message
        self.causeKey = causeKey
        self.source = source
        self.detail = detail
    }

    /// Строка журнала: человеческий заголовок записи — только слова на языке
    /// приложения.
    ///
    /// ADR 0006: в журнале человек читает, что произошло, без машинных кодов.
    /// Код и улика не выброшены, а лежат отдельной строкой «Подробности»
    /// (``detailsLine(render:)``): их видно под раскрытием, и они уезжают с
    /// копией журнала, но не мешают первому взгляду.
    ///
    /// - Parameter render: как сообщение превращается в текст. Приложение
    ///   передаёт `coreText`, тест ядра и запись без каталога — `logText`
    ///   (ключ и аргументы).
    public func line(render: (LocalizedMessage) -> String = { $0.logText }) -> String {
        render(RunRecord.summary(self.message))
    }

    /// Техническая часть записи: код, ключ сообщения, файл улики, сырая деталь.
    ///
    /// Имена полей — токены формата, а не слова интерфейса: их не переводят,
    /// иначе строка перестала бы разбираться после смены языка.
    public func details(render: (LocalizedMessage) -> String = { $0.logText }) -> String {
        var parts = [
            "\(RunRecord.codeField)\(code.rawValue)",
            "\(RunRecord.keyField)\(causeKey ?? message.key)"
        ]
        if let source, !source.isEmpty { parts.append("\(RunRecord.sourceField)\(source)") }
        if let detail {
            let text = render(detail)
            if !text.isEmpty { parts.append("\(RunRecord.detailField)\(text)") }
        }
        return parts.joined(separator: " · ")
    }

    /// Строка «Подробности» в формате журнала: `details: code=BOOT-EXIT ·
    /// key=boot.failure.process.code · source=qemu.log · detail=…`.
    public func detailsLine(render: (LocalizedMessage) -> String = { $0.logText }) -> String {
        "\(RunRecord.detailsPrefix) \(details(render: render))"
    }

    /// Есть ли в строке код события.
    public func matches(_ line: String) -> Bool {
        line.contains("\(RunRecord.codeField)\(code.rawValue)")
            || line.contains("\(RunRecord.legacyCodeField)\(code.rawValue)")
    }
}

extension RunRecord {
    /// Префикс технической строки записи в журнале.
    ///
    /// Токен формата: он одинаков на любом языке интерфейса, иначе строка не
    /// разобралась бы после смены языка.
    public static let detailsPrefix = "details:"

    /// Префикс технической строки в журналах, записанных до выноса строк в
    /// каталог. Читается, чтобы архивы не потерялись.
    public static let legacyDetailsPrefix = "подробности:"

    /// Имена полей технической строки.
    static let codeField = "code="
    static let keyField = "key="
    static let sourceField = "source="
    static let detailField = "detail="
    /// Имя кода в журналах прежнего формата (`код BOOT-EXIT`).
    static let legacyCodeField = "код "

    /// Техническая ли строка журнала: код, улика, деталь.
    ///
    /// Строки такого вида экран журнала прячет под раскрытие «Подробности».
    /// Понимаются оба формата: `details:` (новый) и `подробности:` (архивы).
    public static func isDetailsLine(_ line: String) -> Bool {
        let text = RunLogLine.text(of: line)
        return text.hasPrefix(detailsPrefix) || text.hasPrefix(legacyDetailsPrefix)
    }

    /// Заголовок ли это записи журнала («итог: …»): его человек ищет глазами.
    ///
    /// Подпись заголовка берётся из каталога на **всех** языках: строка,
    /// записанная при русском интерфейсе, остаётся заголовком и после
    /// переключения на английский — и наоборот. Машинная форма
    /// (`journal.summary(…)`, её пишет ядро без каталога) узнаётся по ключу.
    public static func isHeadline(_ line: String) -> Bool {
        let text = RunLogLine.text(of: line)
        if text.hasPrefix("\(summaryKey)(") { return true }
        return summaryPrefixes.contains { text.hasPrefix($0) }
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

    /// Ключ каталога для заголовка записи: «итог: <что случилось>».
    static let summaryKey = "journal.summary"

    /// Ключ каталога для строки-вердикта: «отказ: <подпись>».
    ///
    /// Вердикт пишет приложение (`AppModel`) по этому ключу, поэтому подпись
    /// «отказ:» в файле зависит от языка записи — узнаём её по каталогу, а не
    /// по русскому слову.
    static let verdictKey = "journal.failure"

    /// Ключ каталога для начала строки гостя: «гость: …».
    static let guestKey = "journal.guest.prefix"

    /// Подпись заголовка в журналах прежнего формата (до каталога).
    static let legacySummaryPrefix = "итог:"

    /// Заголовок записи как сообщение: подпись из каталога плюс сама причина.
    static func summary(_ message: LocalizedMessage) -> LocalizedMessage {
        LocalizedMessage(summaryKey, .message(message))
    }

    /// Начала текстов ключа из каталога на всех языках: текст до первой
    /// подстановки, без хвостовых пробелов.
    ///
    /// Строку журнала надо узнавать, не зная языка записи: записали при
    /// русском, читаем при английском — подпись уже другая.
    static func catalogPrefixes(_ key: String) -> [String] {
        let catalog = StringsCatalog.bundled()
        var prefixes: [String] = []
        for language in catalog.languages {
            guard let template = catalog.translation(key, language: language) else { continue }
            let prefix = String(template.prefix { $0 != "%" })
                .trimmingCharacters(in: .whitespaces)
            if !prefix.isEmpty && !prefixes.contains(prefix) { prefixes.append(prefix) }
        }
        return prefixes
    }

    /// Подписи заголовка записи во всех языках каталога плюс старая русская.
    ///
    /// Считается один раз: каталог читается из бандла, а `isHeadline` зовётся
    /// на каждую строку журнала.
    static let summaryPrefixes: [String] = [legacySummaryPrefix] + catalogPrefixes(summaryKey)

    /// Начала строки-вердикта на всех языках каталога плюс старое русское.
    static let verdictPrefixes: [String] = ["отказ:"] + catalogPrefixes(verdictKey)

    /// Начала строки гостя на всех языках каталога плюс старое русское.
    static let guestPrefixes: [String] = ["гость:"] + catalogPrefixes(guestKey)

    /// Начала подписей отказа из каталога на всех языках: текст до первой
    /// подстановки.
    ///
    /// По ним строку журнала узнают, не зная языка записи: «процесс Docker
    /// завершился: код 1» и «the Docker process exited with code 1» — один и
    /// тот же отказ. Ключ едет вместе с началом, иначе два сообщения с одним
    /// кодом (`…exited` и `…exited with code %d`) было бы не различить.
    static func templatePrefixes(
        for keys: [(String, RunEventCode)]
    ) -> [(prefix: String, key: String, code: RunEventCode)] {
        let catalog = StringsCatalog.bundled()
        var table: [(prefix: String, key: String, code: RunEventCode)] = []
        for (key, code) in keys {
            for language in catalog.languages {
                guard let template = catalog.translation(key, language: language) else { continue }
                let prefix = String(template.prefix { $0 != "%" })
                    .trimmingCharacters(in: .whitespaces)
                guard !prefix.isEmpty else { continue }
                table.append((prefix, key, code))
            }
        }
        // Длинное начало проверяется раньше: «процесс Docker завершился: код »
        // точнее, чем «процесс Docker завершился».
        return table.sorted { $0.prefix.count > $1.prefix.count }
    }

    /// Шаблоны подписей отказа на всех языках каталога: код читается по началу
    /// строки, язык записи не важен.
    static let headlineTemplates: [(prefix: String, key: String, code: RunEventCode)] =
        templatePrefixes(for: headlineKeys)
}

extension RunRecord {
    /// Начало запуска: причина — сам факт подъёма движка.
    ///
    /// Ключ записи — `run.start.title`, а не текст примечания: примечание
    /// может быть готовой фразой вызывающего, и тогда ключом ему не стать.
    public static func start(note: LocalizedMessage) -> RunRecord {
        RunRecord(code: .start, message: note, causeKey: "run.start.title")
    }

    /// Конец запуска без отказа: причина уже названа в `RunEndReason`.
    public static func stop(_ reason: RunEndReason) -> RunRecord {
        RunRecord(code: code(for: reason), message: reason.label)
    }

    /// Среда восстановлена из файла состояния: сколько заняло до готовности.
    public static func restore(seconds: Int) -> RunRecord {
        RunRecord(
            code: .restore,
            message: .text("journal.restore.done"),
            source: SnapshotFiles.stateName,
            detail: .number("journal.restore.seconds", seconds)
        )
    }

    /// Снимок был и не подошёл: среда загружена с нуля, и это сказано вслух.
    public static func restoreDiscarded(reason: LocalizedMessage) -> RunRecord {
        RunRecord(
            code: .restoreDiscarded,
            message: SnapshotPolicy.incompatibleMessage,
            source: SnapshotFiles.stateName,
            detail: reason
        )
    }

    /// Отказ с известной причиной.
    public static func failure(_ failure: BootFailure, source: String? = nil) -> RunRecord {
        RunRecord(
            code: code(for: failure.kind),
            // Слова об итоге — по причине: «упал» только когда движок правда
            // перестал быть, иначе «не поднялся» (`BootFailure.endReason`).
            message: failure.endReason.label,
            // Ключ причины — то, по чему журнал разбирается на любом языке.
            causeKey: failure.headline.key,
            source: source,
            // Опора для «Подробностей»: техническая запись сообщения (ключ и
            // аргументы) — текст на языке приложения соберёт экран.
            detail: .untranslated(failure.detail ?? failure.headline.logText)
        )
    }

    /// Отказ по строкам самого запуска.
    ///
    /// Сначала ищем вердикт приложения (`отказ: …`) — в нём код выхода или
    /// сигнал. Если вердикта нет, ищем улику в логе движка и консоли гостя: по
    /// ней видно, на каком файле споткнулись.
    public static func failure(in lines: [String]) -> RunRecord? {
        let texts = lines.map(RunLogLine.text(of:))
        if let verdict = texts.last(where: { verdictHeadline($0) != nil }),
           let headline = verdictHeadline(verdict) {
            let code = code(forHeadline: headline)
            return RunRecord(
                code: code,
                // Улика есть, а итога нет: «упал» говорим только про вышедший
                // процесс (`BOOT-EXIT`), остальное — «не поднялся».
                message: code == .bootExit
                    ? RunEndReason.crashed.label
                    : RunEndReason.notReady.label,
                causeKey: key(forHeadline: headline),
                detail: .untranslated(headline)
            )
        }
        for text in texts.reversed() where !text.isEmpty {
            if let failure = EngineLogScan.failure(in: text) {
                return .failure(failure, source: evidenceSource(of: text))
            }
        }
        return nil
    }

    /// Подпись отказа из строки-вердикта. `nil` — строка не вердикт.
    ///
    /// Подпись (`отказ:` / `failure:`) — та, что была у приложения в момент
    /// записи: берём начала из каталога на всех языках плюс старое русское.
    static func verdictHeadline(_ text: String) -> String? {
        for prefix in verdictPrefixes where text.hasPrefix(prefix) {
            let headline = String(text.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespaces)
            return headline.isEmpty ? nil : headline
        }
        return nil
    }

    static func code(for reason: RunEndReason) -> RunEventCode {
        switch reason {
        case .manual: return .stopManual
        case .crashed: return .failureUnknown
        case .notReady: return .bootTooLong
        case .replaced: return .stopReplaced
        case .abandoned: return .stopAbandoned
        case .aborted: return .bootAborted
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
        case .imageImportFailed: return .bootImageImport
        case .dataDiskUnreadable: return .bootDataDisk
        case .noSpace: return .bootNoSpace
        case .acceleratorUnavailable: return .bootAccelerator
        case .mountFailed: return .bootMount
        case .progressTimeout: return .bootTimeout
        case .stageTimeout: return .bootTimeout
        case .tookTooLong: return .bootTooLong
        case .outOfMemory: return .bootAborted
        case .guestRebootLoop: return .bootRebootLoop
        case .guestKernelPanic: return .bootKernelPanic
        case .unknown: return .failureUnknown
        }
    }

    /// Код по вердикту приложения.
    ///
    /// Три пути, от надёжного к запасному: ключ сообщения (`boot.failure.no.space`
    /// или `boot.failure.no.space(10, 100)`) — так вердикт читается на любом
    /// языке; начало подписи из каталога на всех языках — так читается текст,
    /// уже записанный словами (в том числе журнал, записанный при другом
    /// языке интерфейса); старые русские подписи — так читаются архивы до
    /// выноса строк в каталог.
    static func code(forHeadline headline: String) -> RunEventCode {
        match(forHeadline: headline)?.code ?? .failureUnknown
    }

    /// Ключ сообщения по вердикту: `nil` — вердикт не опознан.
    static func key(forHeadline headline: String) -> String? {
        match(forHeadline: headline)?.key
    }

    /// Вердикт приложения → ключ сообщения и код события.
    static func match(forHeadline headline: String) -> (key: String, code: RunEventCode)? {
        for entry in headlineKeys
        where headline == entry.0 || headline.hasPrefix("\(entry.0)(") {
            return (entry.0, entry.1)
        }
        for entry in headlineTemplates where headline.hasPrefix(entry.prefix) {
            return (entry.key, entry.code)
        }
        for (marker, code) in headlineCodes where headline.contains(marker) {
            if let key = key(for: code) { return (key, code) }
        }
        return nil
    }

    /// Первый ключ, который даёт этот код: журналу нужен ключ причины.
    static func key(for code: RunEventCode) -> String? {
        headlineKeys.first { $0.1 == code }?.0
    }

    /// Коды по ключу сообщения: язык вердикта не важен.
    static let headlineKeys: [(String, RunEventCode)] = [
        ("boot.failure.process.exited", .bootExit),
        ("boot.failure.process.code", .bootExit),
        ("boot.failure.process.signal", .bootExit),
        ("boot.failure.image.missing", .bootImageMissing),
        ("boot.failure.image.empty", .bootImageEmpty),
        ("boot.failure.image.corrupt", .bootImageCorrupt),
        ("boot.failure.image.import", .bootImageImport),
        ("boot.failure.data.disk", .bootDataDisk),
        ("boot.failure.no.space", .bootNoSpace),
        ("boot.failure.accelerator", .bootAccelerator),
        ("boot.failure.mount", .bootMount),
        ("boot.failure.progress.timeout", .bootTimeout),
        ("boot.failure.stage.timeout", .bootTimeout),
        ("boot.failure.too.long", .bootTooLong),
        ("boot.failure.out.of.memory", .bootAborted),
        ("boot.failure.guest.reboot.loop", .bootRebootLoop),
        ("boot.failure.kernel.panic", .bootKernelPanic)
    ]

    /// Старые русские подписи: журналы, записанные до выноса строк в каталог.
    ///
    /// Это подстроки распознавания, а не текст интерфейса: их не переводят —
    /// они разбирают уже записанное. Отказы в порядке проверки: `процесс
    /// среды` — раньше `причина неизвестна`.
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
    ///
    /// Начала — то, что печатает сам гость (`гость:` / `guest:` из каталога,
    /// `console`): это не текст интерфейса, а начало чужой строки лога.
    static func evidenceSource(of text: String) -> String? {
        if text.hasPrefix("qemu:") { return "qemu.log" }
        if text.contains(".img") { return "guest.img" }
        if guestPrefixes.contains(where: { text.hasPrefix($0) }) || text.hasPrefix("console") {
            return "console.log"
        }
        return nil
    }
}
