// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Диск среды в том виде, в каком он передан движку в аргументах запуска
/// (`App/Sources/QEMUShim/shim.c`: `format=raw` у `guest.img` и `docker-data.img`).
///
/// Формат — не мелочь: `savevm` (снимок «внутрь образа») работает только с
/// образами, поддерживающими внутренние снапшоты, то есть с `qcow2`. На `raw`
/// QEMU отвечает «Device is writable but does not support snapshots». Поэтому
/// вопрос «почему не восстанавливается» начинается именно с этого значения.
public struct SnapshotDisk: Equatable, Sendable, Codable {
    public var fileName: String
    public var format: String

    public init(fileName: String, format: String) {
        self.fileName = fileName
        self.format = format
    }

    /// Поддерживает ли формат внутренние снапшоты QEMU.
    public var supportsSnapshots: Bool {
        format.lowercased() == "qcow2"
    }
}

/// Как движок снимает состояние машины.
///
/// Разница принципиальна и стоила владельцу двух заходов: `savevm` пишет
/// состояние **в образ диска** и требует `qcow2`, а миграция QEMU пишет
/// состояние **в отдельный файл** и работает на любом формате дисков. Пока это
/// не названо явно, любой разбор скатывается к «raw — значит нельзя», что для
/// пути с файлом неверно.
public enum SnapshotSaveMethod: String, Equatable, Sendable, Codable {
    /// Движок состояние не снимает вовсе.
    case none
    /// `savevm`: состояние уходит внутрь образа, нужен `qcow2`.
    case savevm
    /// `migrate` в `file:`: состояние пишется отдельным файлом, формат дисков
    /// не важен (`App/Sources/QEMUShim/shim.c`, `stead_qemu_save_state`).
    case fileMigration
}

/// Что движок умеет с состоянием машины — по факту, а не по замыслу.
///
/// Заполняет хост (`QEMUEngineHost`), а не ядро: ядро не имеет права
/// догадываться, вкомпилирован ли QEMU и какие аргументы ему дали.
public struct SnapshotCapability: Equatable, Sendable {
    public var disks: [SnapshotDisk]
    public var saveMethod: SnapshotSaveMethod
    /// Движок поднимает состояние из файла при старте (`-incoming file:`).
    public var canRestore: Bool
    /// Почему восстановление невозможно в этой сборке; `nil` — возможно.
    /// Текст технический, для журнала.
    public var restoreUnsupportedReason: String?

    public init(
        disks: [SnapshotDisk],
        saveMethod: SnapshotSaveMethod,
        canRestore: Bool,
        restoreUnsupportedReason: String? = nil
    ) {
        self.disks = disks
        self.saveMethod = saveMethod
        self.canRestore = canRestore
        self.restoreUnsupportedReason = restoreUnsupportedReason
    }

    /// Диски, на которых `savevm` откажет: не `qcow2`.
    public var disksWithoutSnapshots: [String] {
        disks.filter { !$0.supportsSnapshots }.map(\.fileName)
    }
}

