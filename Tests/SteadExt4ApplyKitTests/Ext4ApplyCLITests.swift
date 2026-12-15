// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
import SteadCore
@testable import SteadExt4ApplyKit

#if os(Linux)
/// Сквозные тесты `stead-ext4apply`: карта v1, OCI-расклад из двух gzip-слоёв,
/// ext4-образ через mkfs.ext4, прогон CLI, независимая проверка e2fsck/debugfs,
/// идемпотентность и режимы --verify/--list/--layer-index.
final class Ext4ApplyCLITests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-ext4apply-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    // MARK: - Вспомогательное

    private func runTool(_ path: String, _ args: [String], stdin: Data? = nil) throws -> (Int32, Data) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        let input = Pipe()
        p.standardOutput = out
        p.standardError = out
        p.standardInput = input
        try p.run()
        if let stdin {
            input.fileHandleForWriting.write(stdin)
        }
        try input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, data)
    }

    private func text(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
    }

    private func makeImage(name: String = "vdb.img", megabytes: Int = 64) throws -> URL {
        let url = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        try fh.truncate(atOffset: UInt64(megabytes) * 1024 * 1024)
        try fh.close()
        let (status, data) = try runTool("/usr/sbin/mkfs.ext4", ["-F", "-q", "-O", "^metadata_csum", url.path])
        XCTAssertEqual(status, 0, text(data))
        return url
    }

    private func gzip(_ data: Data) throws -> Data {
        for path in ["/usr/bin/gzip", "/usr/sbin/gzip", "/bin/gzip"] where FileManager.default.isExecutableFile(atPath: path) {
            let (status, out) = try runTool(path, ["-c"], stdin: data)
            XCTAssertEqual(status, 0)
            return out
        }
        throw XCTSkip("gzip не найден")
    }

    private func debugfs(_ command: String, image: URL) throws -> String {
        let (status, data) = try runTool("/usr/sbin/debugfs", ["-R", command, image.path])
        XCTAssertEqual(status, 0, "debugfs \(command): \(text(data))")
        return text(data)
    }

    private func fsck(_ image: URL) throws {
        let (status, data) = try runTool("/usr/sbin/e2fsck", ["-fn", image.path])
        XCTAssertEqual(status, 0, "e2fsck: \(text(data))")
    }

    /// Собирает OCI-расклад из слоёв (несжатый tar) и возвращает diff_id слоёв.
    private func writeOCI(
        root: URL,
        reference: String,
        tarLayers: [Data]
    ) throws -> [String] {
        let layout = ImageLayout(root: root)
        try layout.prepare()

        var diffIDs: [String] = []
        var layerDescriptors: [OCIDescriptor] = []
        for tar in tarLayers {
            let diffID = SHA256.digest(of: tar)
            diffIDs.append(diffID)
            let gz = try gzip(tar)
            let digest = try layout.storeBlob(gz)
            layerDescriptors.append(OCIDescriptor(
                mediaType: "application/vnd.oci.image.layer.v1.tar+gzip",
                digest: digest,
                size: Int64(gz.count)
            ))
        }

        let configObject: [String: Any] = [
            "schemaVersion": 2,
            "architecture": "arm64",
            "os": "linux",
            "rootfs": [
                "type": "layers",
                "diff_ids": diffIDs
            ]
        ]
        let configData = try JSONSerialization.data(withJSONObject: configObject, options: [.sortedKeys])
        let configDigest = try layout.storeBlob(configData)

        let manifestObject: [String: Any] = [
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "config": [
                "mediaType": "application/vnd.oci.image.config.v1+json",
                "digest": configDigest,
                "size": configData.count
            ],
            "layers": layerDescriptors.map { layer in
                [
                    "mediaType": layer.mediaType,
                    "digest": layer.digest,
                    "size": layer.size
                ] as [String: Any]
            }
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifestObject, options: [.sortedKeys])
        let manifestDigest = try layout.storeBlob(manifestData)

        try layout.addImage(OCIDescriptor(
            mediaType: "application/vnd.oci.image.manifest.v1+json",
            digest: manifestDigest,
            size: Int64(manifestData.count),
            platform: OCIPlatform(architecture: "arm64", os: "linux", variant: nil),
            annotations: [ImageLayout.referenceAnnotation: reference]
        ))
        return diffIDs
    }

    private func layer1Tar() -> Data {
        var tar = TarMaker()
        tar.add("etc/", type: 0x35, mode: 0o755)
        tar.add("etc/config", mode: 0o644, data: Array("old".utf8))
        tar.add("etc/keep", mode: 0o644, data: Array("keep".utf8))
        tar.add("etc/link", type: 0x32, mode: 0o777, linkname: "config")
        tar.add(
            "etc/cap",
            mode: 0o755,
            data: Array("cap".utf8),
            pax: [("SCHILY.xattr.user.foo", Data("bar".utf8))]
        )
        tar.add("opq/", type: 0x35, mode: 0o755)
        tar.add("opq/old.txt", mode: 0o644, data: Array("old".utf8))
        return tar.finish()
    }

    private func layer2Tar() -> Data {
        var tar = TarMaker()
        tar.add("etc/config", mode: 0o600, data: Array("new".utf8))
        tar.add("etc/.wh.keep", mode: 0o000)
        tar.add("opq/", type: 0x35, mode: 0o755)
        tar.add("opq/.wh..wh..opq", mode: 0o000)
        tar.add("opq/fresh.txt", mode: 0o644, data: Array("fresh".utf8))
        return tar.finish()
    }

    private func writeMap(_ content: String, name: String = "stead-snapshots.map") throws -> URL {
        let url = dir.appendingPathComponent(name)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Снимает шапку версии debugfs и хвостовые пробелы.
    private func debugfsValue(_ command: String, image: URL) throws -> String {
        let raw = try debugfs(command, image: image)
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !$0.hasPrefix("debugfs ") }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func mapV1(diffIDs: [String], reference: String) -> String {
        """
        # stead-snapshots map v1
        # chain_id\tsnapshot_id\tfs_path\tdiff_id\tlayer_index\tparent_chain_id\timage_ref
        c1\tsnap7\tsnapshots/7/fs\t\(diffIDs[0])\t0\t-\t\(reference)
        c2\tsnap8\tsnapshots/8/fs\t\(diffIDs[1])\t1\tc1\t\(reference)
        other\tsnap99\tsnapshots/99/fs\tsha256:\(String(repeating: "0", count: 64))\t0\t-\tdocker.io/library/other:latest
        """
    }

    private func cliBinary() throws -> URL {
        let fm = FileManager.default
        var candidates: [URL] = []
        let arg0 = URL(fileURLWithPath: CommandLine.arguments[0])
        var cursor = arg0.deletingLastPathComponent()
        for _ in 0..<4 {
            candidates.append(cursor.appendingPathComponent("stead-ext4apply"))
            cursor = cursor.deletingLastPathComponent()
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        candidates.append(repoRoot.appendingPathComponent(".build/debug/stead-ext4apply"))
        candidates.append(repoRoot.appendingPathComponent(".build/x86_64-unknown-linux-gnu/debug/stead-ext4apply"))
        for candidate in candidates where fm.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        throw XCTSkip("бинарник stead-ext4apply не найден (проверьте swift build --product stead-ext4apply)")
    }

    private func runCLI(_ args: [String]) throws -> (Int32, String) {
        let binary = try cliBinary()
        let (status, data) = try runTool(binary.path, args)
        return (status, text(data))
    }

    // MARK: - Карта

    func testSnapshotMapParseAndFilter() throws {
        let diffIDs = [String(repeating: "a", count: 64), String(repeating: "b", count: 64)]
        let map = try SnapshotMap.parse(mapV1(
            diffIDs: diffIDs.map { "sha256:\($0)" },
            reference: "docker.io/library/it-tools:latest"
        ))
        XCTAssertEqual(map.rows.count, 3)

        // Каноническая форма ссылки: без реестра и тега latest.
        let rows = map.rows(forReference: "it-tools:latest")
        XCTAssertEqual(rows.map(\.layerIndex), [0, 1])
        XCTAssertEqual(rows.map(\.snapshotID), ["snap7", "snap8"])
        XCTAssertEqual(rows.map(\.fsPath), ["snapshots/7/fs", "snapshots/8/fs"])
        XCTAssertEqual(rows.map(\.diffID), diffIDs.map { "sha256:\($0)" })
        XCTAssertNil(rows[0].parentChainID)
        XCTAssertEqual(rows[1].parentChainID, "c1")
        XCTAssertEqual(rows[0].imageRef, "docker.io/library/it-tools:latest")

        XCTAssertTrue(map.rows(forReference: "nope:1").isEmpty)
    }

    func testSnapshotMapRejectsBadInput() {
        XCTAssertThrowsError(try SnapshotMap.parse("# stead-snapshots map v2\n")) { error in
            guard case SnapshotMapError.unsupportedVersion = error else {
                return XCTFail("ожидалась unsupportedVersion: \(error)")
            }
        }

        XCTAssertThrowsError(try SnapshotMap.parse("c1\ts1\tp\td\t0\t-\tref\n")) { error in
            guard case SnapshotMapError.unsupportedVersion = error else {
                return XCTFail("ожидалась unsupportedVersion: \(error)")
            }
        }

        let short = "# stead-snapshots map v1\nc1\ts1\tp\n"
        XCTAssertThrowsError(try SnapshotMap.parse(short)) { error in
            guard case SnapshotMapError.badRow(let line, _) = error, line == 2 else {
                return XCTFail("ожидалась badRow(2): \(error)")
            }
        }

        let badIndex = "# stead-snapshots map v1\nc1\ts1\tp\td\tx\t-\tref\n"
        XCTAssertThrowsError(try SnapshotMap.parse(badIndex)) { error in
            guard case SnapshotMapError.badRow = error else {
                return XCTFail("ожидалась badRow: \(error)")
            }
        }

        let duplicate = """
        # stead-snapshots map v1
        c1\ts1\tp1\td1\t0\t-\ttestimg:latest
        c2\ts2\tp2\td2\t0\tc1\tdocker.io/library/testimg:latest
        """
        XCTAssertThrowsError(try SnapshotMap.parse(duplicate)) { error in
            guard case SnapshotMapError.duplicateLayer(_, let index) = error, index == 0 else {
                return XCTFail("ожидалась duplicateLayer(0): \(error)")
            }
        }
    }

    // MARK: - Проверка ext4-образа

    func testImageCheckRejectsMetadataCsum() throws {
        let withCsum = dir.appendingPathComponent("with-csum.img")
        FileManager.default.createFile(atPath: withCsum.path, contents: nil)
        let fh = try FileHandle(forWritingTo: withCsum)
        try fh.truncate(atOffset: 16 * 1024 * 1024)
        try fh.close()
        let (status, data) = try runTool("/usr/sbin/mkfs.ext4", ["-F", "-q", withCsum.path])
        XCTAssertEqual(status, 0, text(data))

        XCTAssertThrowsError(try Ext4ImageCheck.validate(path: withCsum.path)) { error in
            guard case Ext4ImageCheckError.metadataChecksum = error else {
                return XCTFail("ожидалась metadataChecksum: \(error)")
            }
        }

        let good = try makeImage(name: "good.img", megabytes: 16)
        XCTAssertNoThrow(try Ext4ImageCheck.validate(path: good.path))

        let garbage = dir.appendingPathComponent("garbage.img")
        try Data(repeating: 0xAB, count: 4096).write(to: garbage)
        XCTAssertThrowsError(try Ext4ImageCheck.validate(path: garbage.path)) { error in
            guard case Ext4ImageCheckError.notExt4 = error else {
                return XCTFail("ожидалась notExt4: \(error)")
            }
        }
    }

    // MARK: - Сквозной прогон CLI

    func testApplyTwoLayersEndToEnd() throws {
        let image = try makeImage()
        let oci = dir.appendingPathComponent("oci")
        let diffIDs = try writeOCI(
            root: oci,
            reference: "docker.io/library/testimg:latest",
            tarLayers: [layer1Tar(), layer2Tar()]
        )
        let mapURL = try writeMap(mapV1(diffIDs: diffIDs, reference: "testimg:latest"))

        // --list ничего не пишет и показывает план по обеим строкам.
        let (listCode, listOut) = try runCLI([
            "--image", image.path, "--map", mapURL.path, "--oci", oci.path,
            "--ref", "testimg:latest", "--list"
        ])
        XCTAssertEqual(listCode, 0, listOut)
        XCTAssertTrue(listOut.contains("слой 0: snapshot=snap7"), listOut)
        XCTAssertTrue(listOut.contains("слой 1: snapshot=snap8"), listOut)
        XCTAssertFalse(listOut.contains("snap99"), listOut)
        XCTAssertFalse(listOut.contains("записан"), listOut)

        // --verify до записи: код 4, образ не меняется.
        let beforeVerify = try Data(contentsOf: image)
        let (verifyFreshCode, verifyFreshOut) = try runCLI([
            "--image", image.path, "--map", mapURL.path, "--oci", oci.path,
            "--ref", "testimg:latest", "--verify"
        ])
        XCTAssertEqual(verifyFreshCode, 4, verifyFreshOut)
        XCTAssertTrue(verifyFreshOut.contains("НЕ ЗАПИСАН: слой 0"), verifyFreshOut)
        XCTAssertTrue(verifyFreshOut.contains("НЕ ЗАПИСАН: слой 1"), verifyFreshOut)
        XCTAssertEqual(try Data(contentsOf: image), beforeVerify, "--verify не должен менять образ")

        // Первый прогон: записывает оба слоя.
        let (code, out) = try runCLI([
            "--image", image.path, "--map", mapURL.path, "--oci", oci.path,
            "--ref", "testimg:latest"
        ])
        XCTAssertEqual(code, 0, out)
        XCTAssertTrue(out.contains("записан: слой 0 snapshots/7/fs"), out)
        XCTAssertTrue(out.contains("записан: слой 1 snapshots/8/fs"), out)
        XCTAssertTrue(out.contains("итого: записано 2, пропущено 0"), out)

        try fsck(image)

        // Слой 0: файлы, симлинк, xattr.
        let ls0 = try debugfs("ls -l /snapshots/7/fs/etc", image: image)
        XCTAssertTrue(ls0.contains("config"), ls0)
        XCTAssertTrue(ls0.contains("keep"), ls0)
        XCTAssertTrue(ls0.contains("link"), ls0)
        XCTAssertEqual(try debugfsValue("cat /snapshots/7/fs/etc/config", image: image), "old")
        let statLink = try debugfs("stat /snapshots/7/fs/etc/link", image: image)
        XCTAssertTrue(statLink.contains("config"), statLink)
        XCTAssertTrue(try debugfsValue("ea_get /snapshots/7/fs/etc/cap user.foo", image: image).contains("bar"))

        // Слой 1: перезаписанный файл с правами 0600, whiteout-устройство 0:0, opaque-xattr.
        let statConfig = try debugfs("stat /snapshots/8/fs/etc/config", image: image)
        XCTAssertTrue(statConfig.contains("Mode:  0600"), statConfig)
        XCTAssertEqual(try debugfsValue("cat /snapshots/8/fs/etc/config", image: image), "new")

        let statWhiteout = try debugfs("stat /snapshots/8/fs/etc/keep", image: image)
        XCTAssertTrue(statWhiteout.contains("character special"), statWhiteout)
        XCTAssertTrue(statWhiteout.contains("00:00"), statWhiteout)

        let eaOpaque = try debugfsValue("ea_get /snapshots/8/fs/opq trusted.overlay.opaque", image: image)
        XCTAssertTrue(eaOpaque.contains("y"), eaOpaque)
        XCTAssertTrue(try debugfs("ls -l /snapshots/8/fs/opq", image: image).contains("fresh.txt"))

        try fsck(image)

        // --verify после записи: код 0, оба слоя OK.
        let (verifyCode, verifyOut) = try runCLI([
            "--image", image.path, "--map", mapURL.path, "--oci", oci.path,
            "--ref", "testimg:latest", "--verify"
        ])
        XCTAssertEqual(verifyCode, 0, verifyOut)
        XCTAssertTrue(verifyOut.contains("OK: слой 0 уже записан"), verifyOut)
        XCTAssertTrue(verifyOut.contains("OK: слой 1 уже записан"), verifyOut)

        // Повторный запуск: оба слоя пропущены, образ байт-в-байт не изменился.
        let afterFirst = try Data(contentsOf: image)
        let (secondCode, secondOut) = try runCLI([
            "--image", image.path, "--map", mapURL.path, "--oci", oci.path,
            "--ref", "testimg:latest"
        ])
        XCTAssertEqual(secondCode, 0, secondOut)
        XCTAssertTrue(secondOut.contains("пропуск: слой 0 уже записан"), secondOut)
        XCTAssertTrue(secondOut.contains("пропуск: слой 1 уже записан"), secondOut)
        XCTAssertTrue(secondOut.contains("итого: записано 0, пропущено 2"), secondOut)
        XCTAssertEqual(try Data(contentsOf: image), afterFirst, "повторный запуск не должен писать в образ")
        try fsck(image)
    }

    func testLayerIndexAppliesOnlySelectedLayer() throws {
        let image = try makeImage()
        let oci = dir.appendingPathComponent("oci")
        let diffIDs = try writeOCI(
            root: oci,
            reference: "docker.io/library/testimg:latest",
            tarLayers: [layer1Tar(), layer2Tar()]
        )
        let mapURL = try writeMap(mapV1(diffIDs: diffIDs, reference: "testimg:latest"))

        let (code, out) = try runCLI([
            "--image", image.path, "--map", mapURL.path, "--oci", oci.path,
            "--ref", "testimg:latest", "--layer-index", "1"
        ])
        XCTAssertEqual(code, 0, out)
        XCTAssertTrue(out.contains("записан: слой 1 snapshots/8/fs"), out)
        XCTAssertFalse(out.contains("слой 0"), out)
        XCTAssertTrue(try debugfs("ls /snapshots/7", image: image).contains("File not found"))
        XCTAssertTrue(try debugfs("stat /snapshots/8/fs/etc/config", image: image).contains("Mode:  0600"))
        try fsck(image)
    }

    func testErrorsGiveClearMessagesAndExitCodes() throws {
        let image = try makeImage()
        let oci = dir.appendingPathComponent("oci")
        let diffIDs = try writeOCI(
            root: oci,
            reference: "docker.io/library/testimg:latest",
            tarLayers: [layer1Tar(), layer2Tar()]
        )
        let mapURL = try writeMap(mapV1(diffIDs: diffIDs, reference: "testimg:latest"))

        // Нет образа в OCI (строка карты есть, а в раскладе образа нет).
        let noImageMap = try writeMap("""
        # stead-snapshots map v1
        c1\tsnap7\tsnapshots/7/fs\t\(diffIDs[0])\t0\t-\tmissing:1
        """, name: "no-image.map")
        let (noImageCode, noImageOut) = try runCLI([
            "--image", image.path, "--map", noImageMap.path, "--oci", oci.path,
            "--ref", "missing:1"
        ])
        XCTAssertEqual(noImageCode, 2, noImageOut)
        XCTAssertTrue(noImageOut.contains("не найден в OCI-раскладе"), noImageOut)

        // Нет флага --oci.
        let (usageCode, usageOut) = try runCLI([
            "--image", image.path, "--map", mapURL.path, "--ref", "testimg:latest"
        ])
        XCTAssertEqual(usageCode, 1, usageOut)
        XCTAssertTrue(usageOut.contains("--oci"), usageOut)

        // Слой вне диапазона манифеста.
        let badMap = try writeMap("""
        # stead-snapshots map v1
        c1\tsnap7\tsnapshots/7/fs\t\(diffIDs[0])\t5\t-\ttestimg:latest
        """, name: "bad-range.map")
        let (rangeCode, rangeOut) = try runCLI([
            "--image", image.path, "--map", badMap.path, "--oci", oci.path,
            "--ref", "testimg:latest"
        ])
        XCTAssertEqual(rangeCode, 2, rangeOut)
        XCTAssertTrue(rangeOut.contains("только 2 слоёв"), rangeOut)

        // Чужой diff_id в карте.
        let badDiffMap = try writeMap("""
        # stead-snapshots map v1
        c1\tsnap7\tsnapshots/7/fs\tsha256:\(String(repeating: "f", count: 64))\t0\t-\ttestimg:latest
        """, name: "bad-diff.map")
        let (diffCode, diffOut) = try runCLI([
            "--image", image.path, "--map", badDiffMap.path, "--oci", oci.path,
            "--ref", "testimg:latest"
        ])
        XCTAssertEqual(diffCode, 2, diffOut)
        XCTAssertTrue(diffOut.contains("diff_id слоя 0 не совпадает"), diffOut)

        // Образ с metadata_csum: понятная ошибка, код 3.
        let csumImage = dir.appendingPathComponent("csum.img")
        FileManager.default.createFile(atPath: csumImage.path, contents: nil)
        let fh = try FileHandle(forWritingTo: csumImage)
        try fh.truncate(atOffset: 16 * 1024 * 1024)
        try fh.close()
        let (mkfsStatus, mkfsOut) = try runTool("/usr/sbin/mkfs.ext4", ["-F", "-q", csumImage.path])
        XCTAssertEqual(mkfsStatus, 0, text(mkfsOut))

        let (csumCode, csumOut) = try runCLI([
            "--image", csumImage.path, "--map", mapURL.path, "--oci", oci.path,
            "--ref", "testimg:latest"
        ])
        XCTAssertEqual(csumCode, 3, csumOut)
        XCTAssertTrue(csumOut.contains("metadata_csum"), csumOut)
        XCTAssertTrue(csumOut.contains("^metadata_csum"), csumOut)

        // Несуществующий образ.
        let (missingCode, missingOut) = try runCLI([
            "--image", dir.appendingPathComponent("nope.img").path, "--map", mapURL.path,
            "--oci", oci.path, "--ref", "testimg:latest"
        ])
        XCTAssertEqual(missingCode, 3, missingOut)
        XCTAssertTrue(missingOut.contains("не удалось прочитать образ"), missingOut)
    }

    func testHelpAndDirectRun() throws {
        let binary = try cliBinary()
        let (status, data) = try runTool(binary.path, ["--help"])
        XCTAssertEqual(status, 0)
        XCTAssertTrue(text(data).contains("stead-ext4apply --image"))

        // Прямой вызов библиотеки (как в приложении): те же коды.
        var out: [String] = []
        var err: [String] = []
        let code = Ext4ApplyCLI.run(arguments: ["--ref", "x:1"], stdout: { out.append($0) }, stderr: { err.append($0) })
        XCTAssertEqual(code, Ext4ApplyCLI.exitUsage)
        XCTAssertTrue(err.joined(separator: "\n").contains("--map"))
        XCTAssertTrue(out.isEmpty)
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
            let body = Array(key.utf8) + [0x3D] + Array(value) + [0x0A]
            var total = body.count + 2
            while true {
                let digits = String(total).utf8.count
                let computed = digits + 1 + body.count
                if computed == total { break }
                total = computed
            }
            payload += Array(String(total).utf8) + [0x20] + body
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
