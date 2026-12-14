// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Почему снятие состояния не удалось — одним машинным кодом.
///
/// Владелец ищет причину в журнале запусков, и «сохранение не удалось» без
/// кода требует читать лог целиком, чтобы понять: не хватило места, движок не
/// успел, или он вовсе не умеет этого делать. Коды стабильны и одинаковы в
/// движке (`stead_qemu_last_error_code`) и в ядре, поэтому причина не теряется
/// на границе слоёв.
///
/// Текстов два, как и у ``SnapshotBlocker``: ``technical`` — в журнал (там
/// форматы и файлы разрешены и нужны), ``human`` — на экран (без «снимок»,
/// «среда», «движок», `openspec/specs/ui-terminology/spec.md`).
public enum SnapshotSaveFailure: String, Equatable, Sendable, Codable {
    /// Движок не дописал файл состояния за отведённое время.
    case timeout
    /// Места на диске под файл состояния не хватило.
    case noSpace = "no-space"
    /// Движок отказал снимать состояние (QMP вернул ошибку).
    case engineRefused = "engine-refused"
    /// Движка уже нет: снимать нечего.
    case engineGone = "engine-gone"
    /// Запись оборвалась на середине — файл недописан.
    case writeFailed = "write-failed"
    /// Сохранение требует `qcow2`, а диски `raw`.
    case needsQcow2 = "need-qcow2"
    /// iOS не дала фонового времени на запись.
    case backgroundExpired = "bg-expired"
    /// Снятие уже идёт: второй `migrate` в тот же файл испортил бы `.part`.
    case busy
    /// Движок прошлого запуска ещё не остановлен: писал бы не тот, кого пауза.
    case engineStale = "engine-stale"
    /// Снятие отменено.
    case cancelled
    /// Причина не названа движком.
    case unknown
    /// QMP-монитор не принимает подключение: движок стоит так, что его главный
    /// поток не отвечает, и управлять гостем нечем.
    ///
    /// Отдельный код, а не `engine-refused`: `refused` — это ответ движка
    /// («нельзя»), а здесь ответа нет вовсе. По нему приложение решает, что
    /// дальше: ещё одна быстрая попытка подключения и честная остановка, а не
    /// «гость продолжает работать» в неизвестном состоянии.
    case monitorGone = "monitor-gone"

    /// Код движка → причина. Незнакомый код — `unknown`, а не «всё хорошо»:
    /// молчаливая удача там, где её нет, дороже названной причины.
    public init(token: String) {
        self = SnapshotSaveFailure(rawValue: token.lowercased()) ?? .unknown
    }

    /// Для журнала запусков: что именно случилось.
    public var technical: String {
        switch self {
        case .timeout: return "Docker не дописал файл состояния за отведённое время"
        case .noSpace: return "на диске не хватило места под файл состояния"
        case .engineRefused: return "Docker отказал снимать состояние"
        case .engineGone: return "Docker завершился до съёмки состояния"
        case .writeFailed: return "запись файла состояния оборвалась"
        case .needsQcow2: return "сохранение требует qcow2, а диски в format=raw"
        case .backgroundExpired: return "система не дала фонового времени на запись"
        case .busy: return "прошлая съёмка состояния ещё идёт"
        case .engineStale: return "Docker прошлого запуска ещё не остановлен"
        case .cancelled: return "съёмка состояния отменена"
        case .monitorGone: return "QMP-монитор не принимает подключение — движок не отвечает" // ui-ok: журнал
        case .unknown: return "Docker не назвал причину"
        }
    }

    /// Для экрана: что произошло, без внутренних слов.
    public var human: LocalizedMessage {
        switch self {
        case .timeout: return .text("snapshot.save.human.timeout")
        case .noSpace: return .text("snapshot.save.human.no.space")
        case .engineRefused: return .text("snapshot.save.human.refused")
        case .engineGone: return .text("snapshot.save.human.engine.gone")
        case .writeFailed: return .text("snapshot.save.human.write.failed")
        case .needsQcow2: return .text("snapshot.save.human.needs.qcow2")
        case .backgroundExpired: return .text("snapshot.save.human.background")
        case .busy: return .text("snapshot.save.human.busy")
        case .engineStale: return .text("snapshot.save.human.engine.stale")
        case .cancelled: return .text("snapshot.save.human.cancelled")
        case .monitorGone: return .text("snapshot.save.human.monitor.gone")
        case .unknown: return .text("snapshot.save.human.unknown")
        }
    }
}

/// Отказ съёмки состояния: код причины и то, что сказал движок.
///
/// Текст движка нужен в журнале («Device is writable but does not support
/// snapshots»), а код — для решения, что показать человеку. Хранить одно без
/// другого значит терять либо причину, либо доказательство.
public struct SnapshotSaveError: Error, Equatable, Sendable, CustomStringConvertible {
    public var failure: SnapshotSaveFailure
    /// Ответ движка как есть; `nil` — движок промолчал.
    public var detail: String?

    public init(_ failure: SnapshotSaveFailure, detail: String? = nil) {
        self.failure = failure
        self.detail = detail
    }

    /// Код причины — тот, что попадает в журнал запусков.
    public var code: String { failure.rawValue }

    public var description: String {
        guard let detail, !detail.isEmpty else { return "\(code): \(failure.technical)" }
        return "\(code): \(failure.technical) (\(detail))"
    }
}

/// Атомарная замена готового файла состояния не удалась.
///
/// После того как движок дописал `.part`, остаётся одна операция — `rename(2)`.
/// Ей тоже можно отказать (кончилось место, каталог исчез), и тогда причина
/// обязана попасть в журнал кодом, а не «unknown»: иначе непонятно, повторять
/// попытку или разбираться с диском.
public struct SnapshotCommitError: Error, Equatable, Sendable, CustomStringConvertible {
    /// `errno` от `rename(2)`.
    public var errorNumber: Int32
    /// Что не сошлось, если дело не в переименовании: например, движок
    /// «дописал» файл, который не является состоянием QEMU.
    public var reason: String?

    public init(errorNumber: Int32, reason: String? = nil) {
        self.errorNumber = errorNumber
        self.reason = reason
    }

    /// Причина в терминах сохранения: место кончилось — `no-space`, остальное
    /// (каталога нет, права, файл не похож на состояние) — оборванная запись.
    public var failure: SnapshotSaveFailure {
        guard reason == nil else { return .writeFailed }
        #if canImport(Darwin) || canImport(Glibc)
        if errorNumber == ENOSPC { return .noSpace }
        #endif
        return .writeFailed
    }

    public var description: String {
        if let reason, !reason.isEmpty { return reason }
        let text = String(cString: strerror(errorNumber))
        return "не удалось заменить файл состояния: \(text) (errno \(errorNumber))"
    }
}
