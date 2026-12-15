// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Everything that has to match for a snapshot to be restorable.
///
/// QEMU saves the whole machine: a snapshot taken by a different build, with a
/// different amount of RAM or a different guest image, either fails to load or
/// loads into a subtly broken guest. Checking this before starting is cheaper
/// than debugging a hang.
public struct RuntimeFingerprint: Equatable, Sendable, Codable {
    public var appVersion: String
    public var qemuVersion: String
    public var guestImageDigest: String

    public init(appVersion: String, qemuVersion: String, guestImageDigest: String) {
        self.appVersion = appVersion
        self.qemuVersion = qemuVersion
        self.guestImageDigest = guestImageDigest
    }
}

/// Отпечаток образа гостя в штампе снимка.
///
/// Штамп — это `guest`, а у временных снимков ещё `|images:<хеш набора
/// образов>`. Золотой снимок не зависит от пользовательских образов: они
/// лежат в `Store/oci.iso` (vdc) и подключаются отдельно, поэтому его
/// сравнивают только по части `guest`.
public enum SnapshotStamp {
    public static let imagesSeparator = "|images:"

    public static func guestOnly(_ stamp: String) -> String {
        guard let range = stamp.range(of: imagesSeparator) else { return stamp }
        return String(stamp[..<range.lowerBound])
    }
}

/// Какой это снимок: золотой (одна точка отката после первой настройки) или
/// временный (цепочка последних состояний при уходе в фон и выключении).
public enum SnapshotKind: String, Equatable, Sendable, Codable {
    case golden
    case temporary
}

/// Итог снимка. Прерванная запись не считается успешной: статус пишется в
/// отпечаток только после того, как файл состояния дописан и переименован.
public enum SnapshotStatus: String, Equatable, Sendable, Codable {
    case ok
    case failed
}

/// Почему снят временный снимок: видно в списке и в журнале.
public enum SnapshotReason: String, Equatable, Sendable, Codable {
    case background
    case shutdown
    case manual

    /// Для журнала запусков.
    public var message: LocalizedMessage {
        switch self {
        case .background: return .text("journal.snapshot.reason.background")
        case .shutdown: return .text("journal.snapshot.reason.shutdown")
        case .manual: return .text("journal.snapshot.reason.manual")
        }
    }

    /// Для экрана: короткое слово в строке списка.
    public var title: LocalizedMessage {
        switch self {
        case .background: return .text("snapshot.reason.background")
        case .shutdown: return .text("snapshot.reason.shutdown")
        case .manual: return .text("snapshot.reason.manual")
        }
    }
}

public struct SnapshotManifest: Equatable, Sendable, Codable {
    public var fingerprint: RuntimeFingerprint
    public var memoryMB: Int
    public var cpuCount: Int
    public var diskSizeGB: Int
    public var createdAt: Date
    /// Снимок снят из **готового** состояния: движок отвечал на `/version` и
    /// список контейнеров читался. Запись без этого признака (или с `false`)
    /// не восстанавливается никогда: именно так выглядит состояние, снятое
    /// посреди загрузки, — восстановление из него и давало «нет ответа».
    public var valid: Bool
    /// Ровно тот набор дисков, с которым состояние снимали (порядок и формат
    /// важны: снимок QEMU поднимается только на том же наборе `-drive`).
    /// Пустой список — набор неизвестен, и такой снимок не подходит.
    public var disks: [SnapshotDisk]
    /// Сколько байт было в файле состояния на момент снятия. Сверяется перед
    /// восстановлением: другой размер — файл обрезан или подменён, и
    /// `-incoming` с ним не отвечает ошибкой, а уносит приложение.
    /// `nil` — размер не записан (отпечаток прежней сборки).
    public var stateBytes: Int64?
    /// Золотой или временный. `nil` у отпечатков прежней сборки — имя каталога
    /// (`golden` или `temp-N`) всё равно говорит это однозначно.
    public var kind: SnapshotKind?
    /// Успешность снятия. `nil` в старых отпечатках читается как `ok`, если
    /// файл состояния цел и `valid == true`, иначе `failed`.
    public var status: SnapshotStatus?
    /// Повод снятия временного снимка (фон, выключение, вручную).
    public var reason: SnapshotReason?
    /// Версия Docker, которая ответила на `/version` в момент создания золотого.
    public var dockerVersion: String?