/// Почему сохранение или восстановление сейчас не состоится.
///
/// У каждой причины два текста: ``technical`` — для журнала запусков (там
/// машинные коды и форматы разрешены и нужны), ``human`` — для экрана (без
/// «снимок», «среда», «движок», «qemu»: словарь интерфейса,
/// `openspec/specs/ui-terminology/spec.md`).
public enum SnapshotBlocker: Equatable, Sendable {
    /// Движок не поднимает состояние из файла: пути восстановления нет вовсе.
    case engineCannotRestore(String)
    /// `savevm` на дисках, которые снапшоты не поддерживают.
    case savevmNeedsQcow2(disks: [String])
    /// Движок состояние не снимает вовсе.
    case engineCannotSave
    /// Ни готового файла состояния, ни недописанного нет.
    case noStateFile(lastSaveFailure: String?)
    /// Есть только `.part`: снятие оборвалось на середине. `lastSaveFailure` —
    /// чем кончилась прошлая попытка, если она успела записать причину: без неё
    /// `interrupted` выглядел приговором без объяснения.
    case partialStateOnly(bytes: Int64, lastSaveFailure: String?)
    /// Файл состояния есть, но пуст.
    case emptyStateFile(bytes: Int64)
    /// Файл состояния есть, но это не состояние QEMU: нет магии `QEVM`.
    /// `-incoming` с таким файлом не отвечает ошибкой, а зовёт `exit()`.
    case corruptState(bytes: Int64)
    /// Размер файла не тот, что записан при снятии: файл обрезан или подменён.
    case sizeMismatch(expected: Int64, actual: Int64)
    /// Файл состояния есть, а отпечатка сборки к нему нет.
    case stateWithoutManifest
    /// Отпечаток не читается.
    case unreadableManifest(String)
    /// Отпечаток относится к другой сборке/ресурсам.
    case stale(ColdBootReason)
    /// Отпечаток не подтверждает, что состояние снято из готовой среды:
    /// `valid` отсутствует или `false`. Ровно так выглядит снимок, снятый
    /// посреди загрузки, — восстановление из него и давало «нет ответа».
    case snapshotNotValid
    /// Набор дисков в отпечатке не совпадает с тем, с которым поднимается
    /// QEMU: снимок не на чем восстановить.
    case disksMismatch(snapshot: [String], current: [String])
    /// Места под файл состояния не хватает.
    case noSpace(freeMB: Int, neededMB: Int)
    /// Прошлая попытка снять состояние провалилась — с причиной от движка.
    case saveFailed(String)
    /// Движок отказал при старте из файла состояния.
    case engineRefused(String)

    /// Для журнала запусков: формат, файл, байты — всё, что нужно разбирать.
    ///
    /// Первым в строке идёт ``code`` — он не меняется вместе с формулировкой,
    /// поэтому по журналу можно считать причины, не разбирая русский текст.
    public var technical: String {
        switch self {
        case .engineCannotRestore(let reason):
            return "Docker не поднимает состояние из файла: \(reason)"
        case .savevmNeedsQcow2(let disks):
            return "диски в format=raw (\(disks.joined(separator: ", "))): savevm на raw отказывает, нужен qcow2"
        case .engineCannotSave:
            return "Docker не снимает состояние машины"
        case .noStateFile(let last):
            guard let last, !last.isEmpty else {
                return "файла состояния нет (vmstate.bin отсутствует)"
            }
            return "файла состояния нет (vmstate.bin отсутствует); прошлая попытка сохранить: \(last)"
        case .partialStateOnly(let bytes, let last):
            let head = "есть только недописанный vmstate.bin.part (\(bytes / 1_000_000) МБ): снятие состояния не закончилось"
            guard let last, !last.isEmpty else { return head }
            return "\(head); прошлая попытка: \(last)"
        case .emptyStateFile(let bytes):
            return "файл состояния пуст (\(bytes) байт)"
        case .corruptState(let bytes):
            return "файл состояния повреждён (\(bytes) байт, магии QEVM нет)"
        case .sizeMismatch(let expected, let actual):
            return "размер файла состояния не тот, что при снятии: было \(expected) байт, сейчас \(actual)"
        case .stateWithoutManifest:
            return "файл состояния есть, а отпечатка vmstate.json нет"
        case .unreadableManifest(let reason):
            return "отпечаток vmstate.json не читается: \(reason)"
        case .stale(let reason):
            return "состояние снято другой сборкой: \(reason.description)"
        case .snapshotNotValid:
            return "снимок снят не из готового Docker (в отпечатке нет valid: true)"
        case .disksMismatch(let snapshot, let current):
            let before = snapshot.isEmpty ? "набор неизвестен" : snapshot.joined(separator: ", ")
            return "набор дисков не совпадает: в снимке (\(before)), сейчас (\(current.joined(separator: ", ")))"
        case .noSpace(let freeMB, let neededMB):
            return "мало места под файл состояния: нужно \(neededMB) МБ, свободно \(freeMB) МБ"
        case .saveFailed(let reason):
            return "снятие состояния не удалось: \(reason)"
        case .engineRefused(let reason):
            return "Docker отказал при восстановлении: \(reason)"
        }
    }

