// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

#if os(Linux)
/// Тесты прикладного слоя быстрой записи слоёв: выбор образов, батч,
/// статусы, ошибки без фолбэка, сверка видимости, отмена и офлайн-путь
/// выключенной ВМ.
final class LayerFillAppControllerTests: XCTestCase {
    private var dir: URL!
    private let refA = "docker.io/library/app:latest"
    private let refB = "docker.io/library/other:latest"
    private let refC = "docker.io/library/gone:latest"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-layer-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    // MARK: - Фейки и стенд

    struct FakeError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    final class FakeHost: OfflineLayerFillHost, @unchecked Sendable {
        private let lock = NSLock()
        private var _state: VMState
        private var _calls: [String] = []
        private var _failFlush: String?
        private var _failControl: [String: String] = [:]

        init(state: VMState) { _state = state }

        var calls: [String] { lock.withLock { _calls } }

        func failFlush(_ message: String) { lock.withLock { _failFlush = message } }
        func failControl(_ command: String, reply: String) {
            lock.withLock { _failControl[command] = reply }
        }

        private func record(_ call: String) { lock.withLock { _calls.append(call) } }

        func vmState() async throws -> VMState { lock.withLock { _state } }
        func pause() async throws {
            record("pause")
            lock.withLock { _state = .paused }
        }
        func resume() async throws {
            record("resume")
            lock.withLock { _state = .running }
        }
        func flushDataDisk() async throws {
            record("flush")
            let failure = lock.withLock { _failFlush }
            if let failure { throw FakeError(message: failure) }
        }
        func control(_ command: String) async throws -> String {
            record("control:\(command)")
            return lock.withLock { _failControl[command] ?? "ok" }
        }
    }

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _statuses: [(refs: [String], status: LayerFillStatus?)] = []
        private var _logs: [String] = []