    public init(
        fingerprint: RuntimeFingerprint,
        memoryMB: Int,
        cpuCount: Int,
        diskSizeGB: Int,
        createdAt: Date = Date(),
        valid: Bool = true,
        disks: [SnapshotDisk] = [],
        stateBytes: Int64? = nil,
        kind: SnapshotKind? = nil,
        status: SnapshotStatus? = nil,
        reason: SnapshotReason? = nil,
        dockerVersion: String? = nil
    ) {
        self.fingerprint = fingerprint
        self.memoryMB = memoryMB
        self.cpuCount = cpuCount
        self.diskSizeGB = diskSizeGB
        self.createdAt = createdAt
        self.valid = valid
        self.disks = disks
        self.stateBytes = stateBytes
        self.kind = kind
        self.status = status
        self.reason = reason
        self.dockerVersion = dockerVersion
    }

    private enum CodingKeys: String, CodingKey {
        case fingerprint, memoryMB, cpuCount, diskSizeGB, createdAt, valid, disks, stateBytes
        case kind, status, reason, dockerVersion
    }

    /// Отпечаток прежних сборок не содержал `valid` и набора дисков. Такой
    /// снимок не доверяется: `valid` читается как `false`, диски — как пустой
    /// набор. Иначе файл, снятый посреди загрузки до этой правки, продолжал бы
    /// восстанавливаться и вешать следующий запуск.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fingerprint = try container.decode(RuntimeFingerprint.self, forKey: .fingerprint)
        memoryMB = try container.decode(Int.self, forKey: .memoryMB)
        cpuCount = try container.decode(Int.self, forKey: .cpuCount)
        diskSizeGB = try container.decode(Int.self, forKey: .diskSizeGB)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        valid = try container.decodeIfPresent(Bool.self, forKey: .valid) ?? false
        disks = try container.decodeIfPresent([SnapshotDisk].self, forKey: .disks) ?? []
        stateBytes = try container.decodeIfPresent(Int64.self, forKey: .stateBytes)
        kind = try container.decodeIfPresent(SnapshotKind.self, forKey: .kind)
        status = try container.decodeIfPresent(SnapshotStatus.self, forKey: .status)
        reason = try container.decodeIfPresent(SnapshotReason.self, forKey: .reason)
        dockerVersion = try container.decodeIfPresent(String.self, forKey: .dockerVersion)
    }
}

public enum StartDecision: Equatable, Sendable {
    case restoreSnapshot
    case coldBoot(reason: ColdBootReason)

    public var isRestore: Bool {
        if case .restoreSnapshot = self { return true }
        return false
    }
}

public enum ColdBootReason: String, Equatable, Sendable {
    case noSnapshot
    case appUpdated
    case qemuChanged
    case guestImageChanged
    case resourcesChanged
    /// Отпечаток не подтверждает, что состояние снято из готовой среды
    /// (`valid` отсутствует или `false`).
    case snapshotInvalid
    /// Набор дисков в отпечатке не совпадает с тем, с которым запускается
    /// QEMU: состояние поднимать не на чем.
    case disksChanged

    /// Причина для журнала: ключ и аргументы, слова — из каталога.
    ///
    /// `description` у причины нет намеренно: случайная интерполяция показала
    /// бы ключ, а не текст, и это видно на ревью (``LocalizedMessage``).
    public var message: LocalizedMessage {
        switch self {
        case .noSnapshot: return .text("journal.cold.reason.no.snapshot")
        case .appUpdated: return .text("journal.cold.reason.app.updated")
        case .qemuChanged: return .text("journal.cold.reason.docker.changed")
        case .guestImageChanged: return .text("journal.cold.reason.image.changed")
        case .resourcesChanged: return .text("journal.cold.reason.resources.changed")
        case .snapshotInvalid: return .text("journal.cold.reason.invalid")
        case .disksChanged: return .text("journal.cold.reason.disks.changed")
        }
    }
}

/// Что лежит на диске рядом с образами и как это называется.
///
/// Файл состояния и манифест лежат парой: манифест пишется **после** того, как
/// файл состояния дописан и переименован из `.part`. Оборванная запись в фоне
/// (iOS усыпила приложение) оставляет `.part`, а не «снимок», из которого потом
/// пытались бы восстановиться.
public enum SnapshotFiles {
    /// Состояние машины целиком: память, VCPU, устройства (QEMU migration).
    public static let stateName = "vmstate.bin"
    /// Куда пишется состояние, пока не дописано.
    public static let partialName = "vmstate.bin.part"
    /// Отпечаток: с чем снимок совместим и когда снят.
    public static let manifestName = "vmstate.json"
    /// Итог последней попытки снять состояние: его читает следующий запуск,
    /// чтобы сказать причину, а не молча грузиться с нуля.
    public static let attemptName = "vmstate.attempt.json"
}

