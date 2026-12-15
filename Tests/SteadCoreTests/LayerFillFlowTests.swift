// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

#if os(Linux)
/// Поток быстрой записи слоёв: батч, статусы, фолбэк на ошибках, офлайн-режим,
/// журнал `LayerFillLedger`.
final class LayerFillFlowTests: XCTestCase {
    private var dir: URL!

    private let reference = "docker.io/library/test:latest"
    private let secondReference = "docker.io/library/second:latest"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-layer-flow-\(UUID().uuidString)", isDirectory: true)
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
        private var _failPause: String?
        private var _failResume: String?

        init(state: VMState = .running) {
            _state = state
        }

        var calls: [String] { lock.withLock { _calls } }

        func configure(
            state: VMState? = nil,
            controlReply: String? = nil,
            for command: String? = nil,
            failPause: String? = nil,
            failResume: String? = nil
        ) {
            if let state { _state = state }
            if let command, let controlReply { _failControl[command] = controlReply }
            if let failPause { _failPause = failPause }
            if let failResume { _failResume = failResume }
        }

        func vmState() async throws -> VMState {
            lock.withLock { _state }
        }

        func pause() async throws {
            lock.withLock { _calls.append("pause") }
            if let message = _failPause { throw FakeHostError(message: message) }
            lock.withLock { _state = .paused }
        }

        func resume() async throws {
            lock.withLock { _calls.append("resume") }
            if let message = _failResume { throw FakeHostError(message: message) }
            lock.withLock { _state = .running }
        }

        func flushDataDisk() async throws {
            lock.withLock { _calls.append("flush") }
        }