    /// Машинный код причины — один на каждый случай, без текста.
    ///
    /// Требование карточки: «один понятный код причины на каждый случай: нет
    /// места, оборвано, нет qcow2, таймаут». Код стоит первым в строке журнала,
    /// поэтому причина видна и скрипту, и человеку.
    public var code: String {
        switch self {
        case .engineCannotRestore: return "no-restore-path"
        case .savevmNeedsQcow2: return "need-qcow2"
        case .engineCannotSave: return "engine-cannot-save"
        case .noStateFile: return "no-state"
        case .partialStateOnly: return "interrupted"
        case .emptyStateFile: return "empty-state"
        case .corruptState: return "corrupt-state"
        case .sizeMismatch: return "size-mismatch"
        case .stateWithoutManifest: return "no-manifest"
        case .unreadableManifest: return "manifest-unreadable"
        case .stale: return "stale"
        case .snapshotNotValid: return "invalid-mark"
        case .disksMismatch: return "disks-changed"
        case .noSpace: return "no-space"
        case .saveFailed: return "save-failed"
        case .engineRefused: return "engine-refused"
        }
    }

    /// Снимок обязан исчезнуть, а не ждать следующего запуска.
    ///
    /// Файл состояния, из которого нельзя восстановиться, нельзя и оставлять:
    /// каждый следующий запуск упирался бы в ту же причину, а «Восстановление
    /// недоступно» висело бы навсегда. Удаление — с причиной в журнале
    /// (`RunRecord.restoreDiscarded`), чтобы это не выглядело тихим сбросом.
    ///
    /// Место на диске и возможности движка (`no-state`, `no-space`,
    /// `no-restore-path`) сюда не входят: снимка нет, убирать нечего, а
    /// причина — про эту попытку, а не про файл.
    public var warrantsDiscard: Bool {
        switch self {
        case .partialStateOnly, .emptyStateFile, .corruptState, .sizeMismatch,
             .stateWithoutManifest, .unreadableManifest, .stale,
             .snapshotNotValid, .disksMismatch:
            return true
        case .engineCannotRestore, .savevmNeedsQcow2, .engineCannotSave,
             .noStateFile, .noSpace, .saveFailed, .engineRefused:
            return false
        }
    }

    /// Для экрана: что произошло и без внутренних слов.
    public var human: LocalizedMessage {
        switch self {
        case .engineCannotRestore:
            return .text("snapshot.blocker.engine.cannot.restore")
        case .savevmNeedsQcow2:
            return .text("snapshot.blocker.savevm.needs.qcow2")
        case .engineCannotSave:
            return .text("snapshot.blocker.engine.cannot.save")
        case .noStateFile(let last):
            return last == nil
                ? .text("snapshot.blocker.no.state")
                : .text("snapshot.blocker.last.save.failed")
        case .partialStateOnly:
            return .text("snapshot.blocker.partial")
        case .emptyStateFile:
            return .text("snapshot.blocker.empty")
        case .corruptState:
            return .text("snapshot.blocker.corrupt")
        case .sizeMismatch:
            return .text("snapshot.blocker.incomplete")
        case .stateWithoutManifest:
            return .text("snapshot.blocker.incomplete")
        case .unreadableManifest:
            return .text("snapshot.blocker.corrupt")
        case .stale(let reason):
            // Тексты `ColdBootReason` написаны для журнала и содержат «среда»,
            // «движок»: на экране эти слова запрещены
            // (`openspec/specs/ui-terminology/spec.md`).
            switch reason {
            case .noSnapshot: return .text("snapshot.blocker.no.state")
            case .appUpdated: return .text("snapshot.blocker.app.updated")
            case .qemuChanged: return .text("snapshot.blocker.engine.updated")
            case .guestImageChanged: return .text("snapshot.blocker.image.updated")
            case .resourcesChanged: return .text("snapshot.blocker.resources.changed")
            case .snapshotInvalid: return .text("snapshot.blocker.not.valid")
            case .disksChanged: return .text("snapshot.blocker.disks.changed")
            }
        case .snapshotNotValid:
            return .text("snapshot.blocker.not.valid")
        case .disksMismatch:
            return .text("snapshot.blocker.disks.changed")
        case .noSpace(let freeMB, let neededMB):
            return LocalizedMessage("snapshot.blocker.no.space", .number(neededMB), .number(freeMB))
        case .saveFailed:
            return .text("snapshot.blocker.last.save.failed")
        case .engineRefused:
            return .text("snapshot.blocker.engine.refused")
        }
    }
}

