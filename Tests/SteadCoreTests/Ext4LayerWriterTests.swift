// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

#if os(Linux)
/// Запись OCI-слоёв в ext4-образ через lwext4: нативные whiteout-маркеры
/// (char 0:0), xattr (trusted/user), симлинки, хардлинки, потоковая запись.
/// Проверка — независимая, через e2fsck и debugfs (без root/loop-mount).
final class Ext4LayerWriterTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-ext4-layer-\(UUID().uuidString)")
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
        let text = String(decoding: data, as: UTF8.self)
        let cleaned = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("debugfs ") }
            .joined(separator: "\n")
        return (p.terminationStatus, cleaned)
    }

    private func makeImage(name: String = "disk.ext4", megabytes: Int = 64) throws -> URL {
        let url = dir.appendingPathComponent(name)
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        try fh.truncate(atOffset: UInt64(megabytes) * 1024 * 1024)
        try fh.close()
        // lwext4 не понимает metadata_csum.
        let (status, output) = try run("mkfs.ext4", ["-F", "-q", "-O", "^metadata_csum", url.path])
        XCTAssertEqual(status, 0, output)
        return url
    }

    private func debugfs(_ command: String, image: URL) throws -> String {
        let (status, output) = try run("debugfs", ["-R", command, image.path])
        XCTAssertEqual(status, 0, "debugfs \(command): \(output)")
        return output
    }

    private func fsck(_ image: URL) throws {
        let (status, output) = try run("e2fsck", ["-fn", image.path])
        XCTAssertEqual(status, 0, "e2fsck: \(output)")
    }

    // MARK: - Тесты

    func testTwoLayersNativeWhiteoutsXattrsLinks() throws {
        let image = try makeImage()

        var layer1 = TarMaker()
        layer1.add("etc/", type: 0x35, mode: 0o755, uid: 0, gid: 0, mtime: 1_700_000_000)
        layer1.add("etc/config", mode: 0o644, uid: 1000, gid: 1000, mtime: 1_700_000_000, data: Array("old".utf8))
        layer1.add("etc/keep", mode: 0o644, mtime: 1_700_000_000, data: Array("keep".utf8))
        layer1.add("opq/", type: 0x35, mode: 0o755, mtime: 1_700_000_000)
        layer1.add("opq/old.txt", mode: 0o644, mtime: 1_700_000_000, data: Array("old".utf8))
        layer1.add(
            "etc/conf-link",
            type: 0x32,
            mode: 0o777,
            mtime: 1_700_000_000,
            linkname: "config"
        )
        layer1.add(
            "etc/cap",
            mode: 0o755,
            mtime: 1_700_000_000,
            data: Array("cap".utf8),
            pax: [
                ("SCHILY.xattr.security.capability", Data([0x01, 0x00, 0x00, 0x02, 0x00, 0x20, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])),
                ("SCHILY.xattr.user.foo", Data("bar".utf8))
            ]
        )

        var layer2 = TarMaker()
        layer2.add("etc/config", mode: 0o600, uid: 0, gid: 0, mtime: 1_700_000_100, data: Array("new".utf8))
        layer2.add("etc/.wh.keep", mode: 0o000, mtime: 1_700_000_100)
        layer2.add("opq/", type: 0x35, mode: 0o755, mtime: 1_700_000_100)
        layer2.add("opq/.wh..wh..opq", mode: 0o000, mtime: 1_700_000_100)
        layer2.add("etc/config-hard", type: 0x31, mode: 0o644, mtime: 1_700_000_100, linkname: "etc/config")

        do {
            let volume = try Ext4Volume(path: image.path)
            let writer = Ext4LayerWriter(volume: volume, root: "/layer")
            let r1 = try writer.apply(data: layer1.finish(), compression: .none, whiteoutMode: .native)
            XCTAssertEqual(r1.appliedEntries, 7, "\(r1.warnings)")
            let r2 = try writer.apply(data: layer2.finish(), compression: .none, whiteoutMode: .native)
            XCTAssertEqual(r2.warnings, [])

            XCTAssertEqual(try volume.readFile("/layer/etc/config"), Data("new".utf8))
            XCTAssertEqual(try volume.readLink("/layer/etc/conf-link"), "config")
            XCTAssertTrue(volume.exists("/layer/etc/keep"), "whiteout-маркер должен существовать")
            XCTAssertFalse(volume.exists("/layer/etc/.wh.keep"), "tar-имя .wh.keep не должно остаться")
            XCTAssertEqual(try volume.readFile("/layer/etc/cap"), Data("cap".utf8))
            XCTAssertEqual(try volume.readFile("/layer/opq/old.txt"), Data("old".utf8), "native opaque не удаляет содержимое")
            try volume.unmount()
        }

        try fsck(image)

        // Независимая проверка через debugfs.
        let ls = try debugfs("ls -l /layer/etc", image: image)
        XCTAssertTrue(ls.contains("config"), ls)
        XCTAssertTrue(ls.contains("config-hard"), ls)

        let statWhiteout = try debugfs("stat /layer/etc/keep", image: image)
        XCTAssertTrue(statWhiteout.contains("character special"), statWhiteout)
        XCTAssertTrue(statWhiteout.contains("00:00"), statWhiteout)

        let statConfig = try debugfs("stat /layer/etc/config", image: image)
        XCTAssertTrue(statConfig.contains("Mode:  0600"), statConfig)
        XCTAssertTrue(statConfig.contains("Links: 2"), statConfig)
        XCTAssertTrue(statConfig.contains("mtime: 0x6553f164"), statConfig)

        let statHard = try debugfs("stat /layer/etc/config-hard", image: image)
        XCTAssertTrue(statHard.contains("Links: 2"), statHard)
        // Один и тот же inode.
        let inodeOf: (String) -> String = { text in
            text.split(separator: "\n").first { $0.lowercased().hasPrefix("inode:") }.map(String.init) ?? text
        }
        XCTAssertEqual(inodeOf(statConfig), inodeOf(statHard))

        let statLink = try debugfs("stat /layer/etc/conf-link", image: image)
        XCTAssertTrue(statLink.contains("config"), statLink)

        let eaOpaque = try debugfs("ea_get /layer/opq trusted.overlay.opaque", image: image)
        XCTAssertTrue(eaOpaque.contains("y"), eaOpaque)
        let eaList = try debugfs("ea_list /layer/opq", image: image)
        XCTAssertTrue(eaList.contains("trusted.overlay.opaque"), eaList)

        let eaUser = try debugfs("ea_get /layer/etc/cap user.foo", image: image)
        XCTAssertTrue(eaUser.contains("bar"), eaUser)
        let eaSec = try debugfs("ea_list /layer/etc/cap", image: image)
        XCTAssertTrue(eaSec.contains("security.capability"), eaSec)

        let cat = try debugfs("cat /layer/etc/config", image: image)
        XCTAssertTrue(cat.hasPrefix("new"), cat)
    }

    func testFlattenModeRemovesEntries() throws {
        let image = try makeImage()

        var layer1 = TarMaker()
        layer1.add("etc/", type: 0x35, mode: 0o755)
        layer1.add("etc/keep", data: Array("keep".utf8))
        layer1.add("opq/", type: 0x35, mode: 0o755)
        layer1.add("opq/old.txt", data: Array("old".utf8))

        var layer2 = TarMaker()
        layer2.add("etc/.wh.keep")
        layer2.add("opq/", type: 0x35, mode: 0o755)
        layer2.add("opq/.wh..wh..opq")

        do {
            let volume = try Ext4Volume(path: image.path)
            let writer = Ext4LayerWriter(volume: volume, root: "/")
            _ = try writer.apply(data: layer1.finish(), compression: .none, whiteoutMode: .flatten)
            let report = try writer.apply(data: layer2.finish(), compression: .none, whiteoutMode: .flatten)
            XCTAssertEqual(report.warnings, [])
            XCTAssertFalse(volume.exists("/etc/keep"))
            XCTAssertFalse(volume.exists("/etc/.wh.keep"))
            XCTAssertFalse(volume.exists("/opq/old.txt"))
            let dirs = try volume.listDirectory("/opq")
            XCTAssertTrue(dirs.isEmpty)
            try volume.unmount()
        }

        try fsck(image)
        let eaList = try debugfs("ea_list /opq", image: image)
        XCTAssertFalse(eaList.contains("trusted.overlay.opaque"), eaList)
    }

    func testStreamingBigFile() throws {
        let image = try makeImage(megabytes: 48)
        let size = 9 * 1024 * 1024 + 123
        var content = [UInt8](repeating: 0, count: size)
        for i in stride(from: 0, to: size, by: 4096) {
            content[i] = UInt8(truncatingIfNeeded: i &* 7)
        }

        var layer = TarMaker()
        layer.add("big.bin", mode: 0o644, mtime: 1_700_000_000, data: content)

        do {
            let volume = try Ext4Volume(path: image.path)
            let writer = Ext4LayerWriter(volume: volume, root: "/rootfs")
            let report = try writer.apply(data: layer.finish(), compression: .none, whiteoutMode: .native)
            XCTAssertEqual(report.warnings, [])
            XCTAssertEqual(try volume.readFile("/rootfs/big.bin"), Data(content))
            try volume.unmount()
        }

        try fsck(image)
        // Независимо: выгрузить файл из образа через debugfs и сверить длину.
        let out = dir.appendingPathComponent("out.bin")
        _ = try debugfs("dump /rootfs/big.bin \(out.path)", image: image)
        let dumped = try Data(contentsOf: out)
        XCTAssertEqual(dumped.count, size)
        XCTAssertEqual(dumped, Data(content))
    }

    func testApplyToSubdirectoryKeepsRootClean() throws {
        let image = try makeImage()
        var layer = TarMaker()
        layer.add("dir/", type: 0x35, mode: 0o755)
        layer.add("dir/file.txt", mode: 0o640, uid: 123, gid: 456, mtime: 1_700_000_200, data: Array("payload".utf8))

        do {
            let volume = try Ext4Volume(path: image.path)
            try volume.writeFile("/precious.txt", data: Data("keep me".utf8))
            let writer = Ext4LayerWriter(volume: volume, root: "/snapshots/abc")
            let report = try writer.apply(data: layer.finish(), compression: .none, whiteoutMode: .native)
            XCTAssertEqual(report.warnings, [])
            XCTAssertEqual(try volume.readFile("/snapshots/abc/dir/file.txt"), Data("payload".utf8))
            XCTAssertEqual(try volume.readFile("/precious.txt"), Data("keep me".utf8))
            try volume.unmount()
        }

        try fsck(image)
        let stat = try debugfs("stat /snapshots/abc/dir/file.txt", image: image)
        XCTAssertTrue(stat.contains("Mode:  0640"), stat)
        XCTAssertTrue(stat.contains("User:   123"), stat)
        XCTAssertTrue(stat.contains("Group:   456"), stat)
    }

    /// Бенчмарк записи 100 МиБ дерева в образ. Запускается только с
    /// `STEAD_RUN_EXT4_BENCH=1`, чтобы не тормозить `--fast`.
    func testBenchmark100MiB() throws {
        guard ProcessInfo.processInfo.environment["STEAD_RUN_EXT4_BENCH"] == "1" else {
            throw XCTSkip("STEAD_RUN_EXT4_BENCH != 1")
        }
        let image = try makeImage(megabytes: 160)
        let fileSize = 16 * 1024 * 1024
        let chunk = [UInt8](repeating: 0x5A, count: fileSize)
        var layer = TarMaker()
        for i in 0..<6 {
            layer.add("data/file\(i).bin", data: chunk)
        }
        let payload = layer.finish()
        let payloadBytes = payload.count

        var elapsed = 0.0
        do {
            let volume = try Ext4Volume(path: image.path)
            let writer = Ext4LayerWriter(volume: volume, root: "/bench")
            let started = Date()
            _ = try writer.apply(data: payload, compression: .none, whiteoutMode: .native)
            elapsed = Date().timeIntervalSince(started)
            try volume.unmount()
        }
        // Считаем только полезные данные дерева (96 МиБ), без tar-заголовков.
        let dataMiB = Double(6 * fileSize) / (1024 * 1024)
        let mbps = dataMiB / max(elapsed, 0.0001)
        print(String(format: "BENCH: 100MiB-like tree %.0f MiB in %.3fs = %.1f MiB/s", dataMiB, elapsed, mbps))
        print("BENCH payload bytes: \(payloadBytes)")
        try fsck(image)
    }
}

