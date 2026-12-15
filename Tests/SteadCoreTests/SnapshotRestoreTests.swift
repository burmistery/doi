// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Восстановление среды из файла состояния вместо загрузки с нуля.
///
/// Проверяется то, что решается до движка: можно ли восстанавливаться, что
/// сказать человеку, если снимок не подошёл, и как отличить дописанный снимок
/// от оборванного. Повторная инициализация QEMU в одном процессе — свойство
/// шва (`stead_qemu_start` отказывает при живом экземпляре), на Linux оно не
/// исполняется и проверяется только на устройстве.
final class SnapshotRestoreTests: XCTestCase {
    /// Текст сообщения ядра по-русски: слова выбирает приложение.
    private func ruText(_ message: LocalizedMessage?) -> String {
        guard let message else { return "" }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    private let fingerprint = RuntimeFingerprint(
        appVersion: "1.0",
        qemuVersion: "qemu-189421488",
        guestImageDigest: "vmlinuz:1|initramfs-virt:2|guest.img.zlib:3"
    )

    private let disks = [
        SnapshotDisk(fileName: "guest.img", format: "raw"),
        SnapshotDisk(fileName: "docker-data.img", format: "raw"),
    ]

    private func manifest(
        memory: Int = 1024, cpus: Int = 2, disk: Int = 64, valid: Bool = true
    ) -> SnapshotManifest {
        SnapshotManifest(
            fingerprint: fingerprint,
            memoryMB: memory,
            cpuCount: cpus,
            diskSizeGB: disk,
            createdAt: Date(timeIntervalSince1970: 0),
            valid: valid,
            disks: disks
        )
    }

    private func decide(_ snapshot: SnapshotManifest?, stateExists: Bool = true) -> StartDecision {
        SnapshotPolicy.decide(
            snapshot: snapshot,
            stateExists: stateExists,
            currentFingerprint: fingerprint,
            requestedMemoryMB: 1024,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 64,
            currentDisks: disks
        )
    }

    func testCompleteMatchingSnapshotIsRestored() {
        XCTAssertEqual(decide(manifest()), .restoreSnapshot)
        XCTAssertTrue(decide(manifest()).isRestore)
    }

    /// Манифест без файла состояния — это оборванная запись, а не снимок:
    /// восстанавливаться не из чего, и повторять попытку не нужно.
    func testManifestWithoutStateFileIsNotASnapshot() {
        XCTAssertEqual(decide(manifest(), stateExists: false), .coldBoot(reason: .noSnapshot))
    }

    /// Обновился движок: снимок не совместим, но человек видит причину, а не
    /// тихий сброс среды.
    func testChangedEngineGivesOneHonestColdBoot() {
        let other = RuntimeFingerprint(
            appVersion: "1.0",
            qemuVersion: "qemu-999999",
            guestImageDigest: fingerprint.guestImageDigest
        )
        let decision = SnapshotPolicy.decide(
            snapshot: manifest(),
            stateExists: true,
            currentFingerprint: other,
            requestedMemoryMB: 1024,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 64
        )
        XCTAssertEqual(decision, .coldBoot(reason: .qemuChanged))
        XCTAssertFalse(decision.isRestore)
        XCTAssertEqual(
            ruText(SnapshotPolicy.note(for: decision)),
            "состояние несовместимо, Docker загружена заново (изменился Docker)"
        )
    }

    func testChangedResourcesAlsoGiveColdBoot() {
        let decision = SnapshotPolicy.decide(
            snapshot: manifest(memory: 2048),
            stateExists: true,
            currentFingerprint: fingerprint,
            requestedMemoryMB: 1024,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 64
        )
        XCTAssertEqual(decision, .coldBoot(reason: .resourcesChanged))
    }

    /// Журнал запусков отличает восстановление от загрузки машинным кодом.
    /// Код живёт в строке «Подробности»: заголовок записи — слова (ADR 0006).
    func testRunJournalMarksRestoreWithItsOwnCode() {
        let row = RunRecord.restore(seconds: 4)
        XCTAssertEqual(row.code, .restore)
        XCTAssertFalse(row.line().contains("RUN-RESTORE"), "кода в заголовке нет: \(row.line())")
        XCTAssertTrue(row.matches(row.detailsLine()))
        XCTAssertTrue(row.detailsLine().contains("code=RUN-RESTORE"))
        XCTAssertTrue(row.detailsLine().contains("vmstate.bin"))
    }

    func testDiscardedSnapshotIsSaidOutLoudInJournal() {
        let row = RunRecord.restoreDiscarded(reason: ColdBootReason.qemuChanged.message)
        XCTAssertEqual(row.code, .restoreDiscarded)
        XCTAssertEqual(row.message, SnapshotPolicy.incompatibleMessage)
        XCTAssertTrue(row.detailsLine().contains("code=RUN-RESTORE-DISCARDED"))
    }

    /// Золотой снимок восстанавливается при любом наборе пользовательских
    /// образов (в т.ч. изменённом/пустом): в отпечатке сверяется только образ
    /// гостя. Временный снимок от другого набора образов — не подходит.
    func testGoldenRestoresWhenImageSetChangedButTemporaryDoesNot() {
        let current = RuntimeFingerprint(
            appVersion: fingerprint.appVersion,
            qemuVersion: fingerprint.qemuVersion,
            guestImageDigest: "\(fingerprint.guestImageDigest)|images:sha256:222"
        )
        var golden = manifest()
        golden.kind = .golden
        let goldenDecision = SnapshotPolicy.decide(
            snapshot: golden,
            currentFingerprint: current,
            requestedMemoryMB: 1024,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 64,
            currentDisks: disks
        )
        XCTAssertEqual(goldenDecision, .restoreSnapshot)

        var temporary = manifest()
        temporary.kind = .temporary
        temporary.fingerprint.guestImageDigest = "\(fingerprint.guestImageDigest)|images:sha256:111"
        let temporaryDecision = SnapshotPolicy.decide(
            snapshot: temporary,
            currentFingerprint: current,
            requestedMemoryMB: 1024,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 64,
            currentDisks: disks
        )
        XCTAssertEqual(temporaryDecision, .coldBoot(reason: .guestImageChanged))
    }

    // MARK: - Файлы снимка

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testStoreNeedsBothStateAndManifest() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)

