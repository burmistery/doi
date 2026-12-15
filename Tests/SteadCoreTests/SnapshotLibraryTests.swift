// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Снимки состояния: золотой, цепочка временных с обратной прокруткой,
/// вытеснение старых, атомарность записи, инвалидация по образу гостя и обе
/// кнопки сброса.
final class SnapshotLibraryTests: XCTestCase {
    private let stamp = "guest.img.zlib:111|initramfs-virt:222|vmlinuz:333"
    private let disks = [
        SnapshotDisk(fileName: "guest.img", format: "raw"),
        SnapshotDisk(fileName: "docker-data.img", format: "raw"),
    ]

    private func ruText(_ message: LocalizedMessage?) -> String {
        guard let message else { return "" }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-library-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func manifest(
        stamp: String? = nil,
        createdAt: Date = Date(timeIntervalSince1970: 1_000),
        memory: Int = 1024,
        cpus: Int = 2,
        diskGB: Int = 64,
        kind: SnapshotKind,
        status: SnapshotStatus = .ok,
        reason: SnapshotReason? = nil,
        dockerVersion: String? = "29.10.2"
    ) -> SnapshotManifest {
        SnapshotManifest(
            fingerprint: RuntimeFingerprint(
                appVersion: "1.0",
                qemuVersion: "qemu-1",
                guestImageDigest: stamp ?? self.stamp
            ),
            memoryMB: memory,
            cpuCount: cpus,
            diskSizeGB: diskGB,
            createdAt: createdAt,
            valid: status == .ok,
            disks: disks,
            kind: kind,
            status: status,
            reason: reason,
            dockerVersion: dockerVersion
        )
    }

    private func capability() -> SnapshotCapability {
        SnapshotCapability(disks: disks, saveMethod: .fileMigration, canRestore: true)
    }

    @discardableResult
    private func writeGolden(
        _ library: SnapshotLibrary,
        stamp: String? = nil,
        createdAt: Date = Date(timeIntervalSince1970: 1_000),
        dockerVersion: String? = "29.10.2"
    ) throws -> SnapshotManifest {
        let staging = library.beginGolden()
        try Data("QEVM-golden-\(createdAt.timeIntervalSince1970)".utf8).write(to: staging.partialURL)
        let value = manifest(
            stamp: stamp,
            createdAt: createdAt,
            kind: .golden,
            dockerVersion: dockerVersion
        )
        try library.commitGolden(staging: staging, manifest: value)
        return value
    }

    @discardableResult
    private func writeTemporary(
        _ library: SnapshotLibrary,
        reason: SnapshotReason = .background,
        createdAt: Date = Date(timeIntervalSince1970: 2_000),
        stamp: String? = nil
    ) throws -> SnapshotRecord {
        let staging = library.beginTemporary(reason: reason)
        try Data("QEVM-temp-\(createdAt.timeIntervalSince1970)".utf8).write(to: staging.partialURL)
        let value = manifest(
            stamp: stamp,
            createdAt: createdAt,
            kind: .temporary,
            reason: reason
        )
        return try library.commitTemporary(staging: staging, manifest: value).record
    }

    /// Золотой не зависит от пользовательских образов: смена набора `images:`
    /// не инвалидирует и не перезаписывает его, а временные снимки со старым
    /// набором по-прежнему отбрасываются.
    func testGoldenSurvivesImageSetChangeWhileOldTemporaryIsDropped() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        let goldenStamp = SnapshotStamp.guestOnly(stamp)
        try writeGolden(library, stamp: goldenStamp, createdAt: Date(timeIntervalSince1970: 1_000))
        try writeTemporary(
            library,
            createdAt: Date(timeIntervalSince1970: 2_001),
            stamp: "\(goldenStamp)|images:sha256:111"
        )
        let current = "\(goldenStamp)|images:sha256:222"

        let invalidation = library.reconcile(guestStamp: current)
        XCTAssertNil(invalidation, "смена набора образов не инвалидирует золотой")
        XCTAssertTrue(library.hasValidGolden())
        XCTAssertTrue(library.hasValidGolden(guestStamp: current))
        XCTAssertTrue(library.hasValidGolden(guestStamp: goldenStamp))
        XCTAssertEqual(library.restoreCandidates().map(\.name), ["golden"])
        XCTAssertTrue(library.allTemporaries().isEmpty, "временный от другого набора образов удалён")
    }