/// Минимальный сборщик tar для тестов.
private struct TarMaker {
    private var bytes: [UInt8] = []

    mutating func add(
        _ name: String,
        type: UInt8 = 0x30,
        mode: Int = 0o644,
        uid: Int = 1000,
        gid: Int = 1000,
        mtime: Int = 1_700_000_000,
        data: [UInt8] = [],
        linkname: String = "",
        pax: [(String, Data)] = []
    ) {
        if !pax.isEmpty {
            addPaxHeader(pax)
        }
        appendHeader(
            name: name,
            type: type,
            mode: mode,
            uid: uid,
            gid: gid,
            mtime: mtime,
            size: data.count,
            linkname: linkname
        )
        appendData(data)
    }

    func finish() -> Data {
        var result = bytes
        result += [UInt8](repeating: 0, count: 1024)
        return Data(result)
    }

    private mutating func addPaxHeader(_ attrs: [(String, Data)]) {
        var payload: [UInt8] = []
        for (key, value) in attrs {
            var body = Array(key.utf8) + [0x3D] + Array(value) + [0x0A]
            var total = body.count + 2
            while true {
                let digits = String(total).utf8.count
                let computed = digits + 1 + body.count
                if computed == total { break }
                total = computed
            }
            payload += Array(String(total).utf8) + [0x20] + body
            body.removeAll()
        }
        appendHeader(name: "PaxHeaders/entry", type: 0x78, mode: 0o644, uid: 0, gid: 0, mtime: 0, size: payload.count, linkname: "")
        appendData(payload)
    }

