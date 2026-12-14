// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Одно состояние импорта образа из хранилища iPhone в Docker.
///
/// До `t_b821febb` импорт был одной булевой отметкой `importing`, а прогресс
/// жил в UIView-таймере строкой журнала: таймера на экране не было, отменить
/// было нечем, а «в хранилище и в Docker» в разделе «Образы» расходилось с
/// «импортирую образ» в карточке контейнера. Здесь одна машина состояний с
/// секундомером и отметкой последнего движения байтов/слоёв; интерфейс только
/// показывает `state`.
public struct ImageImportJob: Equatable, Sendable {
    /// Сколько секунд без движения байтов и слоёв считать зависанием.
    public static let stallLimit: TimeInterval = 90

    public let reference: String
    /// Текущий этап импорта.
    public private(set) var state: ImageImportState
    /// Секундомер импорта: идёт только пока импорт активен, на отмене/ошибке
    /// останавливается на набранном значении.
    public private(set) var timer: Stopwatch
    /// Когда в последний раз двигались байты или слои — по ним ловится
    /// зависание `docker load`.
    public private(set) var lastProgressAt: Date?
    /// Последний процент, который назвал сам демон (если он его присылает).
    public private(set) var daemonPercent: Int?

    public init(reference: String, at now: Date = Date()) {
        self.reference = reference
        self.state = .queued
        self.timer = Stopwatch(startedAt: now, accumulated: 0, runningSince: nil)
        self.lastProgressAt = now
    }

    /// Импорт в работе прямо сейчас: подключается с 9p-шары, собирается
    /// архив, идут байты или демон распаковывает слои.
    public var isActive: Bool {
        switch state {
        case .attaching, .buildingArchive, .transferring, .extracting, .importing:
            return true
        case .idle, .queued, .loaded, .failed, .cancelled, .interrupted:
            return false
        }
    }

    /// Ещё не закончился и не терминален: можно отменить.
    public var canCancel: Bool { isActive || state == .queued }

    /// Гость подключает образ с 9p-шары: `docker load` не нужен, но секундомер
    /// и отмена работают как у обычного импорта.
    public mutating func beginAttaching(at now: Date) {
        switch state {
        case .queued, .interrupted(_):
            break
        default:
            return
        }
        state = .attaching
        timer.resume(at: now)
        lastProgressAt = now
    }

    /// Импорт начался: собираем docker-archive.
    public mutating func beginBuilding(at now: Date) {
        switch state {
        case .queued, .attaching, .interrupted(_):
            break
        default:
            return
        }
        state = .buildingArchive
        timer.resume(at: now)
        lastProgressAt = now
    }

    /// Архив собран: начинается передача байтов в Docker.
    public mutating func archiveBuilt(sizeBytes: Int64, at now: Date) {
        guard state == .buildingArchive else { return }
        state = .transferring(sentBytes: 0, totalBytes: max(sizeBytes, 0))
        lastProgressAt = now
    }

    /// Сколько байтов архива уже ушло в демон.
    public mutating func transferred(sentBytes: Int64, totalBytes: Int64, at now: Date) {
        let clampedTotal = max(totalBytes, 0)
        let clampedSent = max(0, sentBytes)
        switch state {
        case .transferring(let previous, let previousTotal):
            if previous == clampedSent && previousTotal == clampedTotal { return }
            state = .transferring(sentBytes: clampedSent, totalBytes: clampedTotal)
        case .extracting:
            return
        default:
            return
        }
        lastProgressAt = now
    }

    /// Архив передан целиком: демон распаковывает слои.
    public mutating func beginExtracting(at now: Date) {
        switch state {
        case .transferring:
            state = .extracting
            lastProgressAt = now
        case .extracting:
            return
        default:
            return
        }
    }

    /// Демон прислал строку прогресса распаковки. Любая строка — признак
    /// движения, даже если процента в ней нет.
    public mutating func daemonProgress(percent: Int?, at now: Date) {
        switch state {
        case .transferring:
            state = .extracting
        case .extracting:
            break
        default:
            return
        }
        if let percent {
            daemonPercent = max(0, min(100, percent))
        }
        lastProgressAt = now
    }

    /// Импорт завершён и подтверждён проверкой образа.
    public mutating func complete(at now: Date) {
        guard isActive || state == .queued else { return }
        state = .loaded
        daemonPercent = 100
        timer.pause(at: now)
        lastProgressAt = now
    }

    /// Импорт не удался: причина — словами, готова кнопка «Повторить импорт».
    public mutating func fail(reason: String, at now: Date) {
        guard state != .loaded && state != .cancelled else { return }
        state = .failed(reason: reason)
        timer.pause(at: now)
        lastProgressAt = now
    }

    /// Человек отменил импорт.
    public mutating func cancel(at now: Date) {
        guard state != .loaded else { return }
        state = .cancelled
        timer.pause(at: now)
        lastProgressAt = now
    }