    /// Смена самого образа гостя по-прежнему инвалидирует золотой — даже если
    /// набор пользовательских образов не менялся.
    func testGoldenStillInvalidatedWhenGuestImageChanges() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library, stamp: "guest-a", createdAt: Date(timeIntervalSince1970: 1_000))
        let invalidation = library.reconcile(guestStamp: "guest-b|images:sha256:111")
        XCTAssertEqual(
            invalidation,
            GoldenInvalidation(oldStamp: "guest-a", newStamp: "guest-b|images:sha256:111")
        )
        XCTAssertFalse(library.hasValidGolden(guestStamp: "guest-b|images:sha256:111"))
    }

    // MARK: - Цепочка восстановления

    func testRestoreCandidatesGoNewestTempThenOlderThenGolden() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library)
        try writeTemporary(library, createdAt: Date(timeIntervalSince1970: 2_001))
        try writeTemporary(library, createdAt: Date(timeIntervalSince1970: 2_002))

        XCTAssertEqual(
            library.restoreCandidates().map(\.name),
            ["temp-2", "temp-1", "golden"]
        )
        let candidates = library.restoreCandidates()
        XCTAssertEqual(candidates.map(\.kind), [.temporary, .temporary, .golden])
    }

    func testCorruptLastTemporaryIsSkippedAndChainFallsBack() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library)
        try writeTemporary(library, createdAt: Date(timeIntervalSince1970: 2_001))
        try writeTemporary(library, createdAt: Date(timeIntervalSince1970: 2_002))

        // Испортили последний временный: обрезали файл состояния.
        try Data("QEVM".utf8).write(to: library.store(named: "temp-2").stateURL)

        let broken = library.diagnosis(
            for: "temp-2",
            capability: capability(),
            currentFingerprint: manifest(kind: .golden).fingerprint,
            memoryMB: 1024,
            cpuCount: 2,
            diskSizeGB: 64
        )
        XCTAssertNotNil(broken.primary, "обрезанный temp-2 не должен считаться годным")
        XCTAssertTrue(broken.primary?.warrantsDiscard == true)

        let chain = library.restorableChain(
            capability: capability(),
            currentFingerprint: manifest(kind: .golden).fingerprint,
            memoryMB: 1024,
            cpuCount: 2,
            diskSizeGB: 64
        )
        XCTAssertEqual(chain.map(\.name), ["temp-1", "golden"])
    }

    func testCorruptTempsFallBackToGoldenThenCold() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library)
        try writeTemporary(library)
        try Data("QEVM".utf8).write(to: library.store(named: "temp-1").stateURL)

        let fingerprint = manifest(kind: .golden).fingerprint
        var chain = library.restorableChain(
            capability: capability(),
            currentFingerprint: fingerprint,
            memoryMB: 1024,
            cpuCount: 2,
            diskSizeGB: 64
        )
        XCTAssertEqual(chain.map(\.name), ["golden"])

        try Data("not-qemu".utf8).write(to: library.store(named: "golden").stateURL)
        chain = library.restorableChain(
            capability: capability(),
            currentFingerprint: fingerprint,
            memoryMB: 1024,
            cpuCount: 2,
            diskSizeGB: 64
        )
        XCTAssertTrue(chain.isEmpty, "не осталось годных — будет холодная загрузка")
    }

    func testTemporaryDoesNotOverwriteGolden() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        let goldenTime = Date(timeIntervalSince1970: 1_000)
        try writeGolden(library, createdAt: goldenTime)
        let goldenBytes = try Data(contentsOf: library.goldenStore.stateURL)

        try writeTemporary(library, createdAt: Date(timeIntervalSince1970: 2_001))
        try writeTemporary(library, createdAt: Date(timeIntervalSince1970: 2_002))

        let golden = library.goldenStore
        XCTAssertTrue(golden.isComplete)
        XCTAssertEqual(try Data(contentsOf: golden.stateURL), goldenBytes)
        XCTAssertEqual(golden.loadManifest()?.createdAt, goldenTime)
        XCTAssertEqual(
            library.records().filter { $0.kind == .golden }.count,
            1,
            "золотой остаётся один и на месте"
        )
        XCTAssertEqual(library.successfulTemporaries().map(\.name), ["temp-2", "temp-1"])
    }

    // MARK: - Вытеснение старых

    func testOldTemporariesAreEvictedKeepingRecentOnes() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library)

        var records: [SnapshotRecord] = []
        for index in 1...5 {
            let staging = library.beginTemporary(reason: .background)
            try Data("QEVM-temp-\(index)".utf8).write(to: staging.partialURL)
            let value = manifest(
                createdAt: Date(timeIntervalSince1970: TimeInterval(2_000 + index)),
                kind: .temporary,
                reason: .background
            )
            let result = try library.commitTemporary(staging: staging, manifest: value)
            records.append(result.record)
        }

        XCTAssertEqual(records.map(\.name), ["temp-1", "temp-2", "temp-3", "temp-4", "temp-5"])
        XCTAssertEqual(
            library.successfulTemporaries().map(\.name),
            ["temp-5", "temp-4", "temp-3"],
            "остаются три последних, старые вытеснены"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.directoryURL(named: "temp-1").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.directoryURL(named: "temp-2").path))
    }

    func testEvictionNeverLeavesFewerThanTwoSuccessfulTemporaries() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory, maxTemporary: 1, minimumTemporary: 2)
        for index in 1...4 {
            let staging = library.beginTemporary(reason: .background)
            try Data("QEVM-temp-\(index)".utf8).write(to: staging.partialURL)
            let value = manifest(
                createdAt: Date(timeIntervalSince1970: TimeInterval(2_000 + index)),
                kind: .temporary,
                reason: .background
            )
            _ = try library.commitTemporary(staging: staging, manifest: value)
        }
        XCTAssertEqual(
            library.successfulTemporaries().map(\.name),
            ["temp-4", "temp-3"],
            "ниже двух успешных временных вытеснение не идёт"
        )
    }

    // MARK: - Атомарность записи

    func testInterruptedWriteIsInvisibleUntilCommit() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library)

        // Пишем в скрытый staging и «падаем» до переименования.
        let staging = library.beginTemporary(reason: .background)
        try Data("QEVM-partial-write".utf8).write(to: staging.partialURL)

        XCTAssertTrue(library.records().filter { $0.kind == .temporary }.isEmpty)
        XCTAssertTrue(library.restoreCandidates().map(\.name) == ["golden"])
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: library.directoryURL(named: "temp-1").path
            )
        )

        // Сироту убираем при следующем открытии каталога; старт по числу
        // убранных staging-каталогов понимает, что снимок не был дописан.
        XCTAssertEqual(library.cleanupStaging(), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.directory.path))

        // Теперь нормальная запись появляется целиком.
        let record = try writeTemporary(library)
        XCTAssertEqual(record.name, "temp-1")
        XCTAssertEqual(record.status, .ok)
        XCTAssertGreaterThan(record.bytes, 0)
    }

    func testCommitRefusesBrokenPartialAndKeepsPreviousSnapshots() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library)
        try writeTemporary(library)

        let staging = library.beginTemporary(reason: .background)
        try Data("not-a-state".utf8).write(to: staging.partialURL)
        XCTAssertThrowsError(
            try library.commitTemporary(
                staging: staging,
                manifest: manifest(kind: .temporary, reason: .background)
            )
        )

        // Прежние снимки целы, недописанный в список не попал.
        XCTAssertEqual(library.restoreCandidates().map(\.name), ["temp-1", "golden"])
        XCTAssertEqual(library.records().filter { $0.kind == .temporary && $0.status == .ok }.count, 1)
    }

    func testFailedAttemptIsRecordedAsFailedAndIgnoredByRestore() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library)

        let staging = library.beginTemporary(reason: .background)
        try Data("QEVM-broken".utf8).write(to: staging.partialURL)
        let failed = library.abortTemporary(
            staging: staging,
            manifest: manifest(kind: .temporary, reason: .background)
        )
        let record = try XCTUnwrap(failed)
        XCTAssertEqual(record.status, .failed)
        XCTAssertEqual(record.reason, .background)
        XCTAssertEqual(library.restoreCandidates().map(\.name), ["golden"])
        XCTAssertTrue(
            library.records().contains { $0.name == record.name && $0.status == .failed },
            "неуспешная попытка видна в списке отдельной строкой"
        )
    }

    // MARK: - Смена образа гостя

    func testGuestImageChangeInvalidatesGoldenAndDropsOldTemporaries() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library, stamp: "old-stamp", createdAt: Date(timeIntervalSince1970: 1_000))
        try writeTemporary(library, createdAt: Date(timeIntervalSince1970: 2_001))
        try writeTemporary(library, createdAt: Date(timeIntervalSince1970: 2_002))

        let invalidation = library.reconcile(guestStamp: "new-stamp")
        XCTAssertEqual(
            invalidation,
            GoldenInvalidation(oldStamp: "old-stamp", newStamp: "new-stamp")
        )
        XCTAssertFalse(library.hasValidGolden(guestStamp: "new-stamp"))
        XCTAssertTrue(library.successfulTemporaries().isEmpty, "временные от старой ОС удалены")
        XCTAssertTrue(library.restoreCandidates().isEmpty)
        XCTAssertEqual(
            library.records().first(where: { $0.kind == .golden })?.status,
            .failed,
            "недействительный золотой в списке виден как неуспешный"
        )

        let line = ruText(SnapshotJournal.goldenInvalidated(old: "old-stamp", new: "new-stamp"))
        XCTAssertEqual(
            line,
            "снимок устарел: обновился образ гостя — поднимаю с нуля"
        )
        XCTAssertEqual(
            ruText(SnapshotJournal.goldenInvalidated(
                old: "guest-a|images:sha256:111",
                new: "guest-a|images:sha256:222"
            )),
            "снимок устарел: изменился набор образов — поднимаю с нуля"
        )

        // Первый успешный подъём на новом образе создаёт новый золотой, и
        // старый удаляется только после этого.
        let oldGoldenURL = library.directoryURL(named: "golden")
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldGoldenURL.path), "старый ждёт замены")
        try writeGolden(library, stamp: "new-stamp", createdAt: Date(timeIntervalSince1970: 3_000))
        XCTAssertTrue(library.hasValidGolden(guestStamp: "new-stamp"))
        XCTAssertEqual(library.goldenStore.loadManifest()?.createdAt, Date(timeIntervalSince1970: 3_000))
        XCTAssertEqual(library.goldenStore.loadManifest()?.fingerprint.guestImageDigest, "new-stamp")
    }

    func testReconcileKeepsValidGoldenAndTempsOfSameStamp() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library)
        try writeTemporary(library)

        XCTAssertNil(library.reconcile(guestStamp: stamp))
        XCTAssertTrue(library.hasValidGolden(guestStamp: stamp))
        XCTAssertEqual(library.successfulTemporaries().map(\.name), ["temp-1"])
    }

    // MARK: - Обе кнопки

    func testResetTemporarySnapshotsRemovesTempsAndKeepsGolden() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library)
        try writeTemporary(library)
        try writeTemporary(library)

        let removed = library.removeTemporaries()
        XCTAssertEqual(Set(removed), ["temp-1", "temp-2"])
        XCTAssertEqual(library.records().map(\.name), ["golden"])
        XCTAssertEqual(library.restoreCandidates().map(\.name), ["golden"])
        XCTAssertTrue(library.goldenStore.isComplete)
        XCTAssertEqual(
            ruText(SnapshotJournal.resetTemporaries(removed: ["temp-1", "temp-2"])),
            "snapshot.reset: временные снимки удалены (temp-1, temp-2)"
        )
    }

    func testResetAllRemovesEverythingThenNewGoldenIsCreatedWithoutTouchingData() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Данные среды (диск данных) не должны пострадать при сбросе снимков.
        let dataDisk = directory.appendingPathComponent("docker-data.img")
        try Data("user-data".utf8).write(to: dataDisk)

        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library, createdAt: Date(timeIntervalSince1970: 1_000))
        try writeTemporary(library)
        try writeTemporary(library)

        library.removeAllSnapshots()
        XCTAssertTrue(library.records().isEmpty)
        XCTAssertTrue(library.restoreCandidates().isEmpty)
        XCTAssertFalse(library.hasValidGolden())
        XCTAssertTrue(FileManager.default.fileExists(atPath: dataDisk.path), "данные пользователя на месте")

        try writeGolden(library, createdAt: Date(timeIntervalSince1970: 4_000))
        let golden = try XCTUnwrap(library.records().first(where: { $0.kind == .golden }))
        XCTAssertEqual(golden.name, "golden")
        XCTAssertEqual(golden.createdAt, Date(timeIntervalSince1970: 4_000))
        XCTAssertEqual(golden.status, .ok)
        XCTAssertEqual(library.records().count, 1, "старые снимки не вернулись")
        XCTAssertEqual(
            ruText(SnapshotJournal.resetAll()),
            "snapshot.reset: все снимки удалены, поднимаю Docker заново для нового золотого"
        )
    }

    // MARK: - Строки журнала цепочки

    func testChainJournalLinesHaveRequiredFormat() {
        XCTAssertEqual(
            ruText(SnapshotJournal.restoreNamedOK(name: "temp-2")),
            "snapshot.restore: temp-2 ok"
        )
        XCTAssertEqual(
            ruText(SnapshotJournal.restoreRejected(
                name: "temp-3",
                reason: .untranslated("файл обрезан"),
                next: SnapshotJournal.restoreNext(name: "temp-2")
            )),
            "snapshot.restore: temp-3 отказ (файл обрезан) → пробую temp-2"
        )
        XCTAssertEqual(
            ruText(SnapshotJournal.restoreRejected(
                name: "temp-2",
                reason: .untranslated("не тот образ"),
                next: SnapshotJournal.restoreNextGolden()
            )),
            "snapshot.restore: temp-2 отказ (не тот образ) → golden"
        )
        XCTAssertEqual(
            ruText(SnapshotJournal.restoreRejected(
                name: "golden",
                reason: .untranslated("испорчен"),
                next: SnapshotJournal.restoreNextCold()
            )),
            "snapshot.restore: golden отказ (испорчен) → cold"
        )
        XCTAssertEqual(
            ruText(SnapshotJournal.goldenCreated(stamp: "s1", dockerVersion: "29.10.2")),
            "snapshot.golden: ok — создан (s1), Docker 29.10.2"
        )
    }
}
