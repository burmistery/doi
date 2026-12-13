// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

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
    /// Снятие отменено.
    case cancelled
    /// Причина не названа движком.
    case unknown

    /// Код движка → причина. Незнакомый код — `unknown`, а не «всё хорошо»:
    /// молчаливая удача там, где её нет, дороже названной причины.
    public init(token: String) {
        self = SnapshotSaveFailure(rawValue: token.lowercased()) ?? .unknown
    }

    /// Для журнала запусков: что именно случилось.
    public var technical: String {
        switch self {
        case .timeout: return "движок не дописал файл состояния за отведённое время"
        case .noSpace: return "на диске не хватило места под файл состояния"
        case .engineRefused: return "движок отказал снимать состояние"
        case .engineGone: return "движок завершился до съёмки состояния"
        case .writeFailed: return "запись файла состояния оборвалась"
        case .needsQcow2: return "сохранение требует qcow2, а диски в format=raw"
        case .backgroundExpired: return "система не дала фонового времени на запись"
        case .cancelled: return "съёмка состояния отменена"
        case .unknown: return "движок не назвал причину"
        }
    }

    /// Для экрана: что произошло, без внутренних слов.
    public var human: String {
        switch self {
        case .timeout: return "не успели сохранить состояние"
        case .noSpace: return "не хватило места, чтобы сохранить состояние"
        case .engineRefused: return "Docker отказался сохранить состояние"
        case .engineGone: return "Docker уже остановился — сохранять нечего"
        case .writeFailed: return "сохранение состояния оборвалось"
        case .needsQcow2: return "этот способ сохранения не поддерживается"
        case .backgroundExpired: return "система не дала времени дописать состояние"
        case .cancelled: return "сохранение отменено"
        case .unknown: return "причина не названа"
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
