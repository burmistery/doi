// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest

/// Мёртвый 9p/VirtFS-путь удалён: при обычном старте `-virtfs` не появляется,
/// а образы приходят только через ro virtio-blk (ISO 9660+Joliet).
final class NoLegacy9pTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // SteadCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // корень пакета
    }

    private func read(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testShimDoesNotPassVirtfsOrFsdev() throws {
        let shim = try read("App/Sources/QEMUShim/shim.c")
        XCTAssertFalse(shim.contains("\"-virtfs\""), "шим не должен передавать -virtfs")
        XCTAssertFalse(shim.contains("mount_tag=steadimg"), "9p-шара steadimg не передаётся")
        XCTAssertFalse(shim.contains("fsdev"), "fsdev для Store/oci удалён")
        XCTAssertFalse(shim.contains("stead_qemu_set_share_directory"), "старый вызов шары удалён")
        XCTAssertFalse(shim.contains("g_share_dir"), "каталог 9p-шары удалён")
    }

    func testSwiftDoesNotKnowSharing() throws {
        let host = try read("App/Sources/Stead/QEMUEngineHost.swift")
        XCTAssertFalse(host.contains("ImageShare"), "ImageShare удалён")
        XCTAssertFalse(host.contains("shareActive"), "shareActive удалён")
        XCTAssertFalse(host.contains("set_share_directory"), "шара в Swift не ставится")
        XCTAssertFalse(host.contains("sharedDirectory"), "sharedDirectory удалён")
    }

    func testGuestScriptsHaveNo9pFallback() throws {
        let images = try read("guest/init/stead-images")
        XCTAssertFalse(images.contains("mount_9p"), "9p-резерв удалён из stead-images")
        XCTAssertFalse(images.contains("mount -t 9p"), "mount -t 9p удалён")
        XCTAssertFalse(images.contains("9pnet"), "модули 9p не грузятся")

        let importer = try read("guest/init/stead-images-import")
        XCTAssertFalse(importer.contains("9p"), "9p-упоминаний в stead-images-import нет")
        XCTAssertFalse(importer.contains("disk_written"), "мёртвая tar-сборка удалена")
        XCTAssertFalse(importer.contains("tar -cf \"$tarball\""), "старая tar-сборка удалена")
    }
}
