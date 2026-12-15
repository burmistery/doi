// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

#if os(Linux)
/// Примитив «заморозка → запись OCI-слоёв в vdb → разморозка»: фейковый хост
/// (QMP/control) и настоящий ext4-образ, созданный `mkfs.ext4 -O ^metadata_csum`.
final class OfflineLayerFillTests: XCTestCase {
    private var dir: URL!

    private let reference = "docker.io/library/test:latest"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-offline-fill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    // MARK: - Фейковый хост

    /// Фейк QMP/control/VM-состояния. Запоминает порядок шагов и умеет падать
    /// на заданном шаге.
    final class FakeHost: OfflineLayerFillHost, @unchecked Sendable {
        private var _state: VMState
        private var _calls: [String] = []
        private var _failControl: [String: String] = [:]
        private var _failPause: String?
        private var _failResume: String?
        private var _failFlush: String?

        init(state: VMState = .running) {
            _state = state
        }

        var calls: [String] { _calls }

        func configure(
            state: VMState? = nil,
            controlReply: String? = nil,
            for command: String? = nil,
            failPause: String? = nil,
            failResume: String? = nil,
            failFlush: String? = nil
        ) {
            if let state { _state = state }
            if let command, let controlReply { _failControl[command] = controlReply }
            if let failPause { _failPause = failPause }
            if let failResume { _failResume = failResume }
            if let failFlush { _failFlush = failFlush }
        }

        func vmState() async throws -> VMState {
            _state
        }

        func pause() async throws {
            _calls.append("pause")
            if let message = _failPause {
                throw FakeHostError(message: message)
            }
            _state = .paused
        }

        func resume() async throws {
            _calls.append("resume")
            if let message = _failResume {
                throw FakeHostError(message: message)
            }
            _state = .running
        }

        func flushDataDisk() async throws {
            _calls.append("flush")
            if let message = _failFlush {
                throw FakeHostError(message: message)
            }
        }

        func control(_ command: String) async throws -> String {
            _calls.append("control:\(command)")
            if let reply = _failControl[command] {
                return reply
            }
            return "ok"
        }
    }

    struct FakeHostError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    final class StageRecorder: @unchecked Sendable {
        private var _stages: [OfflineLayerFillStage] = []

        var stages: [OfflineLayerFillStage] { _stages }

        func record(_ stage: OfflineLayerFillStage) {
            _stages.append(stage)
        }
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
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        try fh.truncate(atOffset: UInt64(megabytes) * 1024 * 1024)
        try fh.close()
        let (status, data) = try runTool("/usr/sbin/mkfs.ext4", ["-F", "-q", "-O", "^metadata_csum", url.path])
        XCTAssertEqual(status, 0, text(data))
        return url
    }

