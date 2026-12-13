// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Том — каталог `Store/volumes/<имя>/` на iPhone, а не именованный том docker.
/// Тесты держат три вещи, на которых это ломается: имя с обходом пути, запись
/// рядом с каталогом (иначе том «есть», а данных нет) и удаление, которое
/// оставляет каталог с файлами.
final class VolumeStoreTests: XCTestCase {
    private var root: URL!
    private var store: VolumeStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-volumes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = VolumeStore(storeRoot: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testCreateMakesDirectoryAndRecord() throws {
        let volume = try store.create(name: "data")

        XCTAssertEqual(volume.name, "data")
        let directory = try store.directory(for: "data")
        var isDirectory: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
            "каталог тома не создан"
        )
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(store.list().map(\.name), ["data"])
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: store.indexURL.path),
            "запись о томе не легла в volumes.json"
        )
    }

    func testCreateRefusesNamesThatEscapeTheStore() throws {
        // Обход пути и разделители — это запись вне Store/volumes, поэтому имя
        // проверяется до любого касания диска.
        for name in ["", "   ", "../etc", "a/b", ".", "..", "a b", "-x", "a:b"] {
            XCTAssertThrowsError(try store.create(name: name), "имя «\(name)» принято") { error in
                guard case VolumeStoreError.badName = error else {
                    return XCTFail("ожидалась ошибка имени для «\(name)», получено \(error)")
                }
            }
        }
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty, "недопустимое имя оставило каталоги: \(leftovers)")
    }

    func testCreateTwiceDoesNotWipeExistingData() throws {
        _ = try store.create(name: "data")
        let file = try store.directory(for: "data").appendingPathComponent("keep.txt")
        try Data("важное".utf8).write(to: file)

        XCTAssertThrowsError(try store.create(name: "data")) { error in
            guard case VolumeStoreError.exists = error else {
                return XCTFail("ожидалась ошибка «уже есть», получено \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: file), Data("важное".utf8))
    }

    func testRemoveDeletesDirectoryWithContentsAndRecord() throws {
        _ = try store.create(name: "data")
        let file = try store.directory(for: "data").appendingPathComponent("keep.txt")
        try Data("важное".utf8).write(to: file)

        try store.remove(name: "data")

        XCTAssertFalse(FileManager.default.fileExists(atPath: try store.directory(for: "data").path))
        XCTAssertEqual(store.list(), [])
    }

    func testResetEmptiesDirectoryButKeepsVolume() throws {
        _ = try store.create(name: "data")
        let file = try store.directory(for: "data").appendingPathComponent("keep.txt")
        try Data("важное".utf8).write(to: file)

        _ = try store.reset(name: "data")

        let directory = try store.directory(for: "data")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(leftovers.isEmpty, "после сброса остались файлы: \(leftovers)")
        XCTAssertEqual(store.list().map(\.name), ["data"])
    }

    func testListReadsDirectoriesEvenWhenIndexIsBroken() throws {
        _ = try store.create(name: "data")
        try Data("{ это не json".utf8).write(to: store.indexURL)

        // Битый индекс не должен прятать данные: каталог — источник правды.
        XCTAssertEqual(store.list().map(\.name), ["data"])
    }

    func testDirectoryForRejectsTraversal() {
        XCTAssertThrowsError(try store.directory(for: "../outside")) { error in
            guard case VolumeStoreError.badName = error else {
                return XCTFail("ожидалась ошибка имени, получено \(error)")
            }
        }
    }

    func testGuestBindPointsAtTheSharedNinePMount() {
        // Один общий проброс в гостя: том — подкаталог /mnt/stead-volumes.
        XCTAssertEqual(VolumeBind.guestBind("data:/data"), "/mnt/stead-volumes/data:/data")
        XCTAssertEqual(VolumeBind.guestBind("data:/var/lib/data:ro"), "/mnt/stead-volumes/data:/var/lib/data:ro")
        XCTAssertEqual("\(VolumeBind.guestRoot)", "/mnt/stead-volumes")
    }

    func testGuestBindLeavesForeignSourcesAlone() {
        // Абсолютный путь хоста на iPhone не существует; молча превращать его в
        // каталог тома — хуже, чем отдать docker его собственную ошибку.
        XCTAssertEqual(VolumeBind.guestBind("/tmp/host:/data"), "/tmp/host:/data")
        XCTAssertEqual(VolumeBind.guestBind("data"), "data")
    }
}
