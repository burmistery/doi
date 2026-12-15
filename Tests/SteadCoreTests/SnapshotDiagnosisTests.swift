// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Ответ на вопрос владельца «почему не восстанавливается» должен быть
/// проверяемым без телефона: это чистая функция над фактами.
final class SnapshotDiagnosisTests: XCTestCase {
    /// Текст сообщения ядра по-русски: ядро отдаёт ключ и аргументы, слова
    /// выбирает приложение.
    private func ru(_ message: LocalizedMessage?) -> String? {
        guard let message else { return nil }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    /// То же, но строкой: там, где сообщение обязано быть.
    private func ruText(_ message: LocalizedMessage?) -> String { ru(message) ?? "" }
    private let fingerprint = RuntimeFingerprint(
        appVersion: "1.0",
        qemuVersion: "qemu-189421488",
        guestImageDigest: "guest.img:12345|initramfs:678|vmlinuz:9"
    )

    private func manifest(
        fingerprint: RuntimeFingerprint? = nil,
        memory: Int = 1024,
        cpus: Int = 2,
        diskGB: Int = 64,
        valid: Bool = true,
        disks: [SnapshotDisk]? = nil,
        stateBytes: Int64? = nil
    ) -> SnapshotManifest {
        SnapshotManifest(
            fingerprint: fingerprint ?? self.fingerprint,
            memoryMB: memory,
            cpuCount: cpus,
            diskSizeGB: diskGB,
            createdAt: Date(timeIntervalSince1970: 0),
            valid: valid,
            disks: disks ?? [
                SnapshotDisk(fileName: "guest.img", format: "raw"),
                SnapshotDisk(fileName: "docker-data.img", format: "raw"),
            ],
            stateBytes: stateBytes
        )
    }

    /// Движок, который снимает состояние миграцией в файл (путь PR #24) и
    /// поднимает его `-incoming`: диски при этом остаются raw.
    private var fileMigrationEngine: SnapshotCapability {
        SnapshotCapability(
            disks: [
                SnapshotDisk(fileName: "guest.img", format: "raw"),
                SnapshotDisk(fileName: "docker-data.img", format: "raw"),
            ],
            saveMethod: .fileMigration,
            canRestore: true
        )
    }

    private func diagnose(
        _ capability: SnapshotCapability,
        stateBytes: Int64?,
        partialBytes: Int64? = nil,
        manifest: SnapshotManifest?,
        manifestError: String? = nil,
        lastSaveFailure: LocalizedMessage? = nil,
        freeMB: Int? = nil,
        stateLooksValid: Bool = true
    ) -> SnapshotDiagnosis {
        SnapshotGate.diagnose(
            capability: capability,
            stateBytes: stateBytes,
            partialBytes: partialBytes,
            manifest: manifest,
            manifestError: manifestError,
            currentFingerprint: fingerprint,
            requestedMemoryMB: 1024,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 64,
            lastSaveFailure: lastSaveFailure,
            freeMB: freeMB,
            stateLooksValid: stateLooksValid
        )
    }

    // MARK: - Главный ответ: файла нет

    func testMissingStateFileSaysWhichAttemptFailed() {
        let diagnosis = diagnose(
            fileMigrationEngine,
            stateBytes: nil,
            manifest: nil,
            lastSaveFailure: .untranslated("QMP не ответил на команду")
        )
        XCTAssertFalse(diagnosis.isRestorable)
        XCTAssertEqual(
            diagnosis.primary,
            .noStateFile(lastSaveFailure: .untranslated("QMP не ответил на команду"))
        )
        let technical = ruText(diagnosis.technical)
        XCTAssertTrue(technical.contains("vmstate.bin отсутствует"))
        XCTAssertTrue(technical.contains("QMP не ответил на команду"))
    }

    func testMissingStateFileWithoutAttemptIsAFirstLaunch() {
        let diagnosis = diagnose(fileMigrationEngine, stateBytes: nil, manifest: nil)
        XCTAssertEqual(diagnosis.primary, .noStateFile(lastSaveFailure: nil))
        XCTAssertEqual(
            ruText(diagnosis.notice),
            "Восстановление недоступно: сохранённого состояния ещё нет"
        )
    }

    /// Самый частый настоящий отказ: снятие оборвалось, остался `.part`.
    func testPartialFileIsNotASnapshot() {
        let diagnosis = diagnose(
            fileMigrationEngine,
            stateBytes: nil,
            partialBytes: 512_000_000,
            manifest: nil
        )
        XCTAssertEqual(
            diagnosis.primary,
            .partialStateOnly(bytes: 512_000_000, lastSaveFailure: nil)
        )
        XCTAssertTrue(ruText(diagnosis.technical).contains("512 МБ"))
        XCTAssertEqual(
            ruText(diagnosis.notice),
            "Восстановление недоступно: прошлое сохранение оборвалось на середине"
        )
    }

    /// `interrupted` — не приговор без причины: строка называет и оборванный
    /// файл, и то, чем кончилась прошлая попытка (`код=bg-expired`, …).
    func testInterruptedNamesWhyTheAttemptEnded() {
        let diagnosis = diagnose(
            fileMigrationEngine,
            stateBytes: nil,
            partialBytes: 64_000_000,
            manifest: nil,
            lastSaveFailure: .untranslated("код=bg-expired; система не дала фонового времени на запись")
        )
        XCTAssertEqual(diagnosis.primary?.code, "interrupted")
        let technical = ruText(diagnosis.technical)
        XCTAssertTrue(technical.contains("64 МБ"))
        XCTAssertTrue(technical.contains("bg-expired"))
    }

    func testEmptyStateFileIsNamedAsEmpty() {
        let diagnosis = diagnose(fileMigrationEngine, stateBytes: 0, manifest: manifest())
        XCTAssertEqual(diagnosis.primary, .emptyStateFile(bytes: 0))
    }

    func testStateWithoutManifestIsIncomplete() {
        let diagnosis = diagnose(fileMigrationEngine, stateBytes: 4096, manifest: nil)
        XCTAssertEqual(diagnosis.primary, .stateWithoutManifest)
    }

    func testUnreadableManifestKeepsTheReason() {
        let diagnosis = diagnose(
            fileMigrationEngine,
            stateBytes: 4096,
            manifest: nil,
            manifestError: "The data couldn’t be read"
        )
        XCTAssertEqual(diagnosis.primary, .unreadableManifest("The data couldn’t be read"))
    }

    // MARK: - Формат диска: где он действительно мешает, а где нет

    /// Миграция в файл работает на raw: «raw — значит нельзя» — неправда для
    /// этого пути, и диагноз не имеет права её повторять.
    func testFileMigrationWorksOnRawDisks() {
        let diagnosis = diagnose(fileMigrationEngine, stateBytes: 1_024_000_000, manifest: manifest())
        XCTAssertTrue(diagnosis.isRestorable)
        XCTAssertTrue(diagnosis.saveBlockers.isEmpty)
        XCTAssertNil(ru(diagnosis.notice))
    }

    /// `savevm` пишет в образ — там raw действительно отказ, и причина названа.
    func testSavevmOnRawNamesQcow2() {
        let savevmEngine = SnapshotCapability(
            disks: [
                SnapshotDisk(fileName: "guest.img", format: "raw"),
                SnapshotDisk(fileName: "docker-data.img", format: "raw"),
            ],
            saveMethod: .savevm,
            canRestore: true
        )
        let diagnosis = diagnose(savevmEngine, stateBytes: 1_024_000_000, manifest: manifest())
        XCTAssertTrue(diagnosis.isRestorable, "снимок есть — восстановиться можно и с raw")
        XCTAssertEqual(
            diagnosis.saveBlockers,
            [.savevmNeedsQcow2(disks: ["guest.img", "docker-data.img"])]
        )
        let line = ruText(SnapshotJournal.saveRefused(diagnosis.saveBlockers[0]))
        XCTAssertTrue(line.hasPrefix("snapshot.save: отказ — код=need-qcow2; "))
        XCTAssertTrue(line.contains("qcow2"))
    }

    // MARK: - Несовместимый снимок и движок без восстановления

    func testStaleSnapshotHasHumanReason() {
        let other = RuntimeFingerprint(
            appVersion: "0.9", qemuVersion: fingerprint.qemuVersion,
            guestImageDigest: fingerprint.guestImageDigest
        )
        let diagnosis = diagnose(
            fileMigrationEngine,
            stateBytes: 4096,
            manifest: manifest(fingerprint: other)
        )
        XCTAssertEqual(diagnosis.primary, .stale(.appUpdated))
        XCTAssertEqual(ruText(diagnosis.notice), "Восстановление недоступно: приложение обновилось")
    }

    // MARK: - Снимок, снятый посреди загрузки

    /// Снимок без признака готовности не восстанавливается: именно так
    /// выглядит сохранение, снятое во время загрузки демона (запуск #100,
    /// 13.12: `snapshot.save` в 22:53:57, ответ демона в 22:54:01).
    func testSnapshotWithoutValidMarkIsRefused() {
        let diagnosis = diagnose(
            fileMigrationEngine,
            stateBytes: 350_000_000,
            manifest: manifest(valid: false)
        )
        XCTAssertEqual(diagnosis.primary, .snapshotNotValid)
        XCTAssertEqual(diagnosis.primary?.code, "invalid-mark")
        XCTAssertEqual(
            ruText(diagnosis.notice),
            "Восстановление недоступно: сохранённое состояние снято до готовности"
        )
        XCTAssertTrue(diagnosis.primary?.warrantsDiscard == true, "такой файл обязан удаляться")
    }

    /// Другой набор дисков — снимок не поднять: QEMU открывает ровно то, что
    /// снимал. Это тот же отказ, что «ran out of space in drive_config_groups»,
    /// только названный заранее.
    func testDiskSetMismatchIsRefused() {
        let diagnosis = diagnose(
            fileMigrationEngine,
            stateBytes: 350_000_000,
            manifest: manifest(disks: [SnapshotDisk(fileName: "guest.img", format: "raw")])
        )
        XCTAssertEqual(
            diagnosis.primary,
            .disksMismatch(snapshot: ["guest.img"], current: ["guest.img", "docker-data.img"])
        )
        XCTAssertEqual(diagnosis.primary?.code, "disks-changed")
        XCTAssertTrue(ruText(diagnosis.technical).contains("docker-data.img"))
        XCTAssertTrue(diagnosis.primary?.warrantsDiscard == true)
    }

    /// Файл есть, размер сходится, а это не состояние QEMU: `-incoming` с ним
    /// уносит приложение через `exit()`.
    func testCorruptStateFileIsNotASnapshot() {
        let diagnosis = diagnose(
            fileMigrationEngine,
            stateBytes: 4096,
            manifest: manifest(),
            stateLooksValid: false
        )
        XCTAssertEqual(diagnosis.primary, .corruptState(bytes: 4096))
        XCTAssertEqual(diagnosis.primary?.code, "corrupt-state")
        XCTAssertTrue(diagnosis.primary?.warrantsDiscard == true)
        XCTAssertEqual(ruText(diagnosis.notice), "Восстановление недоступно: сохранённое состояние испорчено")
    }

    /// Обрезанный или подменённый файл: размер не тот, что записан при снятии.
    func testStateSizeMismatchIsRefused() {
        let diagnosis = diagnose(
            fileMigrationEngine,
            stateBytes: 4096,
            manifest: manifest(stateBytes: 350_000_000)
        )
        XCTAssertEqual(diagnosis.primary, .sizeMismatch(expected: 350_000_000, actual: 4096))
        XCTAssertEqual(diagnosis.primary?.code, "size-mismatch")
        XCTAssertTrue(diagnosis.primary?.warrantsDiscard == true)
    }

    func testEngineWithoutRestorePathSaysSo() {
        let noRestore = SnapshotCapability(
            disks: [SnapshotDisk(fileName: "guest.img", format: "raw")],
            saveMethod: .none,
            canRestore: false,
            restoreUnsupportedReason: "нет -incoming/-loadvm в командной строке"
        )
        let diagnosis = diagnose(noRestore, stateBytes: 4096, manifest: manifest())
        XCTAssertEqual(
            diagnosis.primary,
            .engineCannotRestore(.untranslated("нет -incoming/-loadvm в командной строке"))
        )
        XCTAssertEqual(diagnosis.saveBlockers, [.engineCannotSave])
    }

    func testNoSpaceIsNamedInBothDirections() {
        let diagnosis = diagnose(
            fileMigrationEngine,
            stateBytes: nil,
            manifest: nil,
            freeMB: 100
        )
        XCTAssertEqual(diagnosis.saveBlockers, [.noSpace(freeMB: 100, neededMB: 1024)])
    }

    // MARK: - Словарь и токены журнала

    /// Все причины, какие бывают: на экране не должно быть внутренних слов.
    private var everyBlocker: [SnapshotBlocker] {
        [
            .engineCannotRestore(.untranslated("нет пути")),
            .savevmNeedsQcow2(disks: ["guest.img"]),
            .engineCannotSave,
            .noStateFile(lastSaveFailure: .untranslated("QMP не ответил")),
            .noStateFile(lastSaveFailure: nil),
            .partialStateOnly(bytes: 123, lastSaveFailure: nil),
            .partialStateOnly(
                bytes: 123,
                lastSaveFailure: .untranslated("код=write-failed; запись оборвалась")
            ),
            .emptyStateFile(bytes: 0),
            .corruptState(bytes: 4096),
            .sizeMismatch(expected: 350_000_000, actual: 4096),
            .stateWithoutManifest,
            .unreadableManifest("bad json"),
            .stale(.noSnapshot),
            .stale(.appUpdated),
            .stale(.qemuChanged),
            .stale(.guestImageChanged),
            .stale(.resourcesChanged),
            .stale(.snapshotInvalid),
            .stale(.disksChanged),
            .snapshotNotValid,
            .disksMismatch(snapshot: ["guest.img"], current: ["guest.img", "docker-data.img"]),
            .noSpace(freeMB: 10, neededMB: 20),
            .saveFailed(.untranslated("timeout")),
            .engineRefused(.untranslated("QEVM")),
        ]
    }

    func testHumanTextUsesOnlyUserFacingWords() {
        let forbidden = [
            "снимок", "snapshot", "Docker", "Docker", "Docker", "Docker",
            "Docker", "движк", "гост", "виртуал", "qemu", "restore", "boot",
            "abort", "raw", "qcow2", "vmstate",
        ]
        for blocker in everyBlocker {
            let human = ruText(blocker.human).lowercased()
            for word in forbidden {
                XCTAssertFalse(
                    human.contains(word),
                    "«\(human)» содержит внутреннее слово «\(word)»"
                )
            }
        }
    }

    func testNoticeAlwaysStartsWithTheOwnerWording() {
        for blocker in everyBlocker {
            let diagnosis = SnapshotDiagnosis(restoreBlockers: [blocker])
            XCTAssertEqual(
                ruText(diagnosis.notice),
                "Восстановление недоступно: \(ruText(blocker.human))"
            )
        }
    }

    func testJournalLinesCarryMachineTokens() {
        // Начало съёмки пишется **до** вызова движка: иначе убийство посреди
        // записи 350 МБ оставляет журнал молчащим (запуск #102, 13.12).
        XCTAssertTrue(
            ruText(SnapshotJournal.saveStarted(.untranslated("уход в фон, пишу состояние машины")))
                .hasPrefix("snapshot.save: начинаю — уход в фон")
        )
        XCTAssertTrue(
            ruText(SnapshotJournal.saved(file: "vmstate.bin", bytes: 1_024_000_000, seconds: 3.4))
                .hasPrefix("snapshot.save: ok — состояние снято, vmstate.bin, 1024 МБ за 3.4 с")
        )
        // Приёмка карточки: успех виден по `snapshot.save: ok`, пропуск — по
        // `snapshot.save: пропуск, причина=…`. Два токена, не пять.
        XCTAssertTrue(
            ruText(SnapshotJournal.saved(file: "vmstate.bin", bytes: 1_024_000_000, seconds: 3.4))
                .hasPrefix("snapshot.save: ok — ")
        )
        XCTAssertTrue(
            ruText(SnapshotJournal.saveFailed(.timeout, detail: .untranslated("QMP не ответил")))
                .hasPrefix("snapshot.save: отказ — код=timeout; ")
        )
        // Пропуск называется одним словом и с причиной: владелец ищет в
        // журнале `snapshot.save: пропуск`, а не пять разных формулировок.
        XCTAssertEqual(
            ruText(SnapshotJournal.saveSkipped(
                .untranslated("Docker ещё не готов"),
                code: "engine-not-ready"
            )),
            "snapshot.save: пропуск, причина=Docker ещё не готов (код=engine-not-ready)"
        )
        XCTAssertEqual(
            ruText(SnapshotJournal.saveSkipped(.untranslated("каталог Docker недоступен"))),
            "snapshot.save: пропуск, причина=каталог Docker недоступен"
        )
        XCTAssertTrue(
            ruText(SnapshotJournal.restored(file: "vmstate.bin"))
                .hasPrefix("snapshot.restore: состояние поднято из vmstate.bin")
        )
        // Перезаход доказан: демон ответил, и время названо — это не «старт».
        XCTAssertTrue(
            ruText(SnapshotJournal.restoreSucceeded(file: "vmstate.bin", seconds: 51))
                .hasPrefix("snapshot.restore: ok — состояние поднято из vmstate.bin, до ответа демона 51 с")
        )
        XCTAssertTrue(
            ruText(SnapshotJournal.restoreRefused(.partialStateOnly(bytes: 10, lastSaveFailure: nil)))
                .hasPrefix("snapshot.restore: отказ — код=interrupted; есть только недописанный")
        )
        // Сирота прошлой записи: убрана перед новой попыткой, а не
        // переиспользована частично записанной.
        XCTAssertTrue(
            ruText(SnapshotJournal.stalePartialRemoved(bytes: 64_000_000))
                .hasPrefix("snapshot.save: убираю недописанный vmstate.bin.part (64 МБ)")
        )
        // Повтор после отказа — один автоматический, и он назван в журнале.
        XCTAssertTrue(
            ruText(SnapshotJournal.saveRetry(.writeFailed, attempt: 2, of: 2))
                .hasPrefix("snapshot.save: повтор — код=write-failed; попытка 2 из 2")
        )
        // На старте `interrupted` — не приговор: `.part` убрали и смотрим снова.
        XCTAssertTrue(
            ruText(SnapshotJournal.restoreRetry(
                afterRemoving: 64_000_000,
                reason: .untranslated("код=write-failed")
            ))
                .hasPrefix("snapshot.restore: повтор — недописанный vmstate.bin.part (64 МБ) удалён")
        )
        XCTAssertTrue(
            ruText(SnapshotJournal.coldBoot(.noStateFile(lastSaveFailure: nil)))
                .hasPrefix("boot.cold: причина — код=no-state; файла состояния нет")
        )
        XCTAssertEqual(
            ruText(SnapshotJournal.unfinishedSnapshot()),
            "снимок не дописан при закрытии — поднимаю с нуля"
        )
    }

    // MARK: - Файлы попытки

    func testAttemptRoundTripAndSizes() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)

        XCTAssertNil(store.stateBytes)
        XCTAssertNil(store.partialBytes)
        XCTAssertNil(store.loadAttempt())

        try Data(repeating: 7, count: 4096).write(to: store.partialURL)
        XCTAssertEqual(store.partialBytes, 4096)

        store.writeAttempt(SnapshotAttempt(
            result: .failed,
            reason: .untranslated("migrate: отказано"),
            at: Date(timeIntervalSince1970: 1)
        ))
        let attempt = try XCTUnwrap(store.loadAttempt())
        XCTAssertEqual(attempt.result, .failed)
        XCTAssertEqual(attempt.reason, .untranslated("migrate: отказано"))
        XCTAssertEqual(ruText(attempt.failureReason), "migrate: отказано")

        store.writeAttempt(SnapshotAttempt(result: .saved, bytes: 10, seconds: 1.5))
        XCTAssertNil(store.loadAttempt()?.failureReason)
    }

    func testSkippedAttemptStillHasReasonForNextLaunch() {
        let attempt = SnapshotAttempt(result: .skipped)
        XCTAssertEqual(ruText(attempt.failureReason), "попытки не было")
    }
}
