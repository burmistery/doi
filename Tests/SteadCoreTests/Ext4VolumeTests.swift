// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

#if os(Linux)
/// Спайк ext4: rw-работа с образом через lwext4. Тесты гоняют реальный
/// mkfs.ext4/e2fsck/debugfs — только Linux.
final class Ext4VolumeTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-ext4-\(UUID().uuidString)")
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

    private func makeImage(name: String = "disk.ext4", megabytes: Int = 64) throws -> URL {
        let url = dir.appendingPathComponent(name)
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        try fh.truncate(atOffset: UInt64(megabytes) * 1024 * 1024)
        try fh.close()
        // lwext4 не поддерживает metadata_csum/BG_USE_META_CSUM (FINCOM 0x2000):
        // современный mkfs.ext4 включает его по умолчанию, поэтому отключаем.
        let (status, output) = try run("mkfs.ext4", ["-F", "-q", "-O", "^metadata_csum", url.path])
        XCTAssertEqual(status, 0, output)
        return url
    }

    func testWriteReadAndCheckWithE2fsck() throws {
        let image = try makeImage()
        let binary = Data((0..<(512 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31) })

        do {
            let volume = try Ext4Volume(path: image.path)
            let text = Data("привет ext4\n".utf8)
            try volume.writeFile("/hello.txt", data: text)
            try volume.mkdir("/layer")
            try volume.mkdir("/layer/sub")
            try volume.writeFile("/layer/sub/big.bin", data: binary)

            let entries = try volume.listDirectory("/layer/sub")
            XCTAssertEqual(entries.map(\.name), ["big.bin"])
            XCTAssertFalse(entries[0].isDirectory)

            let root = try volume.listDirectory("/")
            XCTAssertTrue(root.contains { $0.name == "hello.txt" && !$0.isDirectory })
            XCTAssertTrue(root.contains { $0.name == "layer" && $0.isDirectory })
            XCTAssertEqual(try volume.readFile("/hello.txt"), text)
            XCTAssertEqual(try volume.readFile("/layer/sub/big.bin"), binary)

            // Ошибки — типом, без фатала.
            XCTAssertThrowsError(try volume.readFile("/nope")) { error in
                XCTAssertEqual(error as? Ext4Error, .noEntry)
            }

            // Удаление файла и каталога.
            try volume.writeFile("/tmp.txt", data: Data("x".utf8))
            try volume.removeFile("/tmp.txt")
            XCTAssertThrowsError(try volume.readFile("/tmp.txt")) { error in
                XCTAssertEqual(error as? Ext4Error, .noEntry)
            }
            try volume.mkdir("/empty")
            try volume.removeDirectory("/empty")
            XCTAssertFalse(try volume.listDirectory("/").contains { $0.name == "empty" })

            try volume.unmount()
        }

        let (fsckStatus, fsckOut) = try run("e2fsck", ["-fn", image.path])
        XCTAssertEqual(fsckStatus, 0, fsckOut)

        let (catStatus, catOut) = try run("debugfs", ["-R", "cat /hello.txt", image.path])
        XCTAssertEqual(catStatus, 0, catOut)
        XCTAssertTrue(catOut.contains("привет ext4"), catOut)
    }

    func testReadExternallyCreatedImage() throws {
        let image = try makeImage(name: "external.ext4", megabytes: 64)
        // Готовим образ снаружи: вложенные каталоги и файл 4 МиБ.
        let big = Data((0..<(4 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        let bigURL = dir.appendingPathComponent("big.bin")
        try big.write(to: bigURL)
        let (s1, o1) = try run("debugfs", ["-w", "-R", "mkdir /nested", image.path])
        XCTAssertEqual(s1, 0, o1)
        let (s2, o2) = try run("debugfs", ["-w", "-R", "mkdir /nested/deeper", image.path])
        XCTAssertEqual(s2, 0, o2)
        let (s3, o3) = try run("debugfs", ["-w", "-R", "write \(bigURL.path) /nested/deeper/big.bin", image.path])
        XCTAssertEqual(s3, 0, o3)

        let volume = try Ext4Volume(path: image.path)
        let nested = try volume.listDirectory("/nested/deeper")
        XCTAssertEqual(nested.map(\.name), ["big.bin"])
        let read = try volume.readFile("/nested/deeper/big.bin")
        XCTAssertEqual(read.count, big.count)
        XCTAssertEqual(read, big)
        try volume.unmount()
    }

    /// Бенчмарк: 100 файлов по 1 МиБ в свежий образ. Запускается вручную:
    /// STEAD_EXT4_BENCH=1 swift test --filter Ext4VolumeTests/testBenchmark100MB
    func testBenchmark100MB() throws {
        guard ProcessInfo.processInfo.environment["STEAD_EXT4_BENCH"] == "1" else {
            throw XCTSkip("бенчмарк запускается с STEAD_EXT4_BENCH=1")
        }
        let image = try makeImage(name: "bench.ext4", megabytes: 256)
        let megabyte = Data(repeating: 0xAB, count: 1024 * 1024)
        let volume = try Ext4Volume(path: image.path)
        try volume.mkdir("/bench")

        let start = Date()
        for i in 0..<100 {
            try volume.writeFile(String(format: "/bench/file-%03d.bin", i), data: megabyte)
        }
        try volume.unmount()
        let elapsed = Date().timeIntervalSince(start)
        let mbps = 100.0 / elapsed
        print(String(format: "BENCH ext4 write 100 MiB: %.3f s, %.1f MiB/s", elapsed, mbps))
        XCTAssertEqual(try run("e2fsck", ["-fn", image.path]).0, 0)
    }
}
#endif