    /// Импорт прерван паузой/снимком: повторится при возврате на экран.
    public mutating func interrupt(reason: String, at now: Date) {
        guard state != .loaded else { return }
        state = .interrupted(reason: reason)
        timer.pause(at: now)
        lastProgressAt = now
    }

    /// Импорт уже закончился и подтверждён другим источником (демон ответил,
    /// что образ в Docker): гасим секундомер и часы зависания.
    public mutating func alreadyLoaded(at now: Date) {
        guard state != .loaded else { return }
        state = .loaded
        daemonPercent = 100
        timer.pause(at: now)
        lastProgressAt = now
    }

    /// Признак жизни без смены этапа: строка вывода демона, изменение размера
    /// RW-слоя или каталога. Сбрасывает отсчёт зависания (`t_cacac10e`).
    public mutating func noteActivity(at now: Date) {
        lastProgressAt = now
    }

    /// Импорт не двигается дольше `limit` секунд.
    ///
    /// Пока идёт `docker load` (`transferring` тоже может стоять на передаче,
    /// когда TCP ждёт, пока демон распакует слой; `extracting`/`importing` —
    /// сам `docker load`), тишина сама по себе ничего не значит: демон
    /// распаковывает слой молча минутами. Поэтому отсчёт сбрасывает любой
    /// признак жизни — строка вывода, байты/размер каталога и успешный
    /// короткий probe демона (`noteActivity`). Живой демон отвечает на probe
    /// в тишине, мёртвый — нет, и тогда таймаут срабатывает.
    public func isStalled(at now: Date, limit: TimeInterval = ImageImportJob.stallLimit) -> Bool {
        switch state {
        case .transferring, .extracting, .importing:
            break
        case .attaching, .idle, .queued, .buildingArchive, .loaded, .failed, .cancelled, .interrupted:
            return false
        }
        let last = lastProgressAt ?? timer.runningSince ?? timer.startedAt
        return now.timeIntervalSince(last) >= limit
    }

    public func elapsedSeconds(at now: Date) -> Int {
        timer.seconds(at: now)
    }
}

/// Когда сторож импорта спрашивает демона о жизни.
///
/// Пока байты/слои/строки вывода идут, проба не нужна. Если же всё замолчало
/// дольше `probeInterval`, демона спрашивают коротким запросом: успешный ответ
/// — признак жизни (`ImageImportJob.noteActivity(at:)`), молчание — нет.
/// Мёртвый демон так и остаётся без признаков, и `isStalled` срабатывает.
public struct ImageImportLiveness: Equatable, Sendable {
    /// Тишина дольше этого — повод спросить демона о жизни.
    public static let probeInterval: TimeInterval = 20
    /// Срок короткой пробы: дольше демон считается не ответившим.
    public static let probeTimeout: TimeInterval = DockerCallLimits.probe

    private var lastProbeAt: Date?

    public init() {}

    /// Пора ли спросить демона о жизни (`true` — спросить один раз).
    public mutating func shouldProbe(in job: ImageImportJob, at now: Date) -> Bool {
        switch job.state {
        case .transferring, .extracting, .importing:
            break
        case .attaching, .idle, .queued, .buildingArchive, .loaded, .failed, .cancelled, .interrupted:
            return false
        }
        if let last = job.lastProgressAt, now.timeIntervalSince(last) < Self.probeInterval {
            return false
        }
        if let lastProbeAt, now.timeIntervalSince(lastProbeAt) < Self.probeInterval {
            return false
        }
        lastProbeAt = now
        return true
    }
}

/// Событие импорта, которое приходит от транспорта по мере работы.
///
/// `uploading` — сколько байтов архива ушло в демон; `daemon` — любая строка
/// ответа `/images/load` (процент из `progressDetail`, если демон его прислал).
public enum ImageLoadProgressEvent: Equatable, Sendable {
    case uploading(sentBytes: Int64, totalBytes: Int64)
    case daemon(percent: Int?)
}

/// Разбор потока ответа `POST /images/load`: демон пишет строки JSON, часть
/// из них несёт `progressDetail.current/total`.
public final class DockerLoadProgressParser: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    public init() {}

    /// Принимает очередной кусок ответа и возвращает проценты по строкам.
    /// `nil` в массиве — строка была, но без процента: это всё равно признак
    /// движения.
    public func feed(_ chunk: Data) -> [Int?] {
        guard !chunk.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        var events: [Int?] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<newline])
            buffer.removeSubrange(buffer.startIndex...newline)
            let trimmed = line.drop { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
            guard !trimmed.isEmpty else { continue }
            events.append(Self.percent(in: Data(trimmed)))
        }
        // Байты пришли, а целой строки ещё нет — движение уже есть.
        if events.isEmpty {
            events.append(nil)
        }
        return events
    }

    public static func percent(in line: Data) -> Int? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let detail = object["progressDetail"] as? [String: Any],
              let current = (detail["current"] as? NSNumber)?.doubleValue,
              let total = (detail["total"] as? NSNumber)?.doubleValue,
              total > 0 else {
            return nil
        }
        return max(0, min(100, Int((current / total * 100).rounded())))
    }
}