/// Итог одной попытки снять состояние машины.
///
/// Пишется в каталог среды сразу после попытки, потому что следующий процесс
/// приложения уже не застаёт её в памяти: он видит только файлы. Без этой
/// записи «снимок не снялся» выглядит как «снимка не было» — именно так
/// холодная загрузка и оставалась молчаливой.
public struct SnapshotAttempt: Equatable, Sendable, Codable {
    public enum Result: String, Equatable, Sendable, Codable {
        /// Состояние снято и зафиксировано.
        case saved
        /// Попытка была и провалилась — с причиной.
        case failed
        /// Попытки не было: например, приложение ушло в фон до готовности.
        case skipped
    }

    public var result: Result
    /// Причина отказа или пропуска — сообщением ядра: слова выбирает экран,
    /// техническая часть движка едет аргументом как есть.
    public var reason: LocalizedMessage?
    /// Машинный код причины: `timeout`, `no-space`, `interrupted`, … — по нему
    /// следующий запуск называет причину, не разбирая текст.
    public var code: String?
    public var bytes: Int64?
    public var seconds: Double?
    public var at: Date

    public init(
        result: Result,
        reason: LocalizedMessage? = nil,
        code: String? = nil,
        bytes: Int64? = nil,
        seconds: Double? = nil,
        at: Date = Date()
    ) {
        self.result = result
        self.reason = reason
        self.code = code
        self.bytes = bytes
        self.seconds = seconds
        self.at = at
    }

    private enum CodingKeys: String, CodingKey {
        case result, reason, code, bytes, seconds, at
    }

    /// Чтение с оглядкой на прежний формат: тогда причина была готовой русской
    /// строкой, и такой файл обязан читаться — иначе после обновления «прошлая
    /// попытка» исчезла бы и отказ снова стал бы молчаливым.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        result = try container.decode(Result.self, forKey: .result)
        if let message = try? container.decodeIfPresent(LocalizedMessage.self, forKey: .reason) {
            reason = message
        } else if let text = try? container.decodeIfPresent(String.self, forKey: .reason) {
            reason = .untranslated(text)
        } else {
            reason = nil
        }
        code = try container.decodeIfPresent(String.self, forKey: .code)
        bytes = try container.decodeIfPresent(Int64.self, forKey: .bytes)
        seconds = try container.decodeIfPresent(Double.self, forKey: .seconds)
        at = try container.decode(Date.self, forKey: .at)
    }

    /// Причина для журнала: `nil`, если попытка удалась.
    ///
    /// Код идёт первым: `код=timeout; движок не дописал файл состояния`. Старые
    /// записи без кода читаются как есть — они и есть причина, просто без метки.
    public var failureReason: LocalizedMessage? {
        guard result != .saved else { return nil }
        let text = reason ?? (result == .skipped
            ? .text("journal.snapshot.attempt.none")
            : .text("journal.snapshot.attempt.no.reason"))
        guard let code, !code.isEmpty else { return text }
        return LocalizedMessage("journal.snapshot.attempt.reason", .text(code), .message(text))
    }
}

public enum SnapshotPolicy {
    /// Что сказать человеку, когда снимок есть, но он от другой сборки:
    /// молчаливая холодная загрузка выглядит как сброс среды.
    ///
    /// ``incompatibleMessage`` — та же правда для журнала запусков (машинная
    /// запись, карточка `t_16fb7504`); на экран идёт сообщение с ключом.
    public static let incompatible = LocalizedMessage.text("snapshot.incompatible")

    /// Текст записи журнала: ключ и слова каталога, формат журнала живёт
    /// отдельной карточкой.
    public static let incompatibleMessage = LocalizedMessage.text("journal.snapshot.incompatible")

    /// Решение с учётом того, что манифест без файла состояния — не снимок:
    /// файл могли не дописать, и восстанавливаться из него нечем.
    public static func decide(
        snapshot: SnapshotManifest?,
        stateExists: Bool,
        currentFingerprint: RuntimeFingerprint,
        requestedMemoryMB: Int,
        requestedCPUCount: Int,
        requestedDiskSizeGB: Int,
        currentDisks: [SnapshotDisk] = []
    ) -> StartDecision {
        guard stateExists else { return .coldBoot(reason: .noSnapshot) }
        return decide(
            snapshot: snapshot,
            currentFingerprint: currentFingerprint,
            requestedMemoryMB: requestedMemoryMB,
            requestedCPUCount: requestedCPUCount,
            requestedDiskSizeGB: requestedDiskSizeGB,
            currentDisks: currentDisks
        )
    }