/// Итог проверки: что мешает восстановлению и что мешает сохранению.
///
/// Два списка, а не один: «сохранить нельзя» и «восстановиться нельзя» — разные
/// ответы. Состояние, снятое миграцией в файл, восстанавливается и на raw-дисках;
/// а `savevm` на тех же дисках отказывает. Одна общая причина соврала бы в
/// одном из двух случаев.
public struct SnapshotDiagnosis: Equatable, Sendable {
    public var restoreBlockers: [SnapshotBlocker]
    public var saveBlockers: [SnapshotBlocker]

    public init(restoreBlockers: [SnapshotBlocker] = [], saveBlockers: [SnapshotBlocker] = []) {
        self.restoreBlockers = restoreBlockers
        self.saveBlockers = saveBlockers
    }

    /// Восстановление состоится, только если причин нет вовсе.
    public var isRestorable: Bool { restoreBlockers.isEmpty }

    /// Главная причина — первая по важности.
    public var primary: SnapshotBlocker? { restoreBlockers.first }

    /// Строка на экран ровно в том виде, который просил владелец.
    public var notice: LocalizedMessage? {
        primary.map { LocalizedMessage("snapshot.notice", .message($0.human)) }
    }

    /// Техническая причина для журнала и «Подробностей».
    public var technical: String? { primary?.technical }
}

/// Правило «восстанавливаться или грузиться с нуля» — вместе с причиной.
///
/// Чистая функция: на вход только факты (возможности движка, размеры файлов,
/// отпечаток), на выход — списки причин. Поэтому «почему не восстановилось»
/// проверяется тестом, а не прогоном на телефоне.
public enum SnapshotGate {
    public static func diagnose(
        capability: SnapshotCapability,
        stateBytes: Int64?,
        partialBytes: Int64?,
        manifest: SnapshotManifest?,
        manifestError: String?,
        currentFingerprint: RuntimeFingerprint,
        requestedMemoryMB: Int,
        requestedCPUCount: Int,
        requestedDiskSizeGB: Int,
        lastSaveFailure: String? = nil,
        freeMB: Int? = nil,
        /// Похож ли файл состояния на состояние QEMU (магия `QEVM`). Файл,
        /// который не читается движком, — не снимок, даже если размер сходится.
        stateLooksValid: Bool = true
    ) -> SnapshotDiagnosis {
        var save: [SnapshotBlocker] = []
        switch capability.saveMethod {
        case .none:
            save.append(.engineCannotSave)
        case .savevm:
            let offending = capability.disksWithoutSnapshots
            if !offending.isEmpty { save.append(.savevmNeedsQcow2(disks: offending)) }
        case .fileMigration:
            break
        }
        if let freeMB, freeMB < requestedMemoryMB {
            save.append(.noSpace(freeMB: freeMB, neededMB: requestedMemoryMB))
        }

        var restore: [SnapshotBlocker] = []
        if !capability.canRestore {
            restore.append(.engineCannotRestore(capability.restoreUnsupportedReason ?? "нет пути загрузки состояния"))
        }
        switch (stateBytes, partialBytes) {
        case (nil, nil):
            restore.append(.noStateFile(lastSaveFailure: lastSaveFailure))
        case (nil, .some(let bytes)):
            restore.append(.partialStateOnly(bytes: bytes, lastSaveFailure: lastSaveFailure))
        case (.some(let bytes), _):
            if bytes <= 0 {
                restore.append(.emptyStateFile(bytes: bytes))
            } else if !stateLooksValid {
                restore.append(.corruptState(bytes: bytes))
            } else if let expected = manifest?.stateBytes, expected != bytes {
                // Размер записан при снятии: другой означает обрезанный или
                // подменённый файл, и `-incoming` с ним не спорит — выходит.
                restore.append(.sizeMismatch(expected: expected, actual: bytes))
            } else if let manifestError, !manifestError.isEmpty {
                restore.append(.unreadableManifest(manifestError))
            } else if manifest == nil {
                restore.append(.stateWithoutManifest)
            } else {
                let decision = SnapshotPolicy.decide(
                    snapshot: manifest,
                    currentFingerprint: currentFingerprint,
                    requestedMemoryMB: requestedMemoryMB,
                    requestedCPUCount: requestedCPUCount,
                    requestedDiskSizeGB: requestedDiskSizeGB,
                    currentDisks: capability.disks
                )
                if case .coldBoot(let reason) = decision {
                    switch reason {
                    case .snapshotInvalid:
                        restore.append(.snapshotNotValid)
                    case .disksChanged:
                        restore.append(.disksMismatch(
                            snapshot: manifest?.disks.map(\.fileName) ?? [],
                            current: capability.disks.map(\.fileName)
                        ))
                    default:
                        restore.append(.stale(reason))
                    }
                }
            }
        }
        return SnapshotDiagnosis(restoreBlockers: restore, saveBlockers: save)
    }
}

