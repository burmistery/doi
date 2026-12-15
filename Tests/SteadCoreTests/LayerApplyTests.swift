// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore
#if canImport(Darwin)
import Darwin
#else
import Glibc

@_silgen_name("getxattr")
private func steadGetxattr(
    _ path: UnsafePointer<CChar>,
    _ name: UnsafePointer<CChar>,
    _ value: UnsafeMutableRawPointer?,
    _ size: Int
) -> Int
#endif

/// Нативная распаковка OCI-слоёв на iPhone (`t_342761e7`): whiteouts, opaque,
/// права/mtime, симлинки/хардлинки, xattr, защита от выхода за корень и gzip.
/// Фикстуры строятся программно — реальный `tar` в тестах не нужен.
final class LayerApplyTests: XCTestCase {
    private var root: URL!
    private var parent: URL!

    override func setUpWithError() throws {
        parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-layer-\(UUID().uuidString)", isDirectory: true)
        root = parent.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let parent { try? FileManager.default.removeItem(at: parent) }
    }

    private func applier() -> LayerApplier {
        LayerApplier(root: root)
    }

    private func apply(_ tar: TarMaker) throws -> LayerApplyReport {
        try applier().apply(data: tar.finish())
    }

    /// lchown из тестового tar (uid 1000) на CI-раннере не под root не пройдёт —
    /// это единственное предупреждение, которое тесты допускают.
    private func assertNoWarnings(
        _ report: LayerApplyReport,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let unexpected = report.warnings.filter { warning in
            !(warning.kind == .ownershipNotApplied && geteuid() != 0)
        }
        XCTAssertTrue(unexpected.isEmpty, "\(report.warnings)", file: file, line: line)
    }

    private func read(_ relative: String) throws -> String {
        String(decoding: try Data(contentsOf: root.appendingPathComponent(relative)), as: UTF8.self)
    }