        XCTAssertFalse(store.isComplete, "пустой каталог — снимка нет")

        // Состояние без манифеста: запись оборвалась до конца.
        try Data("QEVM".utf8).write(to: store.stateURL)
        XCTAssertFalse(store.isComplete, "файл состояния без отпечатка — не снимок")

        try store.writeManifest(manifest())
        XCTAssertTrue(store.isComplete)
        XCTAssertEqual(store.loadManifest()?.memoryMB, 1024)
    }

    func testCommitTurnsPartialIntoSnapshot() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)

        try Data("QEVM-partial".utf8).write(to: store.partialURL)
        XCTAssertFalse(store.isComplete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.stateURL.path))

        try store.commit()
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.stateURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.partialURL.path))
    }

    /// Прежний снимок заменяется целиком и только готовым файлом: окна «старого
    /// уже нет, нового ещё нет» быть не должно. Прежний `removeItem` + `move`
    /// оставлял ровно такое окно — приложение, убитое в нём, оставляло только
    /// `.part`, и следующий запуск отвечал `код=interrupted` (13.12).
    func testCommitReplacesPreviousSnapshotWithoutAGap() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)

        try Data("QEVM-old".utf8).write(to: store.stateURL)
        try store.writeManifest(manifest())
        try Data("QEVM-new".utf8).write(to: store.partialURL)

        try store.commit()

        XCTAssertEqual(try Data(contentsOf: store.stateURL), Data("QEVM-new".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.partialURL.path))
        XCTAssertTrue(store.isComplete)
    }

    /// Переименование не удалось — прежний снимок обязан остаться на месте:
    /// атомарная замена не имеет права сносить готовое до того, как появилось
    /// новое.
    func testFailedCommitKeepsPreviousSnapshot() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)

        try Data("QEVM-old".utf8).write(to: store.stateURL)
        // `.part` нет — переименовывать нечего.

        XCTAssertThrowsError(try store.commit())
        XCTAssertEqual(try Data(contentsOf: store.stateURL), Data("QEVM-old".utf8))
    }

    /// Сирота прошлой попытки сообщает свой размер и исчезает: перед новой
    /// записью частично записанный файл не переиспользуется.
    func testRemovePartialReportsOrphanBytes() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)

        XCTAssertNil(store.removePartial(), "убирать нечего — `nil`")

        try Data(repeating: 1, count: 2048).write(to: store.partialURL)
        XCTAssertEqual(store.removePartial(), 2048)
        XCTAssertNil(store.partialBytes)
        XCTAssertNil(store.removePartial())
    }

    func testDiscardRemovesEveryFileOfSnapshot() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)

        try Data("QEVM".utf8).write(to: store.stateURL)
        try store.writeManifest(manifest())
        store.discard()

        XCTAssertFalse(store.isComplete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.manifestURL.path))
    }

    // MARK: - Признак готовности в отпечатке

    func testManifestRoundTripKeepsValidityAndDisks() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)

        try store.writeManifest(manifest())
        let loaded = try XCTUnwrap(store.loadManifest())
        XCTAssertTrue(loaded.valid)
        XCTAssertEqual(loaded.disks, disks)
    }

    /// Отпечаток прежней сборки не знал ни `valid`, ни набора дисков. Такой
    /// снимок не доверяется: иначе файл, снятый посреди загрузки до правки,
    /// продолжал бы восстанавливаться и вешать следующий запуск.
    func testManifestWithoutValidityMarkIsNotTrusted() throws {
        let legacy = """
        {
          "createdAt": "2026-12-13T20:00:00Z",
          "cpuCount": 2,
          "diskSizeGB": 64,
          "fingerprint": {
            "appVersion": "1.0",
            "guestImageDigest": "vmlinuz:1|initramfs-virt:2|guest.img.zlib:3",
            "qemuVersion": "qemu-189421488"
          },
          "memoryMB": 1024
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(SnapshotManifest.self, from: Data(legacy.utf8))
        XCTAssertFalse(manifest.valid)
        XCTAssertTrue(manifest.disks.isEmpty)
        XCTAssertEqual(decide(manifest), .coldBoot(reason: .snapshotInvalid))
    }

    // MARK: - Запись проверяется до переименования

    /// Движок сказал «готово», а на диск попал не он. Такой файл нельзя
    /// делать снимком: `-incoming` с ним уносит приложение через `exit()`.
    func testCommitRefusesAFileThatIsNotQEMUState() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)

        try Data("QEVM-old".utf8).write(to: store.stateURL)
        try store.writeManifest(manifest())
        try Data(repeating: 0x41, count: 4096).write(to: store.partialURL)

        XCTAssertThrowsError(try store.commit()) { error in
            let commit = error as? SnapshotCommitError
            XCTAssertNotNil(commit)
            XCTAssertEqual(commit?.failure, .writeFailed)
            XCTAssertTrue(ruText(commit?.message).contains("QEVM"))
        }
        // Прежний снимок на месте: неудачная замена не имеет права его снести.
        XCTAssertEqual(try Data(contentsOf: store.stateURL), Data("QEVM-old".utf8))
    }

    func testStateFileFormatCheck() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)

        XCTAssertFalse(SnapshotStateFormat.looksLikeState(store.partialURL), "файла нет")
        try Data("QEVM-short".utf8).write(to: store.partialURL)
        XCTAssertTrue(SnapshotStateFormat.looksLikeState(store.partialURL))
        try Data("QE".utf8).write(to: store.partialURL)
        XCTAssertFalse(SnapshotStateFormat.looksLikeState(store.partialURL), "короче минимума")
    }
}
