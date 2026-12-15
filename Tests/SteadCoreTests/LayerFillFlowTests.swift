// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

#if os(Linux)
/// Поток быстрой записи слоёв: очередь, батч, статусы, фолбэк и журнал.
final class LayerFillFlowTests: XCTestCase {
    private var dir: URL!

    private let refA = "docker.io/library/test:latest"
    private let refB = "docker.io/library/other:latest"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-layer-fill-flow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    // MARK: - Фейки

    final class FakeHost: OfflineLayerFillHost, @unchecked Sendable {
        private let lock = NSLock()
        private var _state: VMState
        private var _calls: [String] = []
        private var _failControl: [String: String] = [:]
        private var _failFlush: String?

        init(state: VMState = .running) {
            _state = state
        }

        var calls: [String] {
            lock.lock()
            defer { lock.unlock() }
            return _calls
        }

        func setControlFailure(_ command: String, reply: String) {
            lock.lock()
            _failControl[command] = reply
            lock.unlock()
        }

        func setFlushFailure(_ message: String) {
            lock.lock()
            _failFlush = message
            lock.unlock()
        }

        private func record(_ call: String) {
            lock.lock()
            _calls.append(call)
            lock.unlock()
        }

        func vmState() async throws -> VMState {
            lock.withLock { _state }
        }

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

    struct FakeError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _progress: [(refs: [String], status: LayerFillStatus)] = []
        private var _outcomes: [LayerFillBatchOutcome] = []

        var progress: [(refs: [String], status: LayerFillStatus)] {
            lock.lock()
            defer { lock.unlock() }
            return _progress
        }

        var outcomes: [LayerFillBatchOutcome] {
            lock.lock()
            defer { lock.unlock() }
            return _outcomes
        }

        func addProgress(_ refs: [String], _ status: LayerFillStatus) {
            lock.lock()
            _progress.append((refs, status))
            lock.unlock()
        }