    private func gzip(_ data: Data) throws -> Data {
        for path in ["/usr/bin/gzip", "/usr/sbin/gzip", "/bin/gzip"]
        where FileManager.default.isExecutableFile(atPath: path) {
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

    private func writeFileInImage(_ image: URL, path: String, content: String) throws {
        let volume = try Ext4Volume(path: image.path)
        try volume.writeFile(path, data: Data(content.utf8))
        try volume.unmount()
    }

    private func readFileInImage(_ image: URL, path: String) throws -> String {
        let volume = try Ext4Volume(path: image.path, readOnly: true)
        defer { try? volume.unmount() }
        return String(decoding: try volume.readFile(path), as: UTF8.self)
    }

    private func mapText(diffIDs: [String], reference: String = "docker.io/library/test:latest") -> String {
        var lines = [
            "# stead-snapshots map v1",
            "# chain_id\tsnapshot_id\tfs_path\tdiff_id\tlayer_index\tparent_chain_id\timage_ref",
        ]
        var parent = "-"
        for (index, diffID) in diffIDs.enumerated() {
            let chain = "c\(index + 1)"
            lines.append("\(chain)\tsnap\(index + 7)\tsnapshots/\(index + 7)/fs\t\(diffID)\t\(index)\t\(parent)\t\(reference)")
            parent = chain
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Собирает OCI-расклад: сжатые gzip слои и карту diff_id.
    private func writeOCI(root: URL, reference: String, tarLayers: [Data]) throws -> [String] {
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
        try addImage(layout: layout, reference: reference, diffIDs: diffIDs, layers: layerDescriptors)
        return diffIDs
    }

    /// OCI-расклад с заданным содержимым блоба (для сбоя распаковки).
    private func writeOCIWithBlob(
        root: URL,
        reference: String,
        diffIDs: [String],
        blob: Data
    ) throws {
        let layout = ImageLayout(root: root)
        try layout.prepare()
        let digest = try layout.storeBlob(blob)
        let descriptors = [
            OCIDescriptor(
                mediaType: "application/vnd.oci.image.layer.v1.tar+gzip",
                digest: digest,
                size: Int64(blob.count)
            ),
        ]
        try addImage(layout: layout, reference: reference, diffIDs: diffIDs, layers: descriptors)
    }

    private func addImage(
        layout: ImageLayout,
        reference: String,
        diffIDs: [String],
        layers: [OCIDescriptor]
    ) throws {
        let configObject: [String: Any] = [
            "schemaVersion": 2,
            "architecture": "arm64",
            "os": "linux",
            "rootfs": ["type": "layers", "diff_ids": diffIDs],
        ]
        let configData = try JSONSerialization.data(withJSONObject: configObject, options: [.sortedKeys])
        let configDigest = try layout.storeBlob(configData)
        let manifestObject: [String: Any] = [
            "schemaVersion": 2,
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "config": [
                "mediaType": "application/vnd.oci.image.config.v1+json",
                "digest": configDigest,
                "size": configData.count,
            ],
            "layers": layers.map { layer in
                [
                    "mediaType": layer.mediaType,
                    "digest": layer.digest,
                    "size": layer.size,
                ] as [String: Any]
            },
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
    }

    private func layerTar(name: String = "hello.txt", content: String = "hi") -> Data {
        var tar = TarMaker()
        tar.add("app/", type: 0x35, mode: 0o755)
        tar.add("app/\(name)", mode: 0o644, data: Array(content.utf8))
        return tar.finish()
    }

    private func makeLibrary() throws -> SnapshotLibrary {
        let library = SnapshotLibrary(directory: dir.appendingPathComponent("Guest", isDirectory: true))
        let staging = library.beginGolden()
        try Data("QEVM-golden".utf8).write(to: staging.partialURL)
        let fingerprint = RuntimeFingerprint(
            appVersion: "1.0",
            qemuVersion: "qemu-1",
            guestImageDigest: "stamp"
        )
        let manifest = SnapshotManifest(
            fingerprint: fingerprint,
            memoryMB: 1024,
            cpuCount: 2,
            diskSizeGB: 64,
            valid: true,
            disks: [
                SnapshotDisk(fileName: "guest.img", format: "raw"),
                SnapshotDisk(fileName: "docker-data.img", format: "raw"),
            ],
            kind: .golden
        )
        try library.commitGolden(staging: staging, manifest: manifest)

        let tempStaging = library.beginTemporary(reason: .background)
        try Data("QEVM-temp".utf8).write(to: tempStaging.partialURL)
        var tempManifest = manifest
        tempManifest.kind = .temporary
        tempManifest.reason = .background
        _ = try library.commitTemporary(staging: tempStaging, manifest: tempManifest)
        return library
    }

    /// Общая сцена: образ с картой и OCI-расклад с одним слоем.
    private func makeScenario(
        mapPresent: Bool = true,
        singleLayer: Bool = false
    ) throws -> (image: URL, oci: URL, diffIDs: [String]) {
        let image = try makeImage()
        let oci = dir.appendingPathComponent("oci", isDirectory: true)
        let tars = singleLayer
            ? [layerTar()]
            : [layerTar(name: "hello.txt", content: "hi"), layerTar(name: "top.txt", content: "top")]
        let diffIDs = try writeOCI(root: oci, reference: reference, tarLayers: tars)
        if mapPresent {
            try writeFileInImage(image, path: "/stead-snapshots.map", content: mapText(diffIDs: diffIDs))
        }
        return (image, oci, diffIDs)
    }

    private func assertThrowsError<T>(
        _ expression: @autoclosure () async throws -> T,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ check: (OfflineLayerFillError) -> Void
    ) async {
        do {
            _ = try await expression()
            XCTFail("ожидалась ошибка", file: file, line: line)
        } catch let error as OfflineLayerFillError {
            check(error)
        } catch {
            XCTFail("ожидалась OfflineLayerFillError, получено \(error)", file: file, line: line)
        }
    }

    // MARK: - Счастливый путь

    func testLiveHappyPathWritesLayersAndInvalidatesSnapshot() async throws {
        let scenario = try makeScenario()
        let library = try makeLibrary()
        XCTAssertTrue(library.hasValidGolden())

        let host = FakeHost(state: .running)
        let fill = OfflineLayerFill(host: host, snapshots: library)
        let request = OfflineLayerFillRequest(
            dataDiskPath: scenario.image.path,
            ociLayoutPath: scenario.oci.path,
            imageReferences: ["test:latest"]
        )
        let recorder = StageRecorder()
        let result = try await fill.run(request, progress: { recorder.record($0) })

        XCTAssertTrue(result.wasRunning)
        XCTAssertEqual(result.appliedLayers, [0, 1])
        XCTAssertTrue(result.skippedLayers.isEmpty)
        XCTAssertTrue(result.warnings.isEmpty)
        XCTAssertTrue(result.snapshotInvalidated)
        XCTAssertEqual(
            host.calls,
            ["control:snapshots", "control:freeze", "pause", "flush", "resume", "control:thaw"]
        )

        // Порядок стадий прогресса.
        let stages = recorder.stages
        for (index, stage) in [OfflineLayerFillStage.inspect, .snapshots, .freeze, .pause, .flush,
                               .readMap, .resolve, .preflight, .apply, .invalidate, .resume, .thaw].enumerated() {
            XCTAssertEqual(stages[index], stage)
        }

        // Слои действительно в vdb на своих fs_path.
        XCTAssertEqual(try readFileInImage(scenario.image, path: "/snapshots/7/fs/app/hello.txt"), "hi")
        XCTAssertEqual(try readFileInImage(scenario.image, path: "/snapshots/8/fs/app/top.txt"), "top")
        try fsck(scenario.image)

        // Снимок погашен штатной механикой: маркер и удалённые временные.
        XCTAssertFalse(library.hasValidGolden())
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.invalidMarkerURL.path))
        XCTAssertTrue(library.allTemporaries().isEmpty)
        XCTAssertTrue(library.restoreCandidates().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.directoryURL(named: "golden").path))
    }

    func testSecondRunIsIdempotent() async throws {
        let scenario = try makeScenario()
        let library = try makeLibrary()
        let host = FakeHost(state: .running)
        let fill = OfflineLayerFill(host: host, snapshots: library)
        let request = OfflineLayerFillRequest(
            dataDiskPath: scenario.image.path,
            ociLayoutPath: scenario.oci.path,
            imageReferences: [reference]
        )

        _ = try await fill.run(request)
        let second = try await fill.run(request)

        XCTAssertSame(second)
        XCTAssertEqual(
            host.calls,
            [
                "control:snapshots", "control:freeze", "pause", "flush", "resume", "control:thaw",
                "control:snapshots", "control:freeze", "pause", "flush", "resume", "control:thaw",
            ]
        )
        XCTAssertEqual(try readFileInImage(scenario.image, path: "/snapshots/7/fs/app/hello.txt"), "hi")
        try fsck(scenario.image)
        // Повторный вызов не изменил vdb и не погасил снимки второй раз.
        XCTAssertFalse(library.hasValidGolden())
    }

    private func XCTAssertSame(_ result: OfflineLayerFillResult) {
        XCTAssertTrue(result.wasRunning)
        XCTAssertTrue(result.appliedLayers.isEmpty)
        XCTAssertEqual(result.skippedLayers, [0, 1])
        XCTAssertFalse(result.snapshotInvalidated)
    }

    // MARK: - Сбои до заморозки

    func testSnapshotsFailureLeavesGuestRunning() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        host.configure(controlReply: "err 1", for: "snapshots")
        let fill = OfflineLayerFill(host: host)

        await assertThrowsError(try await fill.run(request(scenario))) { error in
            XCTAssertEqual(error, .controlFailed(stage: .snapshots, command: "snapshots", reply: "err 1"))
        }
        XCTAssertEqual(host.calls, ["control:snapshots"])
    }

    func testFreezeFailureLeavesGuestRunning() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        host.configure(controlReply: "err 1", for: "freeze")
        let fill = OfflineLayerFill(host: host)

        await assertThrowsError(try await fill.run(request(scenario))) { error in
            XCTAssertEqual(error, .controlFailed(stage: .freeze, command: "freeze", reply: "err 1"))
        }
        // Заморозка не удалась — ни паузы, ни thaw: гость как был.
        XCTAssertEqual(host.calls, ["control:snapshots", "control:freeze"])
    }

