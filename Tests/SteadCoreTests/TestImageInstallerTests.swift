// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

#if os(Linux)
/// Карта снапшотов и нативная установка тестового OCI-образа в отдельный
/// ext4-диск (`TestImageInstaller`) — тем же кодом, что работает на iPhone.
final class TestImageInstallerTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-test-image-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func run(_ tool: String, _ args: [String]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/\(tool)")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        p.waitUntilExit()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func makeImage(name: String = "images.img", megabytes: Int = 64) throws -> URL {
        let url = dir.appendingPathComponent(name)
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        try fh.truncate(atOffset: UInt64(megabytes) * 1024 * 1024)
        try fh.close()
        let (status, output) = try run("mkfs.ext4", ["-F", "-q", "-O", "^metadata_csum", url.path])
        XCTAssertEqual(status, 0, output)
        return url
    }

    func testSnapshotMapParsesCommentsAndRows() throws {
        let text = """
        # stead-snapshots map v1
        # chain_id\tsnapshot_id\tfs_path\tdiff_id\tlayer_index\tparent_chain_id\timage_ref
        sha256:aa\t7\tio.containerd.snapshotter.v1.overlayfs/snapshots/7/fs\tsha256:d0\t0\t-\tdocker.io/library/a:latest
        sha256:bb\t8\tio.containerd.snapshotter.v1.overlayfs/snapshots/8/fs\tsha256:d1\t1\tsha256:aa\tdocker.io/library/a:latest
        """
        let rows = try SnapshotMap.parse(Data(text.utf8))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].snapshotID, "7")
        XCTAssertNil(rows[0].parentChainID)
        XCTAssertEqual(rows[1].parentChainID, "sha256:aa")
        XCTAssertEqual(SnapshotMap.rows(forImage: "docker.io/library/a:latest", in: rows).count, 2)
        XCTAssertThrowsError(try SnapshotMap.parse(Data("a\tb\n".utf8)))
    }

    func testLayoutAndApplyWritesLayersIntoExt4Snapshots() throws {
        let archive = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App/Resources/test-oci.tar")
        guard FileManager.default.fileExists(atPath: archive.path) else {
            throw XCTSkip("нет \(archive.path): собери ./scripts/prepare-guest.sh")
        }
        let image = try makeImage()
        let changed = try TestImageInstaller.ensureLayout(imagesDisk: image, archive: archive)
        XCTAssertTrue(changed)
        XCTAssertFalse(try TestImageInstaller.ensureLayout(imagesDisk: image, archive: archive))
        XCTAssertTrue(TestImageInstaller.needsInstall(imagesDisk: image, archive: archive))
        XCTAssertTrue(TestImageInstaller.hasIncompleteInstall(imagesDisk: image))

        let oci = try OCIArchive.load(url: archive)
        XCTAssertEqual(oci.reference, "docker.io/library/stead-test:latest")
        XCTAssertEqual(oci.layers.count, 3)

        // Гость после импорта оставил в корне диска карту с путями fs снапшотов.
        let volume = try Ext4Volume(path: image.path)
        let map = """
        # stead-snapshots map v1
        sha256:c0\t1\tio.containerd.snapshotter.v1.overlayfs/snapshots/1/fs\t\(oci.layers[0].diffID)\t0\t-\t\(oci.reference)
        sha256:c1\t2\tio.containerd.snapshotter.v1.overlayfs/snapshots/2/fs\t\(oci.layers[1].diffID)\t1\tsha256:c0\t\(oci.reference)
        sha256:c2\t3\tio.containerd.snapshotter.v1.overlayfs/snapshots/3/fs\t\(oci.layers[2].diffID)\t2\tsha256:c1\t\(oci.reference)
        """
        try volume.writeFile(TestImageInstaller.mapPath, data: Data(map.utf8))
        try volume.unmount()

        let applied = try TestImageInstaller.apply(imagesDisk: image, archive: archive)
        XCTAssertEqual(applied, 3)
        XCTAssertFalse(TestImageInstaller.needsInstall(imagesDisk: image, archive: archive))
        XCTAssertFalse(TestImageInstaller.hasIncompleteInstall(imagesDisk: image))

        let check = try Ext4Volume(path: image.path, readOnly: true)
        defer { try? check.unmount() }
        XCTAssertTrue(check.exists(TestImageInstaller.readyPath))
        let base = "/io.containerd.snapshotter.v1.overlayfs/snapshots"
        XCTAssertEqual(try check.readFile("\(base)/1/fs/app/keep.txt"), Data("keep-base\n".utf8))
        XCTAssertEqual(try check.readFile("\(base)/2/fs/app/keep.txt"), Data("keep-middle\n".utf8))
        XCTAssertEqual(try check.readFile("\(base)/2/fs/app/mid.txt"), Data("mid-layer\n".utf8))
        XCTAssertEqual(try check.readFile("\(base)/3/fs/app/new.txt"), Data("new-top\n".utf8))
        XCTAssertEqual(try check.readFile("\(base)/3/fs/etc/stead-top.txt"), Data("top-layer\n".utf8))
        // Верхний слой: whiteout .wh.old.txt превращён в нативный маркер old.txt.
        XCTAssertNotNil(try check.listDirectory("\(base)/3/fs/app").first { $0.name == "old.txt" })
    }
}
#endif