        func addOutcome(_ outcome: LayerFillBatchOutcome) {
            lock.lock()
            _outcomes.append(outcome)
            lock.unlock()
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

    private func fsck(_ image: URL) throws {
        let (status, data) = try runTool("/usr/sbin/e2fsck", ["-fn", image.path])
        XCTAssertEqual(status, 0, "e2fsck: \(text(data))")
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

    private func writeOCI(root: URL, reference: String, tarLayers: [Data]) throws -> [String] {
        let layout = ImageLayout(root: root)
        try layout.prepare()
        return try writeOCI(layout: layout, reference: reference, tarLayers: tarLayers)
    }

    private func writeOCI(layout: ImageLayout, reference: String, tarLayers: [Data]) throws -> [String] {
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
        return diffIDs
    }

    private func writeBadOCI(root: URL, reference: String) throws -> String {
        let layout = ImageLayout(root: root)
        try layout.prepare()
        let diffID = "sha256:" + String(repeating: "a", count: 64)
        let blob = Data(repeating: 0x41, count: 1024)
        let digest = try layout.storeBlob(blob)
        let layerDescriptors = [
            OCIDescriptor(
                mediaType: "application/vnd.oci.image.layer.v1.tar+gzip",
                digest: digest,
                size: Int64(blob.count)
            ),
        ]
        let configObject: [String: Any] = [
            "schemaVersion": 2,
            "architecture": "arm64",
            "os": "linux",
            "rootfs": ["type": "layers", "diff_ids": [diffID]],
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
        return diffID
    }

    /// vdb с картой и OCI-расклад с двумя слоями у `refA`.
    private func makeScenario() throws -> (image: URL, oci: URL) {
        let image = try makeImage()
        let oci = dir.appendingPathComponent("oci", isDirectory: true)
        let layout = ImageLayout(root: oci)
        try layout.prepare()
        let diffIDs = try writeOCI(layout: layout, reference: refA, tarLayers: [
            layerTar(name: "hello.txt", content: "hi"),
            layerTar(name: "top.txt", content: "top"),
        ])
        try writeMap(image, entries: [(refA, diffIDs)])
        return (image, oci)
    }

    private func makeFlow(
        host: FakeHost,
        scenario: (image: URL, oci: URL),
        coalesceDelay: Duration = .milliseconds(20),
        recorder: Recorder
    ) -> OfflineLayerFillFlow {
        OfflineLayerFillFlow(
            fill: OfflineLayerFill(host: host),
            dataDiskPath: scenario.image.path,
            ociLayoutPath: scenario.oci.path,
            coalesceDelay: coalesceDelay,
            progress: { refs, status in recorder.addProgress(refs, status) },
            completion: { outcome in recorder.addOutcome(outcome) }
        )
    }

    // MARK: - Счастливый путь и статусы

    func testHappyPathReportsAllStagesAndSucceeds() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let flow = makeFlow(host: host, scenario: scenario, recorder: recorder)

        flow.submit(refA)
        await flow.waitUntilIdle()

        XCTAssertEqual(recorder.outcomes.count, 1)
        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(outcome.references, [refA])
        XCTAssertEqual(outcome.result?.appliedLayers, [0, 1])

        let statuses = recorder.progress.map(\.status)
        XCTAssertTrue(statuses.contains(.preparingSnapshots), "нет стадии снапшотов: \(statuses)")
        XCTAssertTrue(statuses.contains(.stoppingEngine), "нет стадии остановки: \(statuses)")
        XCTAssertTrue(statuses.contains(.writingLayer(current: 1, total: 2)), "нет слоя 1/2: \(statuses)")
        XCTAssertTrue(statuses.contains(.writingLayer(current: 2, total: 2)), "нет слоя 2/2: \(statuses)")
        XCTAssertTrue(statuses.contains(.returningEngine), "нет стадии возврата: \(statuses)")
        XCTAssertEqual(
            host.calls,
            ["control:snapshots", "control:freeze", "pause", "flush", "resume", "control:thaw"]
        )
    }

    func testTwoImagesSubmittedBackToBackShareOneFreeze() async throws {
        let image = try makeImage()
        let oci = dir.appendingPathComponent("oci-two", isDirectory: true)
        let layout = ImageLayout(root: oci)
        try layout.prepare()
        let diffA = try writeOCI(layout: layout, reference: refA, tarLayers: [
            layerTar(name: "a.txt", content: "a"),
        ])
        let diffB = try writeOCI(layout: layout, reference: refB, tarLayers: [
            layerTar(name: "b.txt", content: "b"),
        ])
        try writeMap(image, entries: [(refA, diffA), (refB, diffB)])

        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let flow = makeFlow(
            host: host,
            scenario: (image, oci),
            coalesceDelay: .milliseconds(150),
            recorder: recorder
        )

        flow.submit(refA)
        flow.submit(refB)
        await flow.waitUntilIdle()

        XCTAssertEqual(recorder.outcomes.count, 1, "оба образа должны уйти одним батчем")
        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(Set(outcome.references), Set([refA, refB]))
        XCTAssertEqual(Set(outcome.result?.appliedLayers ?? []), [0])

        let pauses = host.calls.filter { $0 == "pause" }
        XCTAssertEqual(pauses.count, 1, "на два образа — одна заморозка: \(host.calls)")
        let freezes = host.calls.filter { $0 == "control:freeze" }
        XCTAssertEqual(freezes.count, 1)
        // Номера слоёв в батче идут сквозной нумерацией 1/2 и 2/2.
        let writes = recorder.progress.map(\.status).filter {
            if case .writingLayer = $0 { return true }
            return false
        }
        XCTAssertTrue(writes.contains(.writingLayer(current: 1, total: 2)))
        XCTAssertTrue(writes.contains(.writingLayer(current: 2, total: 2)))
    }

    // MARK: - Фолбэк на прежний путь

    func testSnapshotsFailureReturnsFailureWithoutFreezing() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        host.setControlFailure("snapshots", reply: "err 3")
        let recorder = Recorder()
        let flow = makeFlow(host: host, scenario: scenario, recorder: recorder)

        flow.submit(refA)
        await flow.waitUntilIdle()

        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(outcome.references, [refA])
        XCTAssertEqual(host.calls, ["control:snapshots"], "после отказа снапшотов заморозки быть не должно")
    }

    func testFreezeFailureReturnsFailureWithoutPauseOrThaw() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        host.setControlFailure("freeze", reply: "err 4")
        let recorder = Recorder()
        let flow = makeFlow(host: host, scenario: scenario, recorder: recorder)

        flow.submit(refA)
        await flow.waitUntilIdle()

        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(host.calls, ["control:snapshots", "control:freeze"])
    }

    func testFlushFailureRollsBackToRunningGuest() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        host.setFlushFailure("qemu-io: ошибка")
        let recorder = Recorder()
        let flow = makeFlow(host: host, scenario: scenario, recorder: recorder)

        flow.submit(refA)
        await flow.waitUntilIdle()

        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertFalse(outcome.succeeded)
        XCTAssertEqual(
            host.calls,
            ["control:snapshots", "control:freeze", "pause", "flush", "resume", "control:thaw"],
            "после сбоя на flush гость обязан вернуться в running"
        )
        try fsck(scenario.image)
    }