    // MARK: - Сбои на шагах хоста возвращают гостя

    func testPauseFailureRollsBack() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        host.configure(failPause: "QMP stop не подтверждён")
        let fill = OfflineLayerFill(host: host)

        await assertThrowsError(try await fill.run(request(scenario))) { error in
            guard case .hostFailed(let stage, let detail) = error else {
                XCTFail("ожидалась hostFailed, получено \(error)")
                return
            }
            XCTAssertEqual(stage, .pause)
            XCTAssertTrue(detail.contains("QMP stop не подтверждён"), detail)
        }
        XCTAssertEqual(
            host.calls,
            ["control:snapshots", "control:freeze", "pause", "resume", "control:thaw"]
        )
        // Файл не тронут: слоёв в образе нет.
        XCTAssertFalse(try imageHasLayer(scenario.image))
    }

    func testFlushFailureRollsBack() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        host.configure(failFlush: "qemu-io flush: ошибка")
        let fill = OfflineLayerFill(host: host)

        await assertThrowsError(try await fill.run(request(scenario))) { error in
            guard case .hostFailed(let stage, let detail) = error else {
                XCTFail("ожидалась hostFailed, получено \(error)")
                return
            }
            XCTAssertEqual(stage, .flush)
            XCTAssertTrue(detail.contains("qemu-io flush"), detail)
        }
        XCTAssertEqual(
            host.calls,
            ["control:snapshots", "control:freeze", "pause", "flush", "resume", "control:thaw"]
        )
        XCTAssertFalse(try imageHasLayer(scenario.image))
    }

    func testWriteFailureRollsBack() async throws {
        let image = try makeImage()
        let oci = dir.appendingPathComponent("oci-bad", isDirectory: true)
        let diffID = "sha256:" + String(repeating: "a", count: 64)
        try writeOCIWithBlob(
            root: oci,
            reference: reference,
            diffIDs: [diffID],
            blob: Data(repeating: 0x41, count: 1024)
        )
        try writeFileInImage(
            image,
            path: "/stead-snapshots.map",
            content: mapText(diffIDs: [diffID])
        )
        let host = FakeHost(state: .running)
        let fill = OfflineLayerFill(host: host)
        let request = OfflineLayerFillRequest(
            dataDiskPath: image.path,
            ociLayoutPath: oci.path,
            imageReferences: [reference]
        )

        await assertThrowsError(try await fill.run(request)) { error in
            guard case .layerWriteFailed(let layerIndex, _) = error else {
                XCTFail("ожидалась layerWriteFailed, получено \(error)")
                return
            }
            XCTAssertEqual(layerIndex, 0)
        }
        XCTAssertEqual(
            host.calls,
            ["control:snapshots", "control:freeze", "pause", "flush", "resume", "control:thaw"]
        )
        try fsck(image)
    }

    func testResumeFailureRollsBack() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        host.configure(failResume: "QMP cont не подтверждён")
        let fill = OfflineLayerFill(host: host)

        await assertThrowsError(try await fill.run(request(scenario))) { error in
            // rollback тоже пробует resume, но он падает снова → rollbackFailed
            guard case .rollbackFailed(let stage, let original, let rollback) = error else {
                XCTFail("ожидалась rollbackFailed, получено \(error)")
                return
            }
            XCTAssertEqual(stage, .resume)
            XCTAssertTrue(original.contains("QMP cont"), original)
            XCTAssertTrue(rollback.contains("cont"), rollback)
        }
        // resume пробовали дважды: основной шаг и откат; thaw тоже пробовали.
        XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 2)
        XCTAssertTrue(host.calls.contains("control:thaw"))
    }

    func testRollbackFailureIsReported() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        host.configure(controlReply: "err 9", for: "thaw", failFlush: "flush упал")
        let fill = OfflineLayerFill(host: host)

        await assertThrowsError(try await fill.run(request(scenario))) { error in
            guard case .rollbackFailed(let stage, let original, let rollback) = error else {
                XCTFail("ожидалась rollbackFailed, получено \(error)")
                return
            }
            XCTAssertEqual(stage, .flush)
            XCTAssertTrue(original.contains("flush упал"), original)
            XCTAssertTrue(rollback.contains("thaw: err 9"), rollback)
        }
    }

    // MARK: - Сбой разморозки

    func testThawFailureReportsControlError() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        host.configure(controlReply: "err 3", for: "thaw")
        let fill = OfflineLayerFill(host: host)

        await assertThrowsError(try await fill.run(request(scenario))) { error in
            XCTAssertEqual(error, .controlFailed(stage: .thaw, command: "thaw", reply: "err 3"))
        }
        XCTAssertEqual(
            host.calls,
            ["control:snapshots", "control:freeze", "pause", "flush", "resume", "control:thaw"]
        )
        // Слои уже записаны — откатывать их нечем.
        XCTAssertTrue(try imageHasLayer(scenario.image))
    }

    // MARK: - Выключенная ВМ

    func testOfflineVMWritesWithoutControl() async throws {
        let scenario = try makeScenario()
        let library = try makeLibrary()
        let host = FakeHost(state: .stopped)
        let fill = OfflineLayerFill(host: host, snapshots: library)

        let result = try await fill.run(request(scenario))

        XCTAssertFalse(result.wasRunning)
        XCTAssertEqual(result.appliedLayers, [0, 1])
        XCTAssertTrue(result.snapshotInvalidated)
        XCTAssertTrue(host.calls.isEmpty)
        XCTAssertEqual(try readFileInImage(scenario.image, path: "/snapshots/7/fs/app/hello.txt"), "hi")
        try fsck(scenario.image)
        XCTAssertFalse(library.hasValidGolden())
    }

    func testOfflineVMWithoutMapAsksForBoot() async throws {
        let scenario = try makeScenario(mapPresent: false)
        let host = FakeHost(state: .stopped)
        let fill = OfflineLayerFill(host: host)

        await assertThrowsError(try await fill.run(request(scenario))) { error in
            guard case .mapUnavailable(let stage, let detail) = error else {
                XCTFail("ожидалась mapUnavailable, получено \(error)")
                return
            }
            XCTAssertEqual(stage, .readMap)
            XCTAssertTrue(detail.contains("запуск ВМ"), detail)
        }
        XCTAssertTrue(host.calls.isEmpty)
    }

    func testPausedVMIsRejected() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .paused)
        let fill = OfflineLayerFill(host: host)

        await assertThrowsError(try await fill.run(request(scenario))) { error in
            XCTAssertEqual(error, .unsupportedVMState(.paused))
        }
        XCTAssertTrue(host.calls.isEmpty)
    }

    // MARK: - Когерентность кэша vdb

    func testDataDiskCacheCoherenceAPI() {
        XCTAssertEqual(DataDiskCacheCoherence.dataDiskID, "data")
        XCTAssertEqual(DataDiskCacheCoherence.cacheMode, "writeback")
        XCTAssertEqual(DataDiskCacheCoherence.flushHMPCommand, "qemu-io \"data\" \"flush\"")

        let message = DataDiskCacheCoherence.flushQMPMessage()
        XCTAssertTrue(message.contains("\"execute\":\"human-monitor-command\""), message)
        XCTAssertTrue(message.contains("qemu-io"), message)
        XCTAssertTrue(message.contains("flush"), message)
        let object = try? JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any]
        let arguments = object?["arguments"] as? [String: Any]
        XCTAssertEqual(arguments?["command-line"] as? String, "qemu-io \"data\" \"flush\"")

        XCTAssertTrue(DataDiskCacheCoherence.hostWriteSafe(state: .paused, guestFrozen: true, flushed: true))
        XCTAssertFalse(DataDiskCacheCoherence.hostWriteSafe(state: .running, guestFrozen: true, flushed: true))
        XCTAssertFalse(DataDiskCacheCoherence.hostWriteSafe(state: .paused, guestFrozen: false, flushed: true))
        XCTAssertFalse(DataDiskCacheCoherence.hostWriteSafe(state: .paused, guestFrozen: true, flushed: false))
    }

    // MARK: - Инвалидация снимков

    func testInvalidateForDataDiskChangeIsIdempotent() throws {
        let library = try makeLibrary()
        XCTAssertTrue(library.hasValidGolden())
        XCTAssertFalse(library.allTemporaries().isEmpty)

        XCTAssertTrue(library.invalidateForDataDiskChange(reason: "vdb изменён"))
        XCTAssertFalse(library.hasValidGolden())
        XCTAssertTrue(library.allTemporaries().isEmpty)
        XCTAssertTrue(library.restoreCandidates().isEmpty)
        let marker = try String(contentsOf: library.invalidMarkerURL, encoding: .utf8)
        XCTAssertEqual(marker, "vdb изменён")

        XCTAssertFalse(library.invalidateForDataDiskChange(reason: "повтор"))
        XCTAssertEqual(try String(contentsOf: library.invalidMarkerURL, encoding: .utf8), "vdb изменён")
    }

    // MARK: - Мелочи

    private func request(_ scenario: (image: URL, oci: URL, diffIDs: [String])) -> OfflineLayerFillRequest {
        OfflineLayerFillRequest(
            dataDiskPath: scenario.image.path,
            ociLayoutPath: scenario.oci.path,
            imageReferences: [reference]
        )
    }

    private func imageHasLayer(_ image: URL) throws -> Bool {
        let raw = try debugfs("stat /snapshots/7/fs/app/hello.txt", image: image)
        return raw.contains("Inode:") && !raw.contains("File not found")
    }
}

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
        linkname: String = ""
    ) {
        appendHeader(name: name, type: type, mode: mode, uid: uid, gid: gid,
                     mtime: mtime, size: data.count, linkname: linkname)
        appendData(data)
    }

    func finish() -> Data {
        var result = bytes
        result += [UInt8](repeating: 0, count: 1024)
        return Data(result)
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