/// Строки журнала запусков про состояние машины.
///
/// Токены `snapshot.save`, `snapshot.restore`, `boot.cold` — не украшение:
/// по ним владелец и разбор ищут ответ, не догадываясь, как эта строка названа.
/// Префикс ставит `RunLogLine`, поэтому здесь только текст.
///
/// В каждой строке отказа есть `код=…`: «сохранение не удалось» без кода
/// заставляет читать весь журнал, чтобы понять, чего не хватило — места,
/// времени или поддержки в движке.
public enum SnapshotJournal {
    public static func saved(file: String, bytes: Int64, seconds: Double) -> String {
        let megabytes = bytes / 1_000_000
        let took = String(format: "%.1f", seconds)
        // `ok` — тот же токен, что у `snapshot.restore: ok`: приёмка карточки
        // ищет успех по нему, а не по свободной формулировке. «Состояние снято»
        // осталось: по этим словам строку находят прежние разборы и QA-кейсы.
        return "snapshot.save: ok — состояние снято, \(file), \(megabytes) МБ за \(took) с"
    }

    public static func saveRefused(_ blocker: SnapshotBlocker) -> String {
        "snapshot.save: отказ — код=\(blocker.code); \(blocker.technical)"
    }

    /// Начало съёмки: пишется **до** вызова движка.
    ///
    /// Строка «состояние снято» появляется только после того, как файл дописан
    /// (4–5 с на 350 МБ). Если приложение убьют в этом окне (запуск #102, 13.12:
    /// пауза 23:24:40, «фон» 23:24:41, дальше ни строки), журнал молчал бы
    /// вовсе, и «снимка нет» было бы не отличить от «снимок не снимали».
    /// Поэтому начало попытки называется заранее, а на следующем старте
    /// причину называют по оставшемуся `vmstate.bin.part`.
    public static func saveStarted(_ reason: String) -> String {
        "snapshot.save: начинаю — \(reason)"
    }

    /// Запись не удалась по причине от движка или от системы.
    public static func saveFailed(_ failure: SnapshotSaveFailure, detail: String? = nil) -> String {
        var line = "snapshot.save: отказ — код=\(failure.rawValue); \(failure.technical)"
        guard let detail, !detail.isEmpty else { return line }
        line += " (\(detail))"
        return line
    }

    /// Пропуск с причиной: `snapshot.save: пропуск, причина=…`.
    ///
    /// Пропуск — это не отказ: движок ничего не пытался писать ИЛИ писать было
    /// нечего. Формат один на все пропуски, потому что владелец ищет причину по
    /// слову `пропуск`, а не по пяти разным формулировкам. Машинный код (если он
    /// есть) идёт в скобках: по нему считают, чего именно не хватило.
    public static func saveSkipped(_ reason: String, code: String? = nil) -> String {
        var line = "snapshot.save: пропуск, причина=\(reason)"
        guard let code, !code.isEmpty else { return line }
        return line + " (код=\(code))"
    }