    func testApplyFailureRollsBackAndLeavesImageClean() async throws {
        let image = try makeImage()
        let oci = dir.appendingPathComponent("oci-bad", isDirectory: true)
        let diffID = try writeBadOCI(root: oci, reference: refA)
        try writeMap(image, entries: [(refA, [diffID])])

        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let flow = makeFlow(host: host, scenario: (image, oci), recorder: recorder)

        flow.submit(refA)
        await flow.waitUntilIdle()

        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertFalse(outcome.succeeded)
        if case .layerWriteFailed = outcome.failure {} else {
            XCTFail("ожидалась ошибка записи слоя, получено \(String(describing: outcome.failure))")
        }
        XCTAssertEqual(
            host.calls,
            ["control:snapshots", "control:freeze", "pause", "flush", "resume", "control:thaw"]
        )
        try fsck(image)
    }

    // MARK: - Выключенная ВМ

    func testStoppedVMFillsOfflineWithoutControlOrPause() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .stopped)
        let recorder = Recorder()
        let flow = makeFlow(host: host, scenario: scenario, recorder: recorder)

        flow.submit(refA)
        await flow.waitUntilIdle()

        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertTrue(outcome.succeeded, "офлайн-запись при остановленной ВМ должна проходить: \(String(describing: outcome.failure))")
        XCTAssertEqual(outcome.result?.wasRunning, false)
        XCTAssertEqual(outcome.result?.appliedLayers, [0, 1])
        XCTAssertTrue(host.calls.isEmpty, "выключенную ВМ трогать нельзя: \(host.calls)")
        try fsck(scenario.image)
    }

    func testStoppedVMWithoutMapFailsHonestly() async throws {
        let image = try makeImage()
        let oci = dir.appendingPathComponent("oci-no-map", isDirectory: true)
        let layout = ImageLayout(root: oci)
        try layout.prepare()
        _ = try writeOCI(layout: layout, reference: refA, tarLayers: [layerTar(name: "a.txt", content: "a")])

        let host = FakeHost(state: .stopped)
        let recorder = Recorder()
        let flow = makeFlow(host: host, scenario: (image, oci), recorder: recorder)

        flow.submit(refA)
        await flow.waitUntilIdle()

        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertFalse(outcome.succeeded, "без карты офлайн-запись должна честно отказать")
        XCTAssertTrue(host.calls.isEmpty)
    }

    // MARK: - Отмена и журнал

    func testCancelPendingRemovesImageBeforeBatchStarts() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let flow = makeFlow(
            host: host,
            scenario: scenario,
            coalesceDelay: .milliseconds(200),
            recorder: recorder
        )

        flow.submit(refA)
        XCTAssertTrue(flow.cancelPending(refA))
        await flow.waitUntilIdle()

        XCTAssertTrue(recorder.outcomes.isEmpty, "отменённый до батча образ не должен запускать заморозку")
        XCTAssertTrue(host.calls.isEmpty)
    }

    func testLedgerNeedsFillTriggersOnlyOnNewOrChangedImageSet() {
        let ledger = LayerFillLedger(stamp: "s1", references: [refA, refB])

        XCTAssertFalse(LayerFillLedger.needsFill(ledger: ledger, stamp: "s1", references: [refA, refB]))
        XCTAssertFalse(LayerFillLedger.needsFill(ledger: ledger, stamp: "s2", references: []),
                       "пустой набор — не повод морозить ВМ")
        XCTAssertFalse(LayerFillLedger.needsFill(ledger: ledger, stamp: "s2", references: [refA]),
                       "удаление образа не требует записи слоёв")
        XCTAssertTrue(LayerFillLedger.needsFill(ledger: ledger, stamp: "s2", references: [refA, refB, "docker.io/library/third:latest"]),
                      "новый образ — повод")
        XCTAssertTrue(LayerFillLedger.needsFill(ledger: ledger, stamp: "s2", references: [refA, refB]),
                      "сменился штамп при том же наборе — повод")
        XCTAssertTrue(LayerFillLedger.needsFill(ledger: nil, stamp: "s1", references: [refA]),
                      "первый запуск — повод")

        let url = dir.appendingPathComponent("ledger.json")
        let saved = LayerFillLedger(stamp: "s1", references: [refA])
        XCTAssertNoThrow(try saved.save(to: url))
        XCTAssertEqual(LayerFillLedger.load(from: url), saved)
        XCTAssertNil(LayerFillLedger.load(from: dir.appendingPathComponent("missing.json")))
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