    /// Текст для журнала запусков: восстановление или почему его не было.
    public static func note(for decision: StartDecision) -> LocalizedMessage {
        switch decision {
        case .restoreSnapshot:
            return .text("journal.snapshot.restored.state")
        case .coldBoot(.noSnapshot):
            return .text("journal.snapshot.absent")
        case .coldBoot(let reason):
            return LocalizedMessage(
                "journal.snapshot.incompatible.reason",
                .message(reason.message)
            )
        }
    }

    /// Decides whether to restore or to boot cold, with a reason the UI can show
    /// before the user waits two minutes.
    ///
    /// Порядок проверок не случаен: сначала «снимку можно верить вообще»
    /// (`valid`), потом «он от этой сборки», потом «диски те же». Снимок,
    /// снятый посреди загрузки, обязан отсекаться первым: именно он висел в
    /// ожидании демона и выглядел как «нет ответа» после перезапуска.
    public static func decide(
        snapshot: SnapshotManifest?,
        currentFingerprint: RuntimeFingerprint,
        requestedMemoryMB: Int,
        requestedCPUCount: Int,
        requestedDiskSizeGB: Int,
        currentDisks: [SnapshotDisk] = []
    ) -> StartDecision {
        guard let snapshot else { return .coldBoot(reason: .noSnapshot) }
        guard snapshot.valid else { return .coldBoot(reason: .snapshotInvalid) }
        if snapshot.fingerprint.appVersion != currentFingerprint.appVersion {
            return .coldBoot(reason: .appUpdated)
        }
        if snapshot.fingerprint.qemuVersion != currentFingerprint.qemuVersion {
            return .coldBoot(reason: .qemuChanged)
        }
        // Золотой не зависит от пользовательского набора образов: сравниваем
        // только образ гостя, часть `|images:` — забота временных снимков.
        guard snapshot.kind == .temporary ? snapshot.fingerprint.guestImageDigest == currentFingerprint.guestImageDigest
            : SnapshotStamp.guestOnly(snapshot.fingerprint.guestImageDigest)
                == SnapshotStamp.guestOnly(currentFingerprint.guestImageDigest) else {
            return .coldBoot(reason: .guestImageChanged)
        }
        if snapshot.memoryMB != requestedMemoryMB
            || snapshot.cpuCount != requestedCPUCount
            || snapshot.diskSizeGB != requestedDiskSizeGB {
            return .coldBoot(reason: .resourcesChanged)
        }
        if snapshot.disks != currentDisks {
            return .coldBoot(reason: .disksChanged)
        }
        return .restoreSnapshot
    }
}

/// Признак файла состояния QEMU: первые четыре байта — `QEVM`
/// (`QEMU_VM_FILE_MAGIC` в миграционном формате).
///
/// Проверка нужна дважды: перед тем как `.part` станет снимком (иначе в
/// `vmstate.bin` попадёт что угодно), и тем же правилом шов (`shim.c`,
/// `stead_qemu_state_file_valid`) отбивает `-incoming` с посторонним файлом —
/// QEMU на таком не отвечает словами, а зовёт `exit()`.
public enum SnapshotStateFormat {
    public static let magic = Data("QEVM".utf8)
    /// Минимум, который вообще может быть состоянием машины: магия и версия.
    public static let minimumBytes: Int64 = 8

    /// Похож ли файл на состояние QEMU. `false` — файла нет, он пуст, короче
    /// минимума или начинается не с магии.
    public static func looksLikeState(_ url: URL) -> Bool {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              Int64(size) >= minimumBytes,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: magic.count) else { return false }
        return head == magic
    }
}