    /// Сразу после восстановления состояние писать нечего: снимок только что
    /// был. Строка нужна как доказательство — иначе «записи нет» неотличимо от
    /// «запись не сработала».
    public static func saveSkippedRestored() -> String {
        "snapshot.save: пропуск, причина=снимок только что восстановлен — перезаписывать нечего"
    }

    /// Состояние не менялось с последнего снимка: ни контейнеров, ни образов, ни
    /// томов, ни настроек. Уход в фон в этом случае не пишет 350 МБ.
    public static func saveSkippedUnchanged() -> String {
        "snapshot.save: пропуск, причина=состояние не менялось"
    }

    /// Перед новой съёмкой убран недописанный файл прошлой попытки.
    ///
    /// Пишется всегда, когда такой файл был: иначе «попытка не удалась» и
    /// «попытки не было» снова сливаются в одно.
    public static func stalePartialRemoved(bytes: Int64) -> String {
        "snapshot.save: убираю недописанный \(SnapshotFiles.partialName) (\(bytes / 1_000_000) МБ) — прошлая запись оборвалась"
    }

    /// Повтор съёмки после отказа: он один, и он назван в журнале, чтобы по
    /// логу было видно — приложение пыталось, а не сдалось.
    public static func saveRetry(_ failure: SnapshotSaveFailure, attempt: Int, of total: Int) -> String {
        "snapshot.save: повтор — код=\(failure.rawValue); попытка \(attempt) из \(total)"
    }

    /// На старте: `.part` — сирота, из неё не восстановиться, но и приговором
    /// она быть не должна. Убрали и проверили ещё раз.
    public static func restoreRetry(afterRemoving bytes: Int64, reason: String?) -> String {
        var line = "snapshot.restore: повтор — недописанный \(SnapshotFiles.partialName) (\(bytes / 1_000_000) МБ) удалён, проверяю снова"
        guard let reason, !reason.isEmpty else { return line }
        line += "; было: \(reason)"
        return line
    }

    public static func restored(file: String) -> String {
        "snapshot.restore: состояние поднято из \(file)"
    }

    /// Гость после восстановления действительно выполняется.
    ///
    /// Токен `ok (running)` / `ok (paused→cont, status=running)` — не украшение:
    /// по нему видно, пришёл снимок рабочим или гость стоял в паузе и её
    /// пришлось снимать. `status=running` — тот же ответ `query-status`, по
    /// которому правило признало восстановление доказанным: разбор журнала
    /// ищет его буквально. За ним идёт `query-status` по шагам — след, а не
    /// обещание.
    public static func restoreOK(_ report: RestoreResumeReport) -> String {
        let head: String = switch report.way {
        case .running:
            "snapshot.restore: ok (running)"
        case .resumedFromPause:
            "snapshot.restore: ok (paused→cont, status=running)"
        }
        guard !report.trail.isEmpty else { return head }
        return head + "; query-status: " + report.trail.joined(separator: " → ")
    }

    /// Гость не пошёл: причина с кодом и уликой из QMP.
    public static func restoreStalled(_ stall: RestoreStall) -> String {
        "snapshot.restore: отказ — код=\(stall.code); \(stall.reason)"
    }

    /// Восстановление доказано: демон ответил, и вот сколько это заняло.
    ///
    /// Отдельная строка от `restored` (решение) и от `итог:` (запись запуска):
    /// по `snapshot.restore: ok` видно, что перезаход действительно обошёлся без
    /// холодной загрузки, а секунды — это «до ответа демона», а не «до старта».
    public static func restoreSucceeded(file: String, seconds: Int) -> String {
        "snapshot.restore: ok — состояние поднято из \(file), до ответа демона \(seconds) с"
    }

    public static func restoreRefused(_ blocker: SnapshotBlocker) -> String {
        "snapshot.restore: отказ — код=\(blocker.code); \(blocker.technical)"
    }

    public static func coldBoot(_ blocker: SnapshotBlocker) -> String {
        "boot.cold: причина — код=\(blocker.code); \(blocker.technical)"
    }
}