        func control(_ command: String) async throws -> String {
            lock.withLock {
                _calls.append("control:\(command)")
                return _failControl[command] ?? "ok"
            }
        }
    }

    struct FakeHostError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _statuses: [(refs: [String], status: LayerFillStatus)] = []
        private var _outcomes: [LayerFillBatchOutcome] = []

        var statuses: [(refs: [String], status: LayerFillStatus)] { lock.withLock { _statuses } }
        var outcomes: [LayerFillBatchOutcome] { lock.withLock { _outcomes } }

        func record(_ refs: [String], _ status: LayerFillStatus) {
            lock.withLock { _statuses.append((refs, status)) }
        }

        func record(_ outcome: LayerFillBatchOutcome) {
            lock.withLock { _outcomes.append(outcome) }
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

    private func fsck(_ image: URL) throws {
        let (status, data) = try runTool("/usr/sbin/e2fsck", ["-fn", image.path])
        XCTAssertEqual(status, 0, "e2fsck: \(text(data))")
    }

    private func layerTar(name: String, content: String) -> Data {
        var tar = TarMaker()
        tar.add("app/", type: 0x35, mode: 0o755)
        tar.add("app/\(name)", mode: 0o644, data: Array(content.utf8))
        return tar.finish()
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

    /// Образы: имя → (tar-слои, diff_ids).
    private func writeOCI(
        root: URL,
        images: [(reference: String, tars: [Data])]
    ) throws -> [String: [String]] {
        let layout = ImageLayout(root: root)
        try layout.prepare()
        var result: [String: [String]] = [:]
        for image in images {
            var diffIDs: [String] = []
            var descriptors: [OCIDescriptor] = []
            for tar in image.tars {
                diffIDs.append(SHA256.digest(of: tar))
                let gz = try gzip(tar)
                let digest = try layout.storeBlob(gz)
                descriptors.append(OCIDescriptor(
                    mediaType: "application/vnd.oci.image.layer.v1.tar+gzip",
                    digest: digest,
                    size: Int64(gz.count)
                ))
            }
            try addImage(layout: layout, reference: image.reference, diffIDs: diffIDs, layers: descriptors)
            result[image.reference] = diffIDs
        }
        return result
    }

    private func mapText(_ entries: [(reference: String, diffIDs: [String])]) -> String {
        var lines = [
            "# stead-snapshots map v1",
            "# chain_id\tsnapshot_id\tfs_path\tdiff_id\tlayer_index\tparent_chain_id\timage_ref",
        ]
        var counter = 0
        for entry in entries {
            var parent = "-"
            for (index, diffID) in entry.diffIDs.enumerated() {
                counter += 1
                let chain = "c\(counter)"
                lines.append("\(chain)\tsnap\(counter + 6)\tsnapshots/\(counter + 6)/fs\t\(diffID)\t\(index)\t\(parent)\t\(entry.reference)")
                parent = chain
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Один образ с двумя слоями, карта в vdb.
    private func makeScenario(mapPresent: Bool = true) throws -> (image: URL, oci: URL) {
        let image = try makeImage()
        let oci = dir.appendingPathComponent("oci", isDirectory: true)
        let tars = [
            layerTar(name: "hello.txt", content: "hi"),
            layerTar(name: "top.txt", content: "top"),
        ]
        let diffIDs = try writeOCI(root: oci, images: [(reference, tars)])[reference]!
        if mapPresent {
            try writeFileInImage(image, path: "/stead-snapshots.map", content: mapText([(reference, diffIDs)]))
        }
        return (image, oci)
    }

    /// Два образа по одному слою в общем OCI-раскладе и общей карте.
    private func makeTwoImageScenario() throws -> (image: URL, oci: URL) {
        let image = try makeImage()
        let oci = dir.appendingPathComponent("oci", isDirectory: true)
        let diffMap = try writeOCI(root: oci, images: [
            (reference, [layerTar(name: "one.txt", content: "1")]),
            (secondReference, [layerTar(name: "two.txt", content: "2")]),
        ])
        let map = mapText([
            (reference, diffMap[reference]!),
            (secondReference, diffMap[secondReference]!),
        ])
        try writeFileInImage(image, path: "/stead-snapshots.map", content: map)
        return (image, oci)
    }

    private func makeFlow(
        host: FakeHost,
        image: URL,
        oci: URL,
        ledger: Recorder,
        coalesceDelay: Duration = .milliseconds(100)
    ) -> OfflineLayerFillFlow {
        OfflineLayerFillFlow(
            fill: OfflineLayerFill(host: host),
            dataDiskPath: image.path,
            ociLayoutPath: oci.path,
            coalesceDelay: coalesceDelay,
            progress: { refs, status in ledger.record(refs, status) },
            completion: { outcome in ledger.record(outcome) }
        )
    }

    // MARK: - Счастливый путь

    func testHappyPathReportsProgressAndWritesLayers() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let flow = makeFlow(host: host, image: scenario.image, oci: scenario.oci, ledger: recorder)

        flow.submit(reference)
        await flow.waitUntilIdle()

        XCTAssertEqual(recorder.outcomes.count, 1)
        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(outcome.references, [reference])
        XCTAssertEqual(outcome.result?.appliedLayers, [0, 1])
        XCTAssertEqual(
            host.calls,
            ["control:snapshots", "control:freeze", "pause", "flush", "resume", "control:thaw"]
        )
        let statuses = recorder.statuses.map { $0.status }
        XCTAssertEqual(statuses.first, .preparingSnapshots)
        XCTAssertTrue(statuses.contains(.stoppingEngine))
        XCTAssertTrue(statuses.contains(.writingLayer(current: 1, total: 2)))
        XCTAssertTrue(statuses.contains(.writingLayer(current: 2, total: 2)))
        XCTAssertEqual(statuses.last, .returningEngine)
        XCTAssertEqual(try readFileInImage(scenario.image, path: "/snapshots/7/fs/app/hello.txt"), "hi")
        XCTAssertEqual(try readFileInImage(scenario.image, path: "/snapshots/8/fs/app/top.txt"), "top")
        try fsck(scenario.image)
    }

    // MARK: - Фолбэк

    func testControlFailureDuringFreezeFallsBackWithoutTouchingGuest() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        host.configure(controlReply: "err 7", for: "freeze")
        let recorder = Recorder()
        let flow = makeFlow(host: host, image: scenario.image, oci: scenario.oci, ledger: recorder)

        flow.submit(reference)
        await flow.waitUntilIdle()

        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertFalse(outcome.succeeded)
        guard case .controlFailed(let stage, let command, let reply)? = outcome.failure else {
            return XCTFail("ожидалась controlFailed, получено \(String(describing: outcome.failure))")
        }
        XCTAssertEqual(stage, .freeze)
        XCTAssertEqual(command, "freeze")
        XCTAssertEqual(reply, "err 7")
        // Заморозка не состоялась: паузы и возврата гостя нет.
        XCTAssertEqual(host.calls, ["control:snapshots", "control:freeze"])
        try fsck(scenario.image)
    }

    func testApplyFailureRollsBackGuestAndReportsReason() async throws {
        // Карта указывает на diff_id, которого нет в OCI: сбой после паузы.
        let scenario = try makeScenario()
        let badMap = mapText([(reference, [SHA256.digest(of: Data("nope".utf8))])])
        try writeFileInImage(scenario.image, path: "/stead-snapshots.map", content: badMap)
        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let flow = makeFlow(host: host, image: scenario.image, oci: scenario.oci, ledger: recorder)

        flow.submit(reference)
        await flow.waitUntilIdle()

        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertFalse(outcome.succeeded)
        XCTAssertNotNil(outcome.failure)
        XCTAssertEqual(
            host.calls,
            ["control:snapshots", "control:freeze", "pause", "flush", "resume", "control:thaw"]
        )
        try fsck(scenario.image)
    }

    func testPauseFailureFallsBackWithRollback() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        host.configure(failPause: "qmp stop: timeout")
        let recorder = Recorder()
        let flow = makeFlow(host: host, image: scenario.image, oci: scenario.oci, ledger: recorder)

        flow.submit(reference)
        await flow.waitUntilIdle()

        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertFalse(outcome.succeeded)
        guard case .hostFailed(let stage, _)? = outcome.failure else {
            return XCTFail("ожидалась hostFailed, получено \(String(describing: outcome.failure))")
        }
        XCTAssertEqual(stage, .pause)
        XCTAssertEqual(host.calls.last, "control:thaw")
        XCTAssertTrue(host.calls.contains("resume"))
    }

    // MARK: - ВМ выключена / на паузе

    func testStoppedVMFillsOfflineWithoutPause() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .stopped)
        let recorder = Recorder()
        let flow = makeFlow(host: host, image: scenario.image, oci: scenario.oci, ledger: recorder)

        flow.submit(reference)
        await flow.waitUntilIdle()

        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(outcome.result?.wasRunning, false)
        XCTAssertEqual(outcome.result?.appliedLayers, [0, 1])
        XCTAssertTrue(host.calls.isEmpty)
        XCTAssertEqual(try readFileInImage(scenario.image, path: "/snapshots/7/fs/app/hello.txt"), "hi")
        try fsck(scenario.image)
    }

    func testStoppedVMWithoutMapFailsHonestly() async throws {
        let scenario = try makeScenario(mapPresent: false)
        let host = FakeHost(state: .stopped)
        let recorder = Recorder()
        let flow = makeFlow(host: host, image: scenario.image, oci: scenario.oci, ledger: recorder)

        flow.submit(reference)
        await flow.waitUntilIdle()

        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertFalse(outcome.succeeded)
        guard case .mapUnavailable? = outcome.failure else {
            return XCTFail("ожидалась mapUnavailable, получено \(String(describing: outcome.failure))")
        }
    }

    func testPausedVMFailsImmediately() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .paused)
        let recorder = Recorder()
        let flow = makeFlow(host: host, image: scenario.image, oci: scenario.oci, ledger: recorder)

        flow.submit(reference)
        await flow.waitUntilIdle()

        let outcome = try XCTUnwrap(recorder.outcomes.first)
        guard case .unsupportedVMState(.paused)? = outcome.failure else {
            return XCTFail("ожидалась unsupportedVMState, получено \(String(describing: outcome.failure))")
        }
        XCTAssertTrue(host.calls.isEmpty)
    }

    // MARK: - Батч

    func testTwoImagesAreOneBatchAndOnePause() async throws {
        let scenario = try makeTwoImageScenario()
        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let flow = makeFlow(host: host, image: scenario.image, oci: scenario.oci, ledger: recorder)

        flow.submit(contentsOf: [reference, secondReference])
        await flow.waitUntilIdle()

        XCTAssertEqual(recorder.outcomes.count, 1)
        let outcome = try XCTUnwrap(recorder.outcomes.first)
        XCTAssertTrue(outcome.succeeded)
        XCTAssertEqual(Set(outcome.references), Set([reference, secondReference]))
        XCTAssertEqual(outcome.result?.appliedLayers.count, 2)
        XCTAssertEqual(outcome.result?.appliedLayers.sorted(), [0, 0])
        XCTAssertEqual(host.calls.filter { $0 == "pause" }.count, 1)
        XCTAssertEqual(host.calls.filter { $0 == "flush" }.count, 1)
        XCTAssertEqual(
            try readFileInImage(scenario.image, path: "/snapshots/7/fs/app/one.txt"), "1"
        )
        XCTAssertEqual(
            try readFileInImage(scenario.image, path: "/snapshots/8/fs/app/two.txt"), "2"
        )
        try fsck(scenario.image)
    }

    func testDuplicateSubmitIsDeduplicated() async throws {
        let scenario = try makeScenario()
        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let flow = makeFlow(host: host, image: scenario.image, oci: scenario.oci, ledger: recorder)

        flow.submit(reference)
        flow.submit("test:latest")
        await flow.waitUntilIdle()

        XCTAssertEqual(recorder.outcomes.count, 1)
        XCTAssertEqual(recorder.outcomes.first?.references, [reference])
    }

    func testCancelPendingRemovesWaitingImage() async throws {
        let scenario = try makeTwoImageScenario()
        let host = FakeHost(state: .running)
        let recorder = Recorder()
        let flow = makeFlow(host: host, image: scenario.image, oci: scenario.oci, ledger: recorder)

        flow.submit(secondReference)
        XCTAssertTrue(flow.cancelPending(secondReference))
        XCTAssertFalse(flow.cancelPending("never-submitted:latest"))
        await flow.waitUntilIdle()
        XCTAssertTrue(recorder.outcomes.isEmpty)
    }

    // MARK: - Журнал

    func testLedgerNeedsFill() {
        let stamp = "stamp-1"
        XCTAssertTrue(LayerFillLedger.needsFill(ledger: nil, stamp: stamp, references: [reference]))
        XCTAssertFalse(LayerFillLedger.needsFill(ledger: nil, stamp: stamp, references: []))

        let ledger = LayerFillLedger(stamp: stamp, references: [reference])
        XCTAssertFalse(LayerFillLedger.needsFill(ledger: ledger, stamp: stamp, references: [reference]))
        // Новый образ → нужна запись.
        XCTAssertTrue(LayerFillLedger.needsFill(
            ledger: ledger, stamp: stamp, references: [reference, secondReference]
        ))
        // Тот же набор, сменился штамп (подменили образ) → нужна запись.
        XCTAssertTrue(LayerFillLedger.needsFill(
            ledger: ledger, stamp: "stamp-2", references: [reference]
        ))
        // Только удаление → не нужна.
        let twoLedger = LayerFillLedger(stamp: stamp, references: [reference, secondReference])
        XCTAssertFalse(LayerFillLedger.needsFill(
            ledger: twoLedger, stamp: "stamp-2", references: [reference]
        ))
        // Пустой набор → не нужна.
        XCTAssertFalse(LayerFillLedger.needsFill(ledger: ledger, stamp: "stamp-2", references: []))
    }

    func testLedgerRoundTripAndCorruptFile() throws {
        let url = dir.appendingPathComponent("ledger/layers.json")
        let ledger = LayerFillLedger(stamp: "s1", references: [reference])
        try ledger.save(to: url)
        XCTAssertEqual(LayerFillLedger.load(from: url), ledger)

        let bad = dir.appendingPathComponent("ledger/bad.json")
        try Data("{not json".utf8).write(to: bad)
        XCTAssertNil(LayerFillLedger.load(from: bad))
        XCTAssertNil(LayerFillLedger.load(from: dir.appendingPathComponent("ledger/missing.json")))
    }

    func testStatusMappingCoversAllStages() {
        XCTAssertEqual(LayerFillStatus.status(for: .snapshots), .preparingSnapshots)
        XCTAssertEqual(LayerFillStatus.status(for: .freeze), .stoppingEngine)
        XCTAssertEqual(LayerFillStatus.status(for: .pause), .stoppingEngine)
        XCTAssertEqual(LayerFillStatus.status(for: .flush), .stoppingEngine)
        XCTAssertNil(LayerFillStatus.status(for: .apply))
        XCTAssertNil(LayerFillStatus.status(for: .invalidate))
        XCTAssertEqual(LayerFillStatus.status(for: .resume), .returningEngine)
        XCTAssertEqual(LayerFillStatus.status(for: .thaw), .returningEngine)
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
