// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Proof for the data-loss fix of 13.12.2026: «Удалить распакованное» снимает
/// только производные файлы среды, а диск данных с контейнерами, образами и
/// томами остаётся; «файл есть, но блоков 0» — сбой чтения, а не пустой диск.
final class GuestDiskTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("guest-disk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func write(_ name: String, bytes: Int) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(repeating: 0x7a, count: bytes).write(to: url)
        return url
    }

    // MARK: - resetUnpacked

    /// Главный инвариант: сброс не уносит диск данных. Проверяем не только
    /// «файл на месте», но и содержимое — иначе удалённый и заново созданный
    /// пустой файл проходил бы проверку.
    func testResetKeepsDataDiskAndDropsOnlyUnpacked() throws {
        let dataDisk = try write(GuestDisk.dataFileName, bytes: 4096)
        let guest = try write(GuestDisk.diskFileName, bytes: 2048)
        let stamp = try write(GuestDisk.stampFileName, bytes: 32)
        let before = try Data(contentsOf: dataDisk)

        let removed = GuestDisk.resetUnpacked(in: directory)

        XCTAssertEqual(Set(removed), [GuestDisk.diskFileName, GuestDisk.stampFileName])
        XCTAssertFalse(FileManager.default.fileExists(atPath: guest.path), "guest.img должен быть снят")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stamp.path), "image.stamp должен быть снят")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dataDisk.path), "docker-data.img остаётся")
        XCTAssertEqual(try Data(contentsOf: dataDisk), before, "содержимое диска данных не изменилось")
    }

    /// Диск данных не попадает в сброс, даже если его имя появится в списке
    /// распакованного: защита по имени, а не по надежде на аккуратность.
    func testProtectedNameNeverRemoved() throws {
        XCTAssertTrue(GuestDisk.protectedNames.contains(GuestDisk.dataFileName))
        XCTAssertFalse(
            GuestDisk.unpackedNames
                .filter { !GuestDisk.protectedNames.contains($0) }
                .contains(GuestDisk.dataFileName)
        )
    }

    func testResetOnEmptyDirectoryReportsNothing() {
        XCTAssertEqual(GuestDisk.resetUnpacked(in: directory), [])
    }

    // MARK: - Состояние диска данных

    func testExistingFileWithoutBlocksIsReadFailureNotEmpty() throws {
        // Разреженный файл: логический размер есть, занятых блоков нет.
        let url = directory.appendingPathComponent(GuestDisk.dataFileName)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 64 << 30)
        try handle.close()

        XCTAssertEqual(GuestDisk.classify(logicalSize: 64 << 30, allocatedSize: 0), .unreadable)
        XCTAssertEqual(GuestDisk.state(of: url), .unreadable, "файл есть, блоки 0 — это сбой чтения")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "файл остаётся на месте")
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        XCTAssertEqual(Int64(size), 64 << 30, "размер не изменился — файл не пересоздан")
    }

    func testAllocatedFileIsReady() throws {
        let url = try write(GuestDisk.dataFileName, bytes: 1 << 20)
        XCTAssertEqual(GuestDisk.state(of: url), .ready)
    }

    func testMissingFileIsMissing() throws {
        let url = directory.appendingPathComponent(GuestDisk.dataFileName)
        XCTAssertEqual(GuestDisk.state(of: url), .missing)
    }

    func testZeroLengthFileIsEmptyAndRefillable() throws {
        let url = directory.appendingPathComponent(GuestDisk.dataFileName)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        XCTAssertEqual(GuestDisk.state(of: url), .empty)
    }

    func testClassificationTable() {
        XCTAssertEqual(GuestDisk.classify(logicalSize: 1, allocatedSize: 4096), .ready)
        XCTAssertEqual(GuestDisk.classify(logicalSize: 0, allocatedSize: 0), .empty)
        XCTAssertEqual(GuestDisk.classify(logicalSize: 1, allocatedSize: 0), .unreadable)
        XCTAssertEqual(GuestDisk.classify(logicalSize: 1 << 30, allocatedSize: 4096), .ready)
    }

    /// Текст ошибки говорит человеку, что файл не тронут: иначе следующий шаг —
    /// «удалить и попробовать снова», то есть ровно та потеря данных.
    func testUnreadableMessagePromisesNoChanges() {
        let text = GuestDisk.Failure.dataDiskUnreadable("/x/docker-data.img").description
        XCTAssertTrue(text.contains("не читаются"), text)
        XCTAssertTrue(text.contains("не тронут"), text)
    }

    // MARK: - Явный сброс rw-слоя контейнеров (этап 1 immutable-vm)

    func testExplicitResetRemovesOnlyDataDisk() throws {
        let dataDisk = try write(GuestDisk.dataFileName, bytes: 4096)
        let guest = try write(GuestDisk.diskFileName, bytes: 2048)
        let stamp = try write(GuestDisk.stampFileName, bytes: 32)

        let removed = try GuestDisk.resetDataDisk(
            in: directory, confirmed: true, engineStopped: true
        )

        XCTAssertTrue(removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dataDisk.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: guest.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stamp.path))
    }

    func testResetWithoutConfirmationOrWithRunningEngineDoesNothing() throws {
        let dataDisk = try write(GuestDisk.dataFileName, bytes: 4096)
        let before = try Data(contentsOf: dataDisk)

        XCTAssertThrowsError(
            try GuestDisk.resetDataDisk(in: directory, confirmed: false, engineStopped: true)
        ) { error in
            XCTAssertEqual(error as? GuestDisk.ResetFailure, .notConfirmed)
        }
        XCTAssertThrowsError(
            try GuestDisk.resetDataDisk(in: directory, confirmed: true, engineStopped: false)
        ) { error in
            XCTAssertEqual(error as? GuestDisk.ResetFailure, .engineRunning)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: dataDisk.path))
        XCTAssertEqual(try Data(contentsOf: dataDisk), before)
    }

    func testResetIsIdempotentAndRefusesUnreadableDisk() throws {
        XCTAssertFalse(
            try GuestDisk.resetDataDisk(in: directory, confirmed: true, engineStopped: true),
            "отсутствующий диск — уже сброшен"
        )

        let url = directory.appendingPathComponent(GuestDisk.dataFileName)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 64 << 30)
        try handle.close()

        XCTAssertThrowsError(
            try GuestDisk.resetDataDisk(in: directory, confirmed: true, engineStopped: true)
        ) { error in
            guard case GuestDisk.ResetFailure.dataDiskUnreadable = error else {
                return XCTFail("ожидали dataDiskUnreadable, получили \(error)")
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "нечитаемый файл не удалён")
    }
}
