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
        let chain0 = "sha256:" + SHA256.hex(Data("layer 0 tar".utf8))
        let chain1 = "sha256:" + SHA256.hex(Data("\(chain0) layer 1 diff".utf8))
        let diff0 = "sha256:" + SHA256.hex(Data("layer 0 diff".utf8))
        let diff1 = "sha256:" + SHA256.hex(Data("layer 1 diff".utf8))
        let text = """
        # stead-snapshots map v1
        # chain_id\tsnapshot_id\tfs_path\tdiff_id\tlayer_index\tparent_chain_id\timage_ref
        \(chain0)\t7\tio.containerd.snapshotter.v1.overlayfs/snapshots/7/fs\t\(diff0)\t0\t-\tdocker.io/library/a:latest
        \(chain1)\t8\tio.containerd.snapshotter.v1.overlayfs/snapshots/8/fs\t\(diff1)\t1\t\(chain0)\tdocker.io/library/a:latest
        """
        let rows = try SnapshotMap.parse(Data(text.utf8))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].snapshotID, "7")
        XCTAssertNil(rows[0].parentChainID)
        XCTAssertEqual(rows[1].parentChainID, chain0)
        XCTAssertEqual(SnapshotMap.rows(forImage: "docker.io/library/a:latest", in: rows).count, 2)
        XCTAssertThrowsError(try SnapshotMap.parse(Data("a\tb\n".utf8)))
    }

    private func makeDockerArchive(
        name: String,
        tag: String,
        layers: [[(name: String, type: String, mode: Int, data: Data, link: String)]]
    ) throws -> (url: URL, oci: OCIArchive) {
        let tars = layers.map { makeTar($0) }
        let diffIDs = tars.map { "sha256:" + SHA256.hex($0) }
        let diffList = diffIDs.map { "\"\($0)\"" }.joined(separator: ",")
        let config = Data("""
        {"architecture":"arm64","os":"linux","rootfs":{"type":"layers","diff_ids":[\(diffList)]}}
        """.utf8)
        let paths = (0..<tars.count).map { "layer\($0).tar" }
        let layerList = paths.map { "\"\($0)\"" }.joined(separator: ",")
        let manifest = Data("""
        [{"Config":"config.json","RepoTags":["\(tag)"],"Layers":[\(layerList)]}]
        """.utf8)
        var entries: [(name: String, type: String, mode: Int, data: Data, link: String)] = [
            (name: "manifest.json", type: "0", mode: 0o644, data: manifest, link: ""),
            (name: "config.json", type: "0", mode: 0o644, data: config, link: "")
        ]
        for (index, tar) in tars.enumerated() {
            entries.append((name: paths[index], type: "0", mode: 0o644, data: tar, link: ""))
        }
        let url = dir.appendingPathComponent(name)
        try makeTar(entries).write(to: url)
        return (url, try OCIArchive.load(url: url))
    }

    func testLayoutAndApplyWritesLayersIntoExt4Snapshots() throws {
        let (archive, oci) = try makeDockerArchive(
            name: "three-layers.tar",
            tag: "stead-test:latest",
            layers: [
                [
                    (name: "app/", type: "5", mode: 0o755, data: Data(), link: ""),
                    (name: "app/keep.txt", type: "0", mode: 0o644, data: Data("keep-base\n".utf8), link: ""),
                    (name: "app/old.txt", type: "0", mode: 0o644, data: Data("old\n".utf8), link: "")
                ],
                [
                    (name: "app/keep.txt", type: "0", mode: 0o644, data: Data("keep-middle\n".utf8), link: ""),
                    (name: "app/mid.txt", type: "0", mode: 0o644, data: Data("mid-layer\n".utf8), link: "")
                ],
                [
                    (name: "app/new.txt", type: "0", mode: 0o644, data: Data("new-top\n".utf8), link: ""),
                    (name: "app/.wh.old.txt", type: "0", mode: 0o644, data: Data(), link: ""),
                    (name: "etc/", type: "5", mode: 0o755, data: Data(), link: ""),
                    (name: "etc/stead-top.txt", type: "0", mode: 0o644, data: Data("top-layer\n".utf8), link: "")
                ]
            ]
        )
        let image = try makeImage()
        let changed = try TestImageInstaller.ensureLayout(imagesDisk: image, archive: archive)
        XCTAssertTrue(changed)
        XCTAssertFalse(try TestImageInstaller.ensureLayout(imagesDisk: image, archive: archive))
        XCTAssertTrue(TestImageInstaller.needsInstall(imagesDisk: image, archive: archive))
        XCTAssertTrue(TestImageInstaller.hasIncompleteInstall(imagesDisk: image))

        XCTAssertEqual(oci.reference, "docker.io/library/stead-test:latest")
        XCTAssertEqual(oci.layers.count, 3)

        // Гость после импорта оставил в корне диска карту с путями fs снапшотов.
        let volume = try Ext4Volume(path: image.path)
        let chains = oci.chainIDs
        let map = """
        # stead-snapshots map v1
        \(chains[0])\t1\tio.containerd.snapshotter.v1.overlayfs/snapshots/1/fs\t\(oci.layers[0].diffID)\t0\t-\t\(oci.reference)
        \(chains[1])\t2\tio.containerd.snapshotter.v1.overlayfs/snapshots/2/fs\t\(oci.layers[1].diffID)\t1\t\(chains[0])\t\(oci.reference)
        \(chains[2])\t3\tio.containerd.snapshotter.v1.overlayfs/snapshots/3/fs\t\(oci.layers[2].diffID)\t2\t\(chains[1])\t\(oci.reference)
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

    func testTamperedLayerBlobIsRejected() throws {
        let (archive, original) = try makeDockerArchive(
            name: "tamper.tar",
            tag: "tamper:1",
            layers: [[
                (name: "etc/", type: "5", mode: 0o755, data: Data(), link: ""),
                (name: "etc/hello.txt", type: "0", mode: 0o644, data: Data("hello\n".utf8), link: "")
            ]]
        )
        let layerPrefix = [UInt8](original.layers[0].data.prefix(32))
        var tarData = try Data(contentsOf: archive)
        XCTAssertNotNil(tarData.range(of: Data(layerPrefix)), "блоб слоя не найден в архиве")
        guard let range = tarData.range(of: Data(layerPrefix)) else { return }
        tarData[range.lowerBound + 16] ^= 0xff
        let broken = dir.appendingPathComponent("broken-oci.tar")
        try tarData.write(to: broken)
        XCTAssertThrowsError(try OCIArchive.load(url: broken)) { error in
            guard case OCIArchive.Error.digestMismatch = error else {
                return XCTFail("ожидалась ошибка sha256, получено \(error)")
            }
        }
    }

    func testDockerSaveArchiveIsNormalizedAndApplied() throws {
        // Собираем обычный docker-архив (как `docker save`/skopeo):
        // manifest.json + config + layer.tar; слой доступен и через symlink.
        let layerTar = makeTar([
            (name: "etc/", type: "5", mode: 0o755, data: Data(), link: ""),
            (name: "etc/hello.txt", type: "0", mode: 0o644, data: Data("hello docker\n".utf8), link: "")
        ])
        let diffID = "sha256:" + SHA256.hex(layerTar)
        let config = Data("""
        {"architecture":"arm64","os":"linux","rootfs":{"type":"layers","diff_ids":["\(diffID)"]}}
        """.utf8)
        let manifest = Data("""
        [{"Config":"config.json","RepoTags":["alpine:3.20"],"Layers":["layer/layer.tar"]}]
        """.utf8)
        let outer = makeTar([
            (name: "manifest.json", type: "0", mode: 0o644, data: manifest, link: ""),
            (name: "config.json", type: "0", mode: 0o644, data: config, link: ""),
            (name: "blob.tar", type: "0", mode: 0o644, data: layerTar, link: ""),
            (name: "layer/layer.tar", type: "2", mode: 0o777, data: Data(), link: "../blob.tar")
        ])
        let archive = dir.appendingPathComponent("alpine-docker.tar")
        try outer.write(to: archive)

        let oci = try OCIArchive.load(url: archive)
        XCTAssertEqual(oci.reference, "docker.io/library/alpine:3.20")
        XCTAssertEqual(oci.layers.count, 1)
        XCTAssertEqual(oci.layers[0].diffID, diffID)
        XCTAssertNotNil(oci.files["index.json"])
        let indexText = String(decoding: oci.files["index.json"] ?? Data(), as: UTF8.self)
        XCTAssertTrue(indexText.contains("\"org.opencontainers.image.ref.name\":\"docker.io/library/alpine:3.20\""),
                      "гость разбирает index.json шелл-разбором: слэши не должны быть \\/")
        XCTAssertNotNil(oci.files["oci-layout"])
        XCTAssertNotNil(oci.files["blobs/sha256/\(oci.layers[0].digest.dropFirst("sha256:".count))"])

        let image = try makeImage()
        let changed = try TestImageInstaller.ensureLayout(imagesDisk: image, archive: archive)
        XCTAssertTrue(changed)
        let volume = try Ext4Volume(path: image.path)
        let chain = oci.chainIDs[0]
        let map = """
        # stead-snapshots map v1
        \(chain)\t1\tio.containerd.snapshotter.v1.overlayfs/snapshots/1/fs\t\(diffID)\t0\t-\t\(oci.reference)
        """
        try volume.writeFile(TestImageInstaller.mapPath, data: Data(map.utf8))
        try volume.unmount()

        let applied = try TestImageInstaller.apply(imagesDisk: image, archive: archive)
        XCTAssertEqual(applied, 1)
        let check = try Ext4Volume(path: image.path, readOnly: true)
        defer { try? check.unmount() }
        XCTAssertEqual(
            try check.readFile("/io.containerd.snapshotter.v1.overlayfs/snapshots/1/fs/etc/hello.txt"),
            Data("hello docker\n".utf8)
        )

        // Подмена содержимого слоя ломает diff_id из конфига.
        let broken = dir.appendingPathComponent("broken-docker.tar")
        let brokenLayer = Data(String(decoding: layerTar, as: UTF8.self).replacingOccurrences(of: "hello docker", with: "hello hacked").utf8)
        let brokenOuter = makeTar([
            (name: "manifest.json", type: "0", mode: 0o644, data: manifest, link: ""),
            (name: "config.json", type: "0", mode: 0o644, data: config, link: ""),
            (name: "blob.tar", type: "0", mode: 0o644, data: brokenLayer, link: ""),
            (name: "layer/layer.tar", type: "2", mode: 0o777, data: Data(), link: "../blob.tar")
        ])
        try brokenOuter.write(to: broken)
        XCTAssertThrowsError(try OCIArchive.load(url: broken)) { error in
            guard case OCIArchive.Error.digestMismatch = error else {
                return XCTFail("ожидалась ошибка sha256, получено \(error)")
            }
        }
    }

    func testOtherArchiveReplacesLayoutAndMarker() throws {
        // Первый образ: обычный docker-архив с одним слоем.
        let layerA = makeTar([
            (name: "etc/", type: "5", mode: 0o755, data: Data(), link: ""),
            (name: "etc/one.txt", type: "0", mode: 0o644, data: Data("one\n".utf8), link: "")
        ])
        let diffA = "sha256:" + SHA256.hex(layerA)
        let configA = Data("""
        {"architecture":"arm64","os":"linux","rootfs":{"type":"layers","diff_ids":["\(diffA)"]}}
        """.utf8)
        let manifestA = Data("""
        [{"Config":"config.json","RepoTags":["one:latest"],"Layers":["layer.tar"]}]
        """.utf8)
        let archiveA = dir.appendingPathComponent("one.tar")
        try makeTar([
            (name: "manifest.json", type: "0", mode: 0o644, data: manifestA, link: ""),
            (name: "config.json", type: "0", mode: 0o644, data: configA, link: ""),
            (name: "layer.tar", type: "0", mode: 0o644, data: layerA, link: "")
        ]).write(to: archiveA)
        let ociA = try OCIArchive.load(url: archiveA)

        let image = try makeImage()
        XCTAssertTrue(try TestImageInstaller.ensureLayout(imagesDisk: image, archive: archiveA))
        let volume = try Ext4Volume(path: image.path)
        let refA = ociA.reference
        let mapA = """
        # stead-snapshots map v1
        \(ociA.chainIDs[0])\t1\tio.containerd.snapshotter.v1.overlayfs/snapshots/1/fs\t\(diffA)\t0\t-\t\(refA)
        """
        try volume.writeFile(TestImageInstaller.mapPath, data: Data(mapA.utf8))
        try volume.unmount()
        XCTAssertEqual(try TestImageInstaller.apply(imagesDisk: image, archive: archiveA), 1)
        XCTAssertFalse(TestImageInstaller.needsInstall(imagesDisk: image, archive: archiveA))

        // Второй архив под другим именем и с другим содержимым слоя.
        let layerB = makeTar([
            (name: "etc/", type: "5", mode: 0o755, data: Data(), link: ""),
            (name: "etc/two.txt", type: "0", mode: 0o644, data: Data("two\n".utf8), link: "")
        ])
        let diffB = "sha256:" + SHA256.hex(layerB)
        let configB = Data("""
        {"architecture":"arm64","os":"linux","rootfs":{"type":"layers","diff_ids":["\(diffB)"]}}
        """.utf8)
        let manifestB = Data("""
        [{"Config":"config.json","RepoTags":["example/two:1"],"Layers":["layer.tar"]}]
        """.utf8)
        let archiveB = dir.appendingPathComponent("two.tar")
        try makeTar([
            (name: "manifest.json", type: "0", mode: 0o644, data: manifestB, link: ""),
            (name: "config.json", type: "0", mode: 0o644, data: configB, link: ""),
            (name: "layer.tar", type: "0", mode: 0o644, data: layerB, link: "")
        ]).write(to: archiveB)
        let ociB = try OCIArchive.load(url: archiveB)

        XCTAssertTrue(try TestImageInstaller.ensureLayout(imagesDisk: image, archive: archiveB),
                      "расклад от другого архива должен перезаписываться")
        XCTAssertTrue(TestImageInstaller.needsInstall(imagesDisk: image, archive: archiveB),
                      "смена архива снимает старый маркер готовности")
        XCTAssertTrue(TestImageInstaller.hasIncompleteInstall(imagesDisk: image))

        // Гость заново зарегистрировал новый образ и принёс новую карту.
        let mapB = """
        # stead-snapshots map v1
        \(ociB.chainIDs[0])\t1\tio.containerd.snapshotter.v1.overlayfs/snapshots/1/fs\t\(diffB)\t0\t-\t\(ociB.reference)
        """
        let writer = try Ext4Volume(path: image.path)
        try writer.writeFile(TestImageInstaller.mapPath, data: Data(mapB.utf8))
        // Даже если на диске остался маркер от старого образа, apply обязан
        // распаковать новый слой, а не поверить маркеру.
        try writer.writeFile(TestImageInstaller.readyPath, data: Data("image=\(refA)\nlayers=1\n".utf8))
        let oldBlob = ociA.layers[0].digest.dropFirst("sha256:".count)
        try writer.unmount()
        XCTAssertEqual(try TestImageInstaller.apply(imagesDisk: image, archive: archiveB), 1)
        XCTAssertFalse(TestImageInstaller.needsInstall(imagesDisk: image, archive: archiveB))

        let check = try Ext4Volume(path: image.path, readOnly: true)
        defer { try? check.unmount() }
        XCTAssertFalse(check.exists("/steady-oci/blobs/sha256/\(oldBlob)"),
                       "старые блобы расклада должны быть удалены")
        XCTAssertEqual(
            try check.readFile("/io.containerd.snapshotter.v1.overlayfs/snapshots/1/fs/etc/two.txt"),
            Data("two\n".utf8)
        )
        XCTAssertFalse(check.exists("/io.containerd.snapshotter.v1.overlayfs/snapshots/1/fs/etc/one.txt"))
        let marker = String(decoding: try check.readFile(TestImageInstaller.readyPath), as: UTF8.self)
        XCTAssertTrue(marker.contains("image=\(ociB.reference)"))
        let index = String(decoding: try check.readFile("/steady-oci/index.json"), as: UTF8.self)
        XCTAssertTrue(index.contains("docker.io/example/two:1"))
        XCTAssertFalse(index.contains("docker.io/library/one:latest"))
    }

    func testCanonicalReferenceMatchesDockerHubLibraryRules() {
        XCTAssertEqual(OCIArchive.canonicalReference("alpine:3.20"), "docker.io/library/alpine:3.20")
        XCTAssertEqual(OCIArchive.canonicalReference("library/alpine:3.20"), "docker.io/library/alpine:3.20")
        XCTAssertEqual(OCIArchive.canonicalReference("ghcr.io/a/b:1"), "ghcr.io/a/b:1")
        XCTAssertEqual(OCIArchive.canonicalReference("localhost:5000/x:1"), "localhost:5000/x:1")
    }

    private func makeTar(
        _ entries: [(name: String, type: String, mode: Int, data: Data, link: String)]
    ) -> Data {
        var output = Data()
        for entry in entries {
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ text: String, _ offset: Int, _ limit: Int) {
                for (index, byte) in text.utf8.prefix(limit).enumerated() {
                    header[offset + index] = byte
                }
            }
            put(entry.name, 0, 100)
            put(String(format: "%07o", entry.mode & 0o7777), 100, 8)
            put("0000000", 108, 8)
            put("0000000", 116, 8)
            put(String(format: "%011o", entry.data.count), 124, 12)
            put("00000000000", 136, 12)
            for index in 148..<156 { header[index] = 32 }
            if let type = entry.type.utf8.first { header[156] = type }
            put(entry.link, 157, 100)
            put("ustar", 257, 6)
            put("00", 263, 2)
            var sum = 0
            for byte in header { sum += Int(byte) }
            put(String(format: "%06o", sum), 148, 6)
            header[154] = 0
            header[155] = 32
            output.append(contentsOf: header)
            output.append(entry.data)
            let remainder = entry.data.count % 512
            if remainder != 0 {
                output.append(contentsOf: [UInt8](repeating: 0, count: 512 - remainder))
            }
        }
        output.append(contentsOf: [UInt8](repeating: 0, count: 1024))
        return output
    }

    func testTamperedSnapshotMapIsRejected() throws {
        let (archive, oci) = try makeDockerArchive(
            name: "tampered-map.tar",
            tag: "map:1",
            layers: [
                [(name: "a.txt", type: "0", mode: 0o644, data: Data("a\n".utf8), link: "")],
                [(name: "b.txt", type: "0", mode: 0o644, data: Data("b\n".utf8), link: "")],
                [(name: "c.txt", type: "0", mode: 0o644, data: Data("c\n".utf8), link: "")]
            ]
        )
        let image = try makeImage()
        let fakeDiff = "sha256:" + SHA256.hex(Data("another layer".utf8))
        let volume = try Ext4Volume(path: image.path)
        let chains = oci.chainIDs
        let map = """
        # stead-snapshots map v1
        \(chains[0])\t1\tio.containerd.snapshotter.v1.overlayfs/snapshots/1/fs\t\(fakeDiff)\t0\t-\t\(oci.reference)
        \(chains[1])\t2\tio.containerd.snapshotter.v1.overlayfs/snapshots/2/fs\t\(oci.layers[1].diffID)\t1\t\(chains[0])\t\(oci.reference)
        \(chains[2])\t3\tio.containerd.snapshotter.v1.overlayfs/snapshots/3/fs\t\(oci.layers[2].diffID)\t2\t\(chains[1])\t\(oci.reference)
        """
        try volume.writeFile(TestImageInstaller.mapPath, data: Data(map.utf8))
        try volume.unmount()
        XCTAssertThrowsError(try TestImageInstaller.apply(imagesDisk: image, archive: archive)) { error in
            guard case TestImageInstaller.Error.diffIDMismatch = error else {
                return XCTFail("ожидалась ошибка diff_id, получено \(error)")
            }
        }
    }
}
#endif