    private mutating func appendHeader(
        name: String,
        type: UInt8,
        mode: Int,
        uid: Int,
        gid: Int,
        mtime: Int,
        size: Int,
        linkname: String
    ) {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, _ offset: Int, _ limit: Int) {
            let raw = Array(text.utf8)
            for (i, byte) in raw.prefix(limit).enumerated() {
                header[offset + i] = byte
            }
        }
        put(name, 0, 100)
        put(String(format: "%07o", mode & 0o7777), 100, 8)
        put(String(format: "%07o", uid & 0o7777777), 108, 8)
        put(String(format: "%07o", gid & 0o7777777), 116, 8)
        put(String(format: "%011o", size), 124, 12)
        put(String(format: "%011o", max(0, mtime)), 136, 12)
        for i in 148..<156 { header[i] = 32 }
        header[156] = type
        put(linkname, 157, 100)
        put("ustar", 257, 6)
        put("00", 263, 2)
        var sum = 0
        for byte in header { sum += Int(byte) }
        put(String(format: "%06o", sum), 148, 6)
        header[154] = 0
        header[155] = 32
        bytes += header
    }

    private mutating func appendData(_ data: [UInt8]) {
        bytes += data
        let remainder = data.count % 512
        if remainder != 0 {
            bytes += [UInt8](repeating: 0, count: 512 - remainder)
        }
    }
}
#endif
