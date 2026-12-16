import Foundation
import XCTest
@testable import SteadCore
import CodecKit
import DockerStoreKit
import Ext4Kit
import OCIKit

final class ContainerdStoreTests: XCTestCase {
    private func makeImage(sizeMB: Int = 96) throws -> URL {
        let dir = TestSupport.makeTempDir()
        let url = dir.appendingPathComponent("images.img")
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(sizeMB) << 20)
        try handle.close()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "mke2fs", "-q", "-t", "ext4", "-O", "^metadata_csum",
            "-E", "lazy_itable_init=0,lazy_journal_init=0", "-F", url.path
        ]
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let message = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw XCTSkip("mke2fs недоступен: \(message)")
        }
        return url
    }

    private func tarHeader(_ name: String, size: Int, mode: Int = 0o644, typeflag: UInt8 = 48) -> Data {
        var header = [UInt8](repeating: 0, count: 512)
        let nameBytes = Array(name.utf8)
        precondition(nameBytes.count <= 100)
        for (index, byte) in nameBytes.enumerated() { header[index] = byte }
        func octal(_ value: Int, _ offset: Int, _ length: Int) {
            let text = String(value, radix: 8)
            let padded = String(repeating: "0", count: max(0, length - 1 - text.count)) + text
            for (index, char) in padded.utf8.enumerated() where index < length - 1 {
                header[offset + index] = char
            }
            header[offset + length - 1] = 0
        }
        octal(mode, 100, 8)
        octal(0, 108, 8)
        octal(0, 116, 8)
        octal(size, 124, 12)
        octal(0, 136, 12)
        header[156] = typeflag
        for index in 257..<262 { header[index] = Array("ustar".utf8)[index - 257] }
        for index in 263..<265 { header[index] = Array("00".utf8)[index - 263] }
        for index in 148..<156 { header[index] = 32 }
        let sum = header.reduce(0) { $0 + Int($1) }
        let sumText = String(format: "%06o", sum)
        for (index, char) in sumText.utf8.enumerated() where index < 6 {
            header[148 + index] = char
        }
        header[154] = 0
        header[155] = 32
        return Data(header)
    }

    private func tarFile(_ name: String, content: String, mode: Int = 0o644) -> Data {
        var data = Data()
        let body = Data(content.utf8)
        data.append(tarHeader(name, size: body.count, mode: mode))
        data.append(body)
        let padding = (512 - body.count % 512) % 512
        data.append(Data(count: padding))
        return data
    }

    private func finishTar(_ pieces: [Data]) -> Data {
        var data = Data()
        for piece in pieces { data.append(piece) }
        data.append(Data(count: 1024))
        return data
    }

    private func addImage(
        layout: ImageLayout,
        reference: String,
        layers: [(name: String, content: String)]
    ) throws -> [String] {
        var tarPieces: [Data] = []
        for layer in layers {
            tarPieces.append(finishTar([tarFile(layer.name, content: layer.content)]))
        }
        var layerDescriptors: [[String: Any]] = []
        var layerDigests: [String] = []
        var diffIDs: [String] = []
        for piece in tarPieces {
            let digestHex = SHA256.hex(piece)
            let digest = "sha256:\(digestHex)"
            let url = try layout.blobURL(for: digest)
            try piece.write(to: url)
            layerDigests.append(digest)
            diffIDs.append(digest)
            layerDescriptors.append([
                "mediaType": "application/vnd.oci.image.layer.v1.tar",
                "digest": digest,
                "size": piece.count,
            ])
        }
        let configObject: [String: Any] = [
            "architecture": "arm64",
            "os": "linux",
            "rootfs": ["type": "layers", "diff_ids": diffIDs],
        ]
        let configData = try JSONSerialization.data(withJSONObject: configObject)
        let configDigest = "sha256:\(SHA256.hex(configData))"
        try configData.write(to: layout.blobURL(for: configDigest))
        let manifestObject: [String: Any] = [
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "config": [
                "mediaType": "application/vnd.oci.image.config.v1+json",
                "digest": configDigest,
                "size": configData.count,
            ],
            "layers": layerDescriptors,
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifestObject)
        let manifestDigest = "sha256:\(SHA256.hex(manifestData))"
        try manifestData.write(to: layout.blobURL(for: manifestDigest))
        let descriptor = OCIDescriptor(
            mediaType: "application/vnd.oci.image.manifest.v1+json",
            digest: manifestDigest,
            size: Int64(manifestData.count),
            platform: OCIPlatform(architecture: "arm64", os: "linux", variant: nil),
            annotations: [ImageLayout.referenceAnnotation: reference]
        )
        try layout.addImage(descriptor)
        return layerDigests
    }

    private func meta(from image: URL) throws -> ContainerdMetaDB {
        let volume = try Ext4Volume(path: image.path, readOnly: true)
        defer { try? volume.unmount() }
        let data = try volume.readFile(ContainerdLayout.metadataDB)
        return try ContainerdMetaDB(data: data)
    }

    func testSyncReplacesGuestImportAndIsIdempotent() throws {
        let image = try makeImage()
        defer { try? FileManager.default.removeItem(at: image.deletingLastPathComponent()) }
        let layoutRoot = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: layoutRoot) }
        let layout = ImageLayout(root: layoutRoot)
        try layout.prepare()
        let digests = try addImage(
            layout: layout,
            reference: "docker.io/library/demo:latest",
            layers: [
                ("etc/hello.txt", "привет\n"),
                ("etc/next.txt", "второй слой\n"),
            ]
        )

        let first = try ContainerdStore.sync(imagesDisk: image, layout: layout)
        XCTAssertEqual(first.images, 1)
        XCTAssertEqual(first.addedLayers, 2)
        XCTAssertTrue(first.changed)
        XCTAssertEqual(first.addedImages, ["docker.io/library/demo:latest"])

        let chainIDs = OCIArchive.chainIDs(diffIDs: digests)
        let metaDB = try meta(from: image)
        XCTAssertEqual(metaDB.imageKeys(), ["docker.io/library/demo:latest"])
        XCTAssertNotNil(metaDB.metaSnapshotBackend(chainIDs[0]))
        XCTAssertNotNil(metaDB.metaSnapshotBackend(chainIDs[1]))
        // Образ считается распакованным: конфиг ссылается на верхний снапшот.
        let configDigest = try OCIArchive.loadManifest(layout: layout, reference: "demo:latest").configDigest
        XCTAssertEqual(
            metaDB.contentLabels(configDigest)["containerd.io/gc.ref.snapshot.overlayfs"],
            chainIDs[1]
        )
        XCTAssertEqual(
            metaDB.contentLabels(digests[0])["containerd.io/uncompressed"],
            digests[0]
        )

        do {
            let volume = try Ext4Volume(path: image.path, readOnly: true)
            defer { try? volume.unmount() }
            let current = metaDB.metaSnapshotBackend(chainIDs[1])!
            let snapshotDir = try XCTUnwrap(volume.listDirectory(ContainerdLayout.snapshotterSnapshots).first { $0.name != "." && $0.name != ".." })
            XCTAssertFalse(snapshotDir.name.isEmpty)
            // Файлы слоёв лежат в fs снапшотов (overlayfs lowerdir).
            let snapshotter = try ContainerdSnapshotterDB(data: try volume.readFile(ContainerdLayout.snapshotterDB))
            XCTAssertEqual(
                snapshotter.snapshots.sequence,
                snapshotter.maxSnapshotID(),
                "bbolt NextSequence() в containerd начнёт с sequence+1; sequence обязан быть не ниже максимального id"
            )
            let ids = snapshotter.snapshotIDs()
            let id2 = try XCTUnwrap(ids[current])
            let fs = ContainerdLayout.snapshotterSnapshots + "/\(id2)/fs"
            XCTAssertTrue(volume.exists(fs + "/etc/next.txt"))
        }

        let second = try ContainerdStore.sync(imagesDisk: image, layout: layout)
        XCTAssertEqual(second.addedLayers, 0)
        XCTAssertFalse(second.changed)
        XCTAssertEqual(second.images, 1)
    }

    func testRemoveImageFreesBlobsAndSnapshotsButKeepsSharedLayer() throws {
        let image = try makeImage()
        defer { try? FileManager.default.removeItem(at: image.deletingLastPathComponent()) }
        let layoutRoot = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: layoutRoot) }
        let layout = ImageLayout(root: layoutRoot)
        try layout.prepare()
        let sharedTar = finishTar([tarFile("base/shared.txt", content: "общий слой")])
        let sharedDigest = "sha256:\(SHA256.hex(sharedTar))"
        try sharedTar.write(to: layout.blobURL(for: sharedDigest))

        func addWithBase(reference: String, uniqueName: String) throws {
            let uniqueTar = finishTar([tarFile(uniqueName, content: "уникальный")])
            let uniqueDigest = "sha256:\(SHA256.hex(uniqueTar))"
            try uniqueTar.write(to: layout.blobURL(for: uniqueDigest))
            let config: [String: Any] = [
                "architecture": "arm64", "os": "linux",
                "rootfs": ["type": "layers", "diff_ids": [sharedDigest, uniqueDigest]],
            ]
            let configData = try JSONSerialization.data(withJSONObject: config)
            let configDigest = "sha256:\(SHA256.hex(configData))"
            try configData.write(to: layout.blobURL(for: configDigest))
            let manifest: [String: Any] = [
                "schemaVersion": 2,
                "mediaType": "application/vnd.oci.image.manifest.v1+json",
                "config": [
                    "mediaType": "application/vnd.oci.image.config.v1+json",
                    "digest": configDigest, "size": configData.count,
                ],
                "layers": [
                    ["mediaType": "application/vnd.oci.image.layer.v1.tar", "digest": sharedDigest, "size": sharedTar.count],
                    ["mediaType": "application/vnd.oci.image.layer.v1.tar", "digest": uniqueDigest, "size": uniqueTar.count],
                ],
            ]
            let manifestData = try JSONSerialization.data(withJSONObject: manifest)
            let manifestDigest = "sha256:\(SHA256.hex(manifestData))"
            try manifestData.write(to: layout.blobURL(for: manifestDigest))
            try layout.addImage(OCIDescriptor(
                mediaType: "application/vnd.oci.image.manifest.v1+json",
                digest: manifestDigest, size: Int64(manifestData.count),
                platform: OCIPlatform(architecture: "arm64", os: "linux", variant: nil),
                annotations: [ImageLayout.referenceAnnotation: reference]
            ))
        }
        try addWithBase(reference: "docker.io/library/one:latest", uniqueName: "one/unique.txt")
        try addWithBase(reference: "docker.io/library/two:latest", uniqueName: "two/unique.txt")

        let first = try ContainerdStore.sync(imagesDisk: image, layout: layout)
        XCTAssertEqual(first.images, 2)
        // Общий base-слой распакован один раз.
        XCTAssertEqual(first.addedLayers, 3)

        try layout.removeImage(reference: "docker.io/library/one:latest")
        let second = try ContainerdStore.sync(imagesDisk: image, layout: layout)
        XCTAssertEqual(second.removedImages, ["docker.io/library/one:latest"])
        XCTAssertEqual(second.removedSnapshots.count, 1)
        XCTAssertGreaterThan(second.removedContent.count, 0)

        let metaDB = try meta(from: image)
        XCTAssertEqual(metaDB.imageKeys(), ["docker.io/library/two:latest"])
        XCTAssertEqual(metaDB.metaSnapshotKeys().count, 2)
        XCTAssertNotNil(metaDB.metaSnapshotBackend(sharedDigest))

        let volume = try Ext4Volume(path: image.path, readOnly: true)
        defer { try? volume.unmount() }
        let sharedPath = try XCTUnwrap(ContainerdLayout.blobPath(sharedDigest))
        XCTAssertTrue(volume.exists(sharedPath))
    }

    func testMarkReachableKeepsContainerSnapshots() throws {
        let meta = try ContainerdMetaDB(data: nil)
        let snapshot = meta.snapshots.ensureBucket("container-key")
        snapshot.setValue("name", "moby/1/container-key")
        snapshot.setValue("parent", "top-layer")
        let container = meta.containers.ensureBucket("abc123")
        container.setValue("snapshotter", "overlayfs")
        container.setValue("snapshotKey", "container-key")
        let top = meta.snapshots.ensureBucket("top-layer")
        top.setValue("name", "moby/2/top-layer")
        let mark = meta.markReachable()
        XCTAssertTrue(mark.snapshots.contains("container-key"))
        XCTAssertTrue(mark.snapshots.contains("top-layer"))
    }

    /// Распаковка большого несжатого слоя не должна копить его байты в памяти:
    /// на iPhone пик памяти при таком слое раньше доходил до 2 ГБ, и iOS
    /// убивал приложение по jetsam посреди распаковки.
    func testStreamingExtractorDoesNotBufferWholeLayerInMemory() throws {
        let image = try makeImage(sizeMB: 128)
        defer { try? FileManager.default.removeItem(at: image.deletingLastPathComponent()) }
        let layerURL = image.deletingLastPathComponent().appendingPathComponent("big-layer.tar")
        _ = FileManager.default.createFile(atPath: layerURL.path, contents: nil)
        let output = try FileHandle(forWritingTo: layerURL)
        var hasher = SHA256.Hasher()
        func write(_ data: Data) throws {
            try output.write(contentsOf: data)
            hasher.update(data)
        }
        let bodySize = 64 * 1024 * 1024
        try write(tarHeader("big.bin", size: bodySize))
        let block = Data(repeating: 0x5A, count: 256 * 1024)
        for _ in 0..<(bodySize / block.count) {
            try write(block)
        }
        try write(Data(count: 1024))
        try output.close()
        let diffID = "sha256:" + hasher.finalizeHex()

        #if os(Linux)
        func peakRSSKB() -> Int {
            let status = (try? String(contentsOfFile: "/proc/self/status", encoding: .utf8)) ?? ""
            for line in status.split(separator: "\n") where line.hasPrefix("VmHWM:") {
                return Int(line.split(whereSeparator: { $0 == " " || $0 == "\t" }).dropFirst().first ?? "") ?? 0
            }
            return 0
        }
        let before = peakRSSKB()
        #endif

        let volume = try Ext4Volume(path: image.path)
        defer { try? volume.unmount() }
        try volume.ensureDirectory("/snap/fs")
        let report = try StreamingLayerExtractor.apply(
            volume: volume,
            root: "/snap/fs",
            layerURL: layerURL,
            expectedDiffID: diffID,
            whiteoutMode: .native
        )
        XCTAssertEqual(report.appliedEntries, 1)
        XCTAssertTrue(volume.exists("/snap/fs/big.bin"))

        #if os(Linux)
        let after = peakRSSKB()
        if before > 0 && after > 0 {
            let deltaMB = (after - before) / 1024
            XCTAssertLessThan(deltaMB, 24, "распаковка слоя 64 МиБ подняла пик памяти на \(deltaMB) МиБ")
        }
        #endif
    }

    func testStreamingExtractorRejectsTamperedDiffID() throws {
        let image = try makeImage()
        defer { try? FileManager.default.removeItem(at: image.deletingLastPathComponent()) }
        let tar = finishTar([tarFile("etc/file.txt", content: "данные")])
        let layerURL = image.deletingLastPathComponent().appendingPathComponent("layer.tar")
        try tar.write(to: layerURL)
        let volume = try Ext4Volume(path: image.path)
        defer { try? volume.unmount() }
        try volume.ensureDirectory("/snap/fs")
        XCTAssertThrowsError(try StreamingLayerExtractor.apply(
            volume: volume,
            root: "/snap/fs",
            layerURL: layerURL,
            expectedDiffID: "sha256:" + String(repeating: "0", count: 64),
            whiteoutMode: .native
        )) { error in
            guard case ContainerdSyncError.layerDiffIDMismatch = error else {
                return XCTFail("ожидали layerDiffIDMismatch, получили \(error)")
            }
        }
    }
}