    private func exists(_ relative: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path)
    }

    private func permissions(_ relative: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(relative).path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private func modificationTime(_ relative: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(relative).path)
        return Int((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
    }

    // MARK: - Базовый слой и перекрытие

    func testBaseLayerCreatesTreeWithModesMtimeAndSymlinks() throws {
        let mtime = 1_700_000_000
        var layer = TarMaker()
        layer.add("etc/", type: 0x35, mode: 0o755, mtime: mtime)
        layer.add("etc/hostname", mode: 0o644, mtime: mtime, data: Array("box\n".utf8))
        layer.add("readme.txt", mode: 0o444, mtime: mtime, data: Array("read me".utf8))
        layer.add("bin/", type: 0x35, mode: 0o755, mtime: mtime)
        layer.add("bin/sh", type: 0x32, mode: 0o777, mtime: mtime, linkname: "/bin/busybox")

        let report = try apply(layer)

        assertNoWarnings(report)
        XCTAssertEqual(report.appliedEntries, 5)
        XCTAssertEqual(try read("etc/hostname"), "box\n")
        XCTAssertEqual(try read("readme.txt"), "read me")
        XCTAssertEqual(try permissions("etc/hostname"), 0o644)
        XCTAssertEqual(try permissions("readme.txt"), 0o444)
        XCTAssertEqual(try permissions("etc"), 0o755)
        XCTAssertEqual(try modificationTime("etc/hostname"), mtime)
        let link = try FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent("bin/sh").path)
        XCTAssertEqual(link, "/bin/busybox")
    }

    func testUpperLayerReplacesFileAndKeepsUnrelatedEntries() throws {
        var base = TarMaker()
        base.add("etc/", type: 0x35, mode: 0o755)
        base.add("etc/hostname", mode: 0o644, data: Array("old\n".utf8))
        base.add("etc/keep.conf", mode: 0o644, data: Array("keep\n".utf8))
        _ = try apply(base)

        var upper = TarMaker()
        upper.add("etc/hostname", mode: 0o600, data: Array("new\n".utf8))
        upper.add("etc/added.conf", mode: 0o640, data: Array("added\n".utf8))
        let report = try apply(upper)

        assertNoWarnings(report)
        XCTAssertEqual(try read("etc/hostname"), "new\n")
        XCTAssertEqual(try permissions("etc/hostname"), 0o600)
        XCTAssertEqual(try read("etc/keep.conf"), "keep\n")
        XCTAssertEqual(try read("etc/added.conf"), "added\n")
        XCTAssertEqual(try permissions("etc/added.conf"), 0o640)
    }

    // MARK: - Whiteouts и opaque

    func testWhiteoutRemovesFileAndSubtreeButNotOthers() throws {
        var base = TarMaker()
        base.add("a.txt", data: Array("a".utf8))
        base.add("dir/", type: 0x35, mode: 0o755)
        base.add("dir/b.txt", data: Array("b".utf8))
        base.add("dir/sub/", type: 0x35, mode: 0o755)
        base.add("dir/sub/c.txt", data: Array("c".utf8))
        base.add("keep.txt", data: Array("keep".utf8))
        _ = try apply(base)

        var upper = TarMaker()
        upper.add(".wh.a.txt", data: [])
        upper.add("dir/.wh.sub", data: [])
        let report = try apply(upper)

        assertNoWarnings(report)
        XCTAssertFalse(exists("a.txt"))
        XCTAssertFalse(exists("dir/sub"))
        XCTAssertTrue(exists("dir/b.txt"))
        XCTAssertEqual(try read("keep.txt"), "keep")
        XCTAssertEqual(report.removedEntries, 2)

        var third = TarMaker()
        third.add(".wh.dir", data: [])
        _ = try apply(third)
        XCTAssertFalse(exists("dir"))
        XCTAssertTrue(exists("keep.txt"))
    }

    func testOpaqueDirectoryClearsOldChildrenBeforeSameLayerEntries() throws {
        var base = TarMaker()
        base.add("app/", type: 0x35, mode: 0o755)
        base.add("app/old.txt", data: Array("old".utf8))
        base.add("app/sub/", type: 0x35, mode: 0o755)
        base.add("app/sub/deep.txt", data: Array("deep".utf8))
        base.add("other/", type: 0x35, mode: 0o755)
        base.add("other/old.txt", data: Array("other".utf8))
        _ = try apply(base)

        // Новый файл идёт в архиве ДО opaque-маркера: по правилам слоя старые
        // записи всё равно должны исчезнуть, а новая остаться.
        var upper = TarMaker()
        upper.add("app/new.txt", data: Array("new".utf8))
        upper.add("app/.wh..wh..opq", data: [])
        let report = try apply(upper)

        assertNoWarnings(report)
        XCTAssertFalse(exists("app/old.txt"))
        XCTAssertFalse(exists("app/sub"))
        XCTAssertEqual(try read("app/new.txt"), "new")
        XCTAssertEqual(try read("other/old.txt"), "other")
        XCTAssertEqual(report.removedEntries, 2)
    }

    // MARK: - Симлинки, хардлинки, безопасность путей

    func testSymlinkTargetsArePreservedAndTraversalStaysInsideRoot() throws {
        var layer = TarMaker()
        layer.add("target.txt", data: Array("target".utf8))
        layer.add("relative", type: 0x32, linkname: "target.txt")
        layer.add("absolute", type: 0x32, linkname: "/etc/passwd")
        layer.add("usr/", type: 0x35, mode: 0o755)
        layer.add("usr/lib/", type: 0x35, mode: 0o755)
        layer.add("lib", type: 0x32, linkname: "usr/lib")
        layer.add("lib/x.so", data: Array("elf".utf8))
        let report = try apply(layer)

        assertNoWarnings(report)
        let fm = FileManager.default
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: root.appendingPathComponent("relative").path), "target.txt")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: root.appendingPathComponent("absolute").path), "/etc/passwd")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: root.appendingPathComponent("lib").path), "usr/lib")
        XCTAssertEqual(try read("usr/lib/x.so"), "elf")
    }

    func testSymlinkEscapeIsSkippedWithWarning() throws {
        let outside = parent.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        var layer = TarMaker()
        layer.add("ok.txt", data: Array("ok".utf8))
        layer.add("escape", type: 0x32, linkname: "../../outside")
        layer.add("escape/pwn.txt", data: Array("bad".utf8))
        layer.add("escape2", type: 0x32, linkname: "../outside")
        layer.add("escape2/pwn2.txt", data: Array("bad".utf8))
        let report = try apply(layer)

        XCTAssertEqual(try read("ok.txt"), "ok")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("pwn.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("pwn2.txt").path))
        XCTAssertTrue(report.warnings.contains { $0.kind == .symlinkEscape && $0.path == "escape/pwn.txt" })
        XCTAssertTrue(report.warnings.contains { $0.kind == .symlinkEscape && $0.path == "escape2/pwn2.txt" })
    }

    func testDangerousPathsAreSkippedWithWarnings() throws {
        var layer = TarMaker()
        layer.add("ok.txt", data: Array("ok".utf8))
        layer.add("../evil.txt", data: Array("evil".utf8))
        layer.add("/abs/evil.txt", data: Array("evil".utf8))
        layer.add("dir/../../evil2.txt", data: Array("evil".utf8))
        let report = try apply(layer)

        XCTAssertEqual(try read("ok.txt"), "ok")
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.appendingPathComponent("evil.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent.appendingPathComponent("evil2.txt").path))
        XCTAssertFalse(exists("abs"))
        let unsafeWarnings = report.warnings.filter { $0.kind == .unsafePath }
        XCTAssertEqual(unsafeWarnings.count, 3)
        XCTAssertEqual(report.appliedEntries, 1)
    }

    func testHardlinkSharesInodeAndCanReferenceSameOrLowerLayer() throws {
        var base = TarMaker()
        base.add("a.txt", data: Array("hard".utf8))
        _ = try apply(base)

        var upper = TarMaker()
        upper.add("b.txt", type: 0x31, linkname: "a.txt")
        upper.add("lower-link.txt", type: 0x31, linkname: "a.txt")
        upper.add("missing.txt", type: 0x31, linkname: "nope.txt")
        upper.add("bad.txt", type: 0x31, linkname: "../outside")
        let report = try apply(upper)

        XCTAssertEqual(try read("b.txt"), "hard")
        XCTAssertEqual(try read("lower-link.txt"), "hard")
        let fm = FileManager.default
        let inodeA = (try fm.attributesOfItem(atPath: root.appendingPathComponent("a.txt").path)[.systemFileNumber] as? NSNumber)?.uint64Value
        let inodeB = (try fm.attributesOfItem(atPath: root.appendingPathComponent("b.txt").path)[.systemFileNumber] as? NSNumber)?.uint64Value
        XCTAssertNotNil(inodeA)
        XCTAssertEqual(inodeA, inodeB)
        let linkCount = (try fm.attributesOfItem(atPath: root.appendingPathComponent("a.txt").path)[.referenceCount] as? NSNumber)?.intValue
        XCTAssertEqual(linkCount, 3)
        XCTAssertFalse(exists("missing.txt"))
        XCTAssertFalse(exists("bad.txt"))
        XCTAssertTrue(report.warnings.contains { $0.kind == .missingHardlinkTarget && $0.path == "missing.txt" })
        XCTAssertTrue(report.warnings.contains { $0.path == "bad.txt" })
    }

    // MARK: - Xattr, pax, устройства

    func testPaxXattrAndPathOverridesAreApplied() throws {
        var layer = TarMaker()
        let capability = Data([0x01, 0x00, 0x00, 0x02, 0x00, 0x20, 0x00, 0x00])
        layer.add(
            "truncated-name",
            data: Array("cap".utf8),
            pax: [
                ("path", Data("deep/file.txt".utf8)),
                ("SCHILY.xattr.user.stead.test", Data("hello".utf8)),
                ("SCHILY.xattr.security.capability", capability),
                ("LIBARCHIVE.xattr.user.stead.b64", Data(Data("b64".utf8).base64EncodedString().utf8)),
            ]
        )
        let report = try apply(layer)

        XCTAssertEqual(try read("deep/file.txt"), "cap")
        XCTAssertFalse(exists("truncated-name"))
        XCTAssertEqual(xattrValue("deep/file.txt", "user.stead.test"), Data("hello".utf8))
        XCTAssertEqual(xattrValue("deep/file.txt", "user.stead.b64"), Data("b64".utf8))
        XCTAssertGreaterThanOrEqual(report.xattrsApplied, 2)
        // security.capability без CAP_SETFCAP ядро не даст записать — это не
        // должно ронять слой: либо применилось (root), либо предупреждение.
        let capabilityWarning = report.warnings.contains { $0.kind == .xattrFailed && $0.detail.contains("security.capability") }
        let capabilityApplied = xattrValue("deep/file.txt", "security.capability") == capability
        XCTAssertTrue(capabilityWarning || capabilityApplied, "\(report.warnings)")
    }

    func testPaxMtimeAndUidGidOverrideHeader() throws {
        var layer = TarMaker()
        let mtime = "1700000123.25"
        layer.add(
            "time.txt",
            mode: 0o644,
            data: Array("t".utf8),
            pax: [("mtime", Data(mtime.utf8)), ("uid", Data("0".utf8)), ("gid", Data("0".utf8))]
        )
        let report = try apply(layer)
        XCTAssertEqual(try read("time.txt"), "t")
        XCTAssertEqual(try modificationTime("time.txt"), 1_700_000_123)
        XCTAssertFalse(report.warnings.contains { $0.kind == .writeFailed })
    }

    func testDeviceFifoAndOtherEntriesAreIgnored() throws {
        var layer = TarMaker()
        layer.add("dev/null", type: 0x33, mode: 0o666)
        layer.add("dev/zero", type: 0x34, mode: 0o666)
        layer.add("fifo", type: 0x36, mode: 0o600)
        layer.add("ok.txt", data: Array("ok".utf8))
        let report = try apply(layer)

        XCTAssertEqual(try read("ok.txt"), "ok")
        XCTAssertFalse(exists("dev"))
        XCTAssertFalse(exists("fifo"))
        XCTAssertEqual(report.ignoredEntries, 3)
        XCTAssertEqual(report.warnings.filter { $0.kind == .unsupportedEntry }.count, 3)
    }

    // MARK: - gzip / DEFLATE

    func testStoredBlockGzipLayerIsAppliedByAutoDetection() throws {
        var layer = TarMaker()
        layer.add("etc/", type: 0x35, mode: 0o755)
        layer.add("etc/msg.txt", data: Array("hello gzip".utf8))
        let tar = Array(layer.finish())
        let gz = Data(gzipStored(tar))

        let report = try applier().apply(data: gz)
        assertNoWarnings(report)
        XCTAssertEqual(try read("etc/msg.txt"), "hello gzip")
    }

    func testFixedHuffmanGzipStreamDecodes() throws {
        // gzip -9 от "hello hello hello hello world\n" (fixed Huffman, BTYPE=1)
        let gz = Data(hex: "1f8b08000000000002ffcb48cdc9c957c8c020cbf38b7252b800e053338d1e000000")
        let decoded = try GzipDecoder.decompress(Array(gz))
        XCTAssertEqual(String(decoding: decoded, as: UTF8.self), "hello hello hello hello world\n")
    }

    func testDynamicHuffmanGzipStreamDecodes() throws {
        // gzip -9 с динамическим Huffman (BTYPE=2), 77 байт текста.
        let gz = Data(hex: "1f8b08000000000002ff258b81150040044257693539f61fe12ade53fc2049d0528519bcd491dd35b5b9bbbd25b951aa8f00b94e3e836e2da84d000000")
        let decoded = try GzipDecoder.decompress(Array(gz))
        XCTAssertEqual(String(decoding: decoded, as: UTF8.self), "bbbb bbbb aa ee dddddd bbbb fff aa fff fff cc aa bbbb cc aa cc ee bbbb ee fff")
    }

    func testZstdIsRejectedWithClearError() throws {
        let fake = Data([0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00, 0x00, 0x00])
        XCTAssertThrowsError(try applier().apply(data: fake)) { error in
            XCTAssertEqual(error as? LayerApplyError, .unsupportedCompression("zstd"))
        }
    }

    func testCorruptedTarThrowsMalformedArchive() throws {
        var layer = TarMaker()
        layer.add("a.txt", data: Array("a".utf8))
        var bytes = Array(layer.finish())
        bytes[0] = 0x58 // портим имя, контрольная сумма больше не сходится
        XCTAssertThrowsError(try applier().apply(data: Data(bytes))) { error in
            guard case .malformedArchive = error as? LayerApplyError else {
                return XCTFail("ожидалась malformedArchive, получено \(error)")
            }
        }
    }

    func testGnuLongNameIsSupported() throws {
        let longName = String(repeating: "a", count: 120) + "/file.txt"
        var layer = TarMaker()
        layer.addLongName(longName)
        layer.add("short", data: Array("long".utf8))
        let report = try apply(layer)
        assertNoWarnings(report)
        XCTAssertEqual(try read(longName), "long")
    }

    // MARK: - Helpers

    private func xattrValue(_ relative: String, _ name: String) -> Data? {
        let path = root.appendingPathComponent(relative).path
        #if canImport(Darwin)
        let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        let read = getxattr(path, name, &buffer, size, 0, XATTR_NOFOLLOW)
        guard read == size else { return nil }
        return Data(buffer)
        #else
        return path.withCString { cPath in
            name.withCString { cName in
                let size = steadGetxattr(cPath, cName, nil, 0)
                guard size > 0 else { return nil }
                var buffer = [UInt8](repeating: 0, count: size)
                let read = buffer.withUnsafeMutableBytes { raw in
                    steadGetxattr(cPath, cName, raw.baseAddress, size)
                }
                guard read == size else { return nil }
                return Data(buffer)
            }
        }
        #endif
    }

    private func gzipStored(_ data: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0x1F, 0x8B, 0x08, 0, 0, 0, 0, 0, 0, 0xFF]
        if data.isEmpty {
            out += [0x01, 0x00, 0x00, 0xFF, 0xFF]
        } else {
            var index = 0
            while index < data.count {
                let chunk = min(65535, data.count - index)
                let final = index + chunk == data.count ? 1 : 0
                out.append(UInt8(final))
                out.append(UInt8(chunk & 0xFF))
                out.append(UInt8((chunk >> 8) & 0xFF))
                let complement = ~UInt16(chunk)
                out.append(UInt8(complement & 0xFF))
                out.append(UInt8((complement >> 8) & 0xFF))
                out.append(contentsOf: data[index..<(index + chunk)])
                index += chunk
            }
        }
        let crc = testCRC32(data)
        out += [UInt8(crc & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 24) & 0xFF)]
        let size = UInt32(data.count)
        out += [UInt8(size & 0xFF), UInt8((size >> 8) & 0xFF), UInt8((size >> 16) & 0xFF), UInt8((size >> 24) & 0xFF)]
        return out
    }

    private func testCRC32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}

private extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        self.init(bytes)
    }
}

/// Сборщик синтетического tar: заголовки, PAX, GNU long name, нулевые блоки.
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

    mutating func addLongName(_ name: String) {
        var data = Array(name.utf8)
        data.append(0)
        appendHeader(name: "././@LongLink", type: 0x4C, mode: 0, uid: 0, gid: 0, mtime: 0, size: data.count, linkname: "")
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
