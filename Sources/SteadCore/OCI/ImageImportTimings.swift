// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Отметки времени, которые движок снимает во время `docker load` и проверки
/// образа. Сборка архива и передача байтов идут в приложении, поэтому сюда
/// попадает только конец передачи и концы этапов внутри движка.
public struct ImageImportLoadTimings: Equatable, Sendable {
    /// Когда архив ушёл в демона целиком (`nil` — транспорт не сообщил размер).
    public var transferFinishedAt: Date?
    /// Когда `docker load` вернул успешный ответ.
    public var loadFinishedAt: Date
    /// Когда `docker image inspect` подтвердил образ.
    public var verifyFinishedAt: Date

    public init(
        transferFinishedAt: Date?,
        loadFinishedAt: Date,
        verifyFinishedAt: Date
    ) {
        self.transferFinishedAt = transferFinishedAt
        self.loadFinishedAt = loadFinishedAt
        self.verifyFinishedAt = verifyFinishedAt
    }
}

/// Времена этапов импорта образа: сборка архива → передача в гостя →
/// `docker load` внутри гостя → проверка digest.
///
/// Метки ставятся по абсолютным отметкам времени, поэтому не зависят от
/// порядка, в котором приходят события транспорта. Одна строка с этими
/// числами уходит в журнал: по ней видно, какой этап съел минуты.
public struct ImageImportTimings: Equatable, Sendable {
    /// Сколько заняла сборка docker-archive из OCI-хранилища.
    public var archive: TimeInterval
    /// Сколько байтов архива передавалось в демона гостя.
    public var transfer: TimeInterval
    /// Сколько демон гостя распаковывал/загружал слои после передачи.
    public var load: TimeInterval
    /// Сколько заняла проверка образа в демоне (`docker image inspect`).
    public var verify: TimeInterval

    public init(
        archive: TimeInterval,
        transfer: TimeInterval,
        load: TimeInterval,
        verify: TimeInterval
    ) {
        self.archive = max(0, archive)
        self.transfer = max(0, transfer)
        self.load = max(0, load)
        self.verify = max(0, verify)
    }

    /// Считает этапы по отметкам времени.
    ///
    /// `transferFinishedAt == nil` — конец передачи не пришёл (демон не
    /// сообщил общий размер): тогда всё время до конца `docker load` относим
    /// к передаче, а этап `load` остаётся нулевым, а не выдуманным.
    public init(
        buildStartedAt: Date,
        archiveBuiltAt: Date,
        transferFinishedAt: Date?,
        loadFinishedAt: Date,
        verifyFinishedAt: Date
    ) {
        let archiveEnd = max(buildStartedAt, archiveBuiltAt)
        let transferEnd = max(archiveEnd, transferFinishedAt ?? max(archiveEnd, loadFinishedAt))
        let loadEnd = max(transferEnd, loadFinishedAt)
        let verifyEnd = max(loadEnd, verifyFinishedAt)
        self.init(
            archive: archiveEnd.timeIntervalSince(buildStartedAt),
            transfer: transferEnd.timeIntervalSince(archiveEnd),
            load: loadEnd.timeIntervalSince(transferEnd),
            verify: verifyEnd.timeIntervalSince(loadEnd)
        )
    }

    /// Строка журнала: `образ X: архив A с, передача B с, load C с, проверка D с`.
    ///
    /// Числа форматируются до подстановки: каталог строк умеет только `%@`/`%d`.
    public func journalMessage(reference: String) -> LocalizedMessage {
        LocalizedMessage(
            "journal.image.import.timings",
            .text(reference),
            .text(Self.seconds(archive)),
            .text(Self.seconds(transfer)),
            .text(Self.seconds(load)),
            .text(Self.seconds(verify))
        )
    }

    private static func seconds(_ value: TimeInterval) -> String {
        String(format: "%.1f", value)
    }
}