        var statuses: [(refs: [String], status: LayerFillStatus?)] { lock.withLock { _statuses } }
        var logs: [String] { lock.withLock { _logs } }
        func add(_ refs: [String], _ status: LayerFillStatus?) { lock.withLock { _statuses.append((refs, status)) } }
        func log(_ line: String) { lock.withLock { _logs.append(line) } }
    }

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
        if let stdin { input.fileHandleForWriting.write(stdin) }
        try input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, data)
    }

    private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    private func makeImage() throws -> URL {
        let url = dir.appendingPathComponent("vdb.img")
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        try fh.truncate(atOffset: 64 * 1024 * 1024)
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

    private func writeMap(_ image: URL, entries: [(ref: String, diffIDs: [String])]) throws {
        var lines = [
            "# stead-snapshots map v1",
            "# chain_id\tsnapshot_id\tfs_path\tdiff_id\tlayer_index\tparent_chain_id\timage_ref",
        ]
        var chain = 0
        for entry in entries {
            var parent = "-"
            for (index, diffID) in entry.diffIDs.enumerated() {
                chain += 1
                let chainID = "c\(chain)"
                lines.append("\(chainID)\tsnap\(index + 7)\tsnapshots/\(index + 7)/fs\t\(diffID)\t\(index)\t\(parent)\t\(entry.ref)")
                parent = chainID
            }
        }
        let volume = try Ext4Volume(path: image.path)
        try volume.writeFile("/stead-snapshots.map", data: Data((lines.joined(separator: "\n") + "\n").utf8))
        try volume.unmount()
    }

    private func layerTar(name: String, content: String) -> Data {
        var tar = TarMaker()
        tar.add("app/", type: 0x35, mode: 0o755)
        tar.add("app/\(name)", mode: 0o644, data: Array(content.utf8))
        return tar.finish()
    }

    private func writeOCI(layout: ImageLayout, reference: String, tarLayers: [Data]) throws -> [String] {
        var diffIDs: [String] = []
        var layerDescriptors: [OCIDescriptor] = []
        for tar in tarLayers {
            diffIDs.append(SHA256.digest(of: tar))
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
            "layers": layerDescriptors.map { layer in
                ["mediaType": layer.mediaType, "digest": layer.digest, "size": layer.size] as [String: Any]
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
        return diffIDs
    }

    private func makeScenario(references: [String]) throws -> (image: URL, oci: URL) {
        let image = try makeImage()
        let oci = dir.appendingPathComponent("oci", isDirectory: true)
        let layout = ImageLayout(root: oci)
        try layout.prepare()
        var entries: [(ref: String, diffIDs: [String])] = []
        for (index, reference) in references.enumerated() {
            let diffIDs = try writeOCI(layout: layout, reference: reference, tarLayers: [
                layerTar(name: "hello\(index).txt", content: "hi\(index)"),
                layerTar(name: "top\(index).txt", content: "top\(index)"),
            ])
            entries.append((reference, diffIDs))
        }
        try writeMap(image, entries: entries)
        return (image, oci)
    }

    private func makeController(
        host: FakeHost,
        scenario: (image: URL, oci: URL),
        probe: @escaping LayerFillAppController.VisibilityProbe,
        recorder: Recorder,
        timeout: Duration = .milliseconds(100),
        poll: Duration = .milliseconds(5),
        coalesce: Duration = .milliseconds(20)
    ) -> LayerFillAppController {
        LayerFillAppController(
            settings: LayerFillAppSettings(
                fillHost: host,
                dataDiskPath: scenario.image.path,
                ociLayoutPath: scenario.oci.path,
                ledgerURL: dir.appendingPathComponent("layer-fill.json"),
                stamp: "stamp-1",
                coalesceDelay: coalesce,
                visibilityTimeout: timeout,
                visibilityPoll: poll
            ),
            probe: probe,
            progress: { refs, status in recorder.add(refs, status) },
            log: { line in recorder.log(line) }
        )
    }

    // MARK: - Выбор образов

    func testSelectionSkipsImagesInDockerAndPendingDeletions() {
        let refD = "docker.io/library/new:latest"
        let selected = LayerFillAppController.referencesToFill(
            stored: [refA, refB, refC, refD, "library/new"],
            engine: [refA],
            deleting: ["tag:\(refB)"],
            pendingDeletions: [refC]
        )
        XCTAssertEqual(selected, [refD])
    }

    func testSelectionIncludesImageAddedWhileVMStopped() {
        let selected = LayerFillAppController.referencesToFill(
            stored: [refA],
            engine: []
        )
        XCTAssertEqual(selected, [refA])
    }

    /// Живой прогон: новый образ, скачанный на iPhone при работающем движке,
    /// ещё отсутствует в `engineImageTags`, но всё равно должен идти в
    /// быструю запись, а не в `docker load`.
    func testNewImageOnRunningEngineFillsOfflineNotDockerLoad() async throws {
        let selected = LayerFillAppController.referencesToFill(
            stored: [refA],
            engine: [],
            deleting: [],
            pendingDeletions: []
        )
        XCTAssertEqual(selected, [refA], "новый образ не должен отфильтровываться по engineImageTags")

        let scenario = try makeScenario(references: [refA])
        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let visible: Set<String> = [refA]
        let controller = makeController(
            host: host,
            scenario: scenario,
            probe: { visible },
            recorder: recorder
        )
        let result = await controller.run(references: selected)
        guard case .filled(let outcome) = result else {
            return XCTFail("ожидался offline-fill, получено \(result)")
        }
        XCTAssertEqual(outcome.result?.appliedLayers, [0, 1])
        XCTAssertTrue(recorder.statuses.contains { $0.status == .writingLayer(current: 1, total: 2) })
        XCTAssertFalse(recorder.logs.contains { $0.contains("fallback") })
    }

    // MARK: - Успешная запись, статусы, батч

    func testRunningVMNewImageReportsStagesAndSucceeds() async throws {
        let scenario = try makeScenario(references: [refA])
        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let visible: Set<String> = [refA]
        let controller = makeController(
            host: host,
            scenario: scenario,
            probe: { visible },
            recorder: recorder
        )
        let result = await controller.run(references: [refA])
        guard case .filled(let outcome) = result else {
            return XCTFail("ожидался успешный fill, получено \(result)")
        }
        XCTAssertEqual(outcome.references, [refA])
        XCTAssertEqual(outcome.result?.appliedLayers, [0, 1])

        let reported = recorder.statuses.compactMap(\.status)
        XCTAssertTrue(reported.contains(.preparingSnapshots), "\(reported)")
        XCTAssertTrue(reported.contains(.stoppingEngine), "\(reported)")
        XCTAssertTrue(reported.contains(.writingLayer(current: 1, total: 2)), "\(reported)")
        XCTAssertTrue(reported.contains(.writingLayer(current: 2, total: 2)), "\(reported)")
        XCTAssertTrue(reported.contains(.returningEngine), "\(reported)")
        XCTAssertNil(recorder.statuses.last?.status, "статус обязан очиститься в конце")

        XCTAssertTrue(host.calls.contains("pause"))
        XCTAssertTrue(host.calls.contains("resume"))
        XCTAssertTrue(host.calls.contains("control:freeze"))
        XCTAssertTrue(host.calls.contains("control:thaw"))
        let saved = LayerFillLedger.load(from: dir.appendingPathComponent("layer-fill.json"))
        XCTAssertEqual(saved?.stamp, "stamp-1")
        XCTAssertEqual(saved?.references, [refA])
    }

    func testTwoImagesBatchShareOneFreeze() async throws {
        let scenario = try makeScenario(references: [refA, refB])
        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let visibleBatch: Set<String> = [refA, refB]
        let controller = makeController(
            host: host,
            scenario: scenario,
            probe: { visibleBatch },
            recorder: recorder
        )
        let result = await controller.run(references: [refA, refB])
        guard case .filled(let outcome) = result else {
            return XCTFail("ожидался успешный батч, получено \(result)")
        }
        XCTAssertEqual(Set(outcome.references), Set([refA, refB]))
        XCTAssertEqual(host.calls.filter { $0 == "control:freeze" }.count, 1)
        XCTAssertEqual(host.calls.filter { $0 == "pause" }.count, 1)
        XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 1)
    }

    func testStoppedVMFillsOfflineWithoutPauseAndVisible() async throws {
        let scenario = try makeScenario(references: [refA])
        let host = FakeHost(state: .stopped)
        let recorder = Recorder()
        let visibleStopped: Set<String> = [refA]
        let controller = makeController(
            host: host,
            scenario: scenario,
            probe: { visibleStopped },
            recorder: recorder
        )
        let result = await controller.run(references: [refA])
        guard case .filled(let outcome) = result else {
            return XCTFail("ожидалась офлайн-запись, получено \(result)")
        }
        XCTAssertEqual(outcome.result?.wasRunning, false)
        XCTAssertEqual(outcome.result?.appliedLayers, [0, 1])
        XCTAssertFalse(host.calls.contains("pause"), "выключенную ВМ не морозим: \(host.calls)")
        XCTAssertFalse(host.calls.contains("control:snapshots"), "гостя нет — control не нужен")
        XCTAssertEqual(LayerFillLedger.load(from: dir.appendingPathComponent("layer-fill.json"))?.references, [refA])
    }

    // MARK: - Сбой записи и сверка видимости

    func testFlushFailureReportsErrorAndReturnsEngineRunning() async throws {
        let scenario = try makeScenario(references: [refA])
        let host = FakeHost(state: .running)
        host.failFlush("disk io")
        let recorder = Recorder()
        let visibleFailure: Set<String> = [refA]
        let controller = makeController(
            host: host,
            scenario: scenario,
            probe: { visibleFailure },
            recorder: recorder
        )
        let result = await controller.run(references: [refA])
        guard case .failed(let reason, let refs, _) = result else {
            return XCTFail("ожидалась ошибка без фолбэка, получено \(result)")
        }
        XCTAssertEqual(reason, "stage-failed")
        XCTAssertEqual(refs, [refA])
        let state = try await host.vmState()
        XCTAssertEqual(state, .running, "движок не должен остаться на паузе")
        XCTAssertTrue(host.calls.contains("resume"))
        XCTAssertTrue(recorder.logs.contains { $0.contains("journal.layers.failed") })
        XCTAssertFalse(recorder.logs.contains { $0.contains("fallback") })
        XCTAssertNil(LayerFillLedger.load(from: dir.appendingPathComponent("layer-fill.json")))
    }

    func testImageNotVisibleAfterFillReportsErrorWithoutDockerImport() async throws {
        let scenario = try makeScenario(references: [refA])
        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let controller = makeController(
            host: host,
            scenario: scenario,
            probe: { [] },
            recorder: recorder,
            timeout: .milliseconds(30),
            poll: .milliseconds(5)
        )
        let result = await controller.run(references: [refA])
        guard case .failed(let reason, let refs, let notVisible) = result else {
            return XCTFail("ожидалась ошибка по невидимости, получено \(result)")
        }
        XCTAssertEqual(reason, "not-visible")
        XCTAssertEqual(refs, [refA])
        XCTAssertEqual(notVisible, [refA])
        XCTAssertTrue(recorder.logs.contains { $0.contains("journal.layers.image.not.visible") })
        XCTAssertFalse(recorder.logs.contains { $0.contains("fallback") })
        XCTAssertNil(LayerFillLedger.load(from: dir.appendingPathComponent("layer-fill.json")),
                     "журнал не сохраняется, пока видимость не подтверждена")
    }

    func testMissingHostOrPathsReportsUnavailableWithoutFallback() async throws {
        let scenario = try makeScenario(references: [refA])
        let recorder = Recorder()
        let controller = LayerFillAppController(
            settings: LayerFillAppSettings(
                fillHost: nil,
                dataDiskPath: scenario.image.path,
                ociLayoutPath: scenario.oci.path,
                ledgerURL: dir.appendingPathComponent("layer-fill.json"),
                stamp: "stamp-1"
            ),
            probe: { [] },
            log: { recorder.log($0) }
        )
        let result = await controller.run(references: [refA])
        guard case .failed(let reason, let refs, _) = result else {
            return XCTFail("ожидалась ошибка доступности, получено \(result)")
        }
        XCTAssertEqual(reason, "unavailable")
        XCTAssertEqual(refs, [refA])
        XCTAssertFalse(recorder.logs.contains { $0.contains("fallback") })
    }

    func testSkippedChecksVisibilityAndFailsWhenImageGone() async throws {
        let scenario = try makeScenario(references: [refA])
        let host = FakeHost(state: .running)
        let ledger = dir.appendingPathComponent("layer-fill.json")
        try LayerFillLedger(stamp: "stamp-1", references: [refA]).save(to: ledger)
        let recorder = Recorder()
        let controller = LayerFillAppController(
            settings: LayerFillAppSettings(
                fillHost: host,
                dataDiskPath: scenario.image.path,
                ociLayoutPath: scenario.oci.path,
                ledgerURL: ledger,
                stamp: "stamp-1",
                coalesceDelay: .milliseconds(10),
                visibilityTimeout: .milliseconds(20),
                visibilityPoll: .milliseconds(5)
            ),
            probe: { [] },
            log: { recorder.log($0) }
        )
        let result = await controller.run(references: [refA])
        guard case .failed(let reason, _, let notVisible) = result else {
            return XCTFail("ожидалась ошибка видимости для skipped, получено \(result)")
        }
        XCTAssertEqual(reason, "not-visible")
        XCTAssertEqual(notVisible, [refA])
        XCTAssertTrue(host.calls.isEmpty, "журнал покрыт — ВМ не морозим: \(host.calls)")
    }

    func testVisibilityWaitsUntilImageAppears() async throws {
        let scenario = try makeScenario(references: [refA])
        let host = FakeHost(state: .running)
        let counter = Counter()
        let recorder = Recorder()
        let refForProbe = refA
        let controller = makeController(
            host: host,
            scenario: scenario,
            probe: {
                if counter.increment() < 3 { return [] }
                return [refForProbe]
            },
            recorder: recorder,
            timeout: .seconds(2),
            poll: .milliseconds(5)
        )
        let result = await controller.run(references: [refA])
        guard case .filled = result else {
            return XCTFail("ожидался успех после ожидания видимости, получено \(result)")
        }
        XCTAssertGreaterThanOrEqual(counter.value, 3)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = 0
        var value: Int { lock.withLock { _value } }
        func increment() -> Int {
            lock.withLock {
                _value += 1
                return _value
            }
        }
    }

    // MARK: - Отмена

    func testCancelPendingBeforeBatchStartsReturnsCancelled() async throws {
        let scenario = try makeScenario(references: [refA])
        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let visibleCancel: Set<String> = [refA]
        let controller = makeController(
            host: host,
            scenario: scenario,
            probe: { visibleCancel },
            recorder: recorder,
            coalesce: .milliseconds(250)
        )
        let ref = refA
        let task = Task { await controller.run(references: [ref]) }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(controller.cancelPending(refA))
        let result = await task.value
        XCTAssertEqual(result, .cancelled(references: [ref]))
        XCTAssertTrue(host.calls.isEmpty, "отменённый батч не должен морозить ВМ: \(host.calls)")
        XCTAssertNil(LayerFillLedger.load(from: dir.appendingPathComponent("layer-fill.json")))
    }

    // MARK: - Статусы в общей модели

    func testImageStatusCarriesLayerFillStages() {
        let stages: [LayerFillStatus] = [
            .preparingSnapshots,
            .stoppingEngine,
            .writingLayer(current: 1, total: 2),
            .returningEngine,
        ]
        for stage in stages {
            let status = ImageImport.status(
                reference: refA,
                inStore: true,
                inDocker: false,
                layerFill: stage
            )
            XCTAssertEqual(status.phase, .importing)
            XCTAssertEqual(status.title, stage.message)
            XCTAssertEqual(status.layerFill, stage)
            XCTAssertTrue(status.isImporting)
            XCTAssertFalse(status.canCancel)
            XCTAssertEqual(status.presence, .text("images.presence.store"))
        }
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