/// Пара файлов «состояние + отпечаток» в каталоге среды.
///
/// Восстановление опирается на два условия, и оба проверяются здесь: файл
/// состояния **дописан** (рядом лежит манифест, а не `.part`) и он **совместим**
/// (отпечаток). Разделять это приходится потому, что приложение может быть
/// убито посреди записи: `.part` без манифеста — недописанный снимок, и
/// восстанавливаться из него нельзя.
public struct SnapshotStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public var stateURL: URL { directory.appendingPathComponent(SnapshotFiles.stateName) }
    public var partialURL: URL { directory.appendingPathComponent(SnapshotFiles.partialName) }
    public var manifestURL: URL { directory.appendingPathComponent(SnapshotFiles.manifestName) }
    public var attemptURL: URL { directory.appendingPathComponent(SnapshotFiles.attemptName) }

    /// Размер готового файла состояния; `nil` — файла нет или он не читается.
    public var stateBytes: Int64? { Self.size(of: stateURL) }

    /// Размер недописанного файла: по нему видно, где оборвалось снятие.
    public var partialBytes: Int64? { Self.size(of: partialURL) }

    /// Размер отпечатка. Нужен, чтобы отличить «манифеста нет» от «манифест
    /// есть, но не читается»: это разные причины холодного старта.
    public var manifestBytes: Int64? { Self.size(of: manifestURL) }

    private static func size(of url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize, size >= 0 else { return nil }
        return Int64(size)
    }

    /// Итог последней попытки. `nil` — попыток не было вовсе.
    public func loadAttempt() -> SnapshotAttempt? {
        guard let data = try? Data(contentsOf: attemptURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(SnapshotAttempt.self, from: data)
    }

    /// Запоминает итог попытки для следующего запуска: без этого «состояние не
    /// снялось» неотличимо от «состояния не было».
    public func writeAttempt(_ attempt: SnapshotAttempt) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try? encoder.encode(attempt).write(to: attemptURL, options: .atomic)
    }

    /// Снимок дописан: файл состояния на месте и манифест к нему есть.
    public var isComplete: Bool {
        FileManager.default.fileExists(atPath: stateURL.path)
            && FileManager.default.fileExists(atPath: manifestURL.path)
    }

    public func loadManifest() -> SnapshotManifest? {
        guard let data = try? Data(contentsOf: manifestURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(SnapshotManifest.self, from: data)
    }

    /// Записывает отпечаток. Манифест пишется **после** файла состояния:
    /// манифест без состояния — обычный случай первого запуска, состояние без
    /// манифеста — тоже (снимок не снялся), и путать их нельзя.
    public func writeManifest(_ manifest: SnapshotManifest) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: manifestURL, options: .atomic)
    }

    /// Недописанный файл становится готовым. Вызывается только после того, как
    /// состояние действительно снято — и только если файл им является.
    ///
    /// Проверка перед `rename` — не формальность: движок считает съёмку
    /// удачной по `query-migrate`, а на диск при этом мог попасть обрывок или
    /// пустой файл. Без неё снимок «есть», следующий запуск берёт его, и
    /// `-incoming` с посторонним файлом уносит приложение через `exit()`.
    ///
    /// Замена — одно `rename(2)`: готовый файл подменяется целиком и атомарно,
    /// поэтому окна «старого уже нет, нового ещё нет» не существует. Прежний
    /// порядок (`removeItem` + `moveItem`) такое окно оставлял, и приложение,
    /// убитое посреди него, оставляло только `vmstate.bin.part` — следующий
    /// запуск отвечал `код=interrupted` без возможности восстановиться.
    /// Переименование в том же каталоге атомарно и на APFS, и на ext4.
    public func commit() throws {
        let bytes = partialBytes ?? 0
        guard bytes >= SnapshotStateFormat.minimumBytes, SnapshotStateFormat.looksLikeState(partialURL) else {
            throw SnapshotCommitError(
                errorNumber: EINVAL,
                reason: LocalizedMessage(
                    "journal.snapshot.partial.not.state",
                    .text(SnapshotFiles.partialName),
                    .message(SnapshotBlocker.bytes(bytes))
                )
            )
        }
        if rename(partialURL.path, stateURL.path) != 0 {
            throw SnapshotCommitError(errorNumber: errno)
        }
    }

    /// Убирает недописанный файл прошлой попытки и говорит, сколько байт было.
    ///
    /// Перед новой записью частичный файл не переиспользуется: движок пишет с
    /// начала, но проверить, что он дописал всё, нечем. `nil` — убирать было
    /// нечего.
    @discardableResult
    public func removePartial() -> Int64? {
        guard let bytes = partialBytes else {
            try? FileManager.default.removeItem(at: partialURL)
            return nil
        }
        try? FileManager.default.removeItem(at: partialURL)
        return bytes
    }

    /// Снимок не подошёл: его файлы не должны пережить решение, иначе
    /// следующая попытка восстановления упадёт так же.
    public func discard() {
        try? FileManager.default.removeItem(at: partialURL)
        try? FileManager.default.removeItem(at: stateURL)
        try? FileManager.default.removeItem(at: manifestURL)
    }
}
