// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Скорость загрузки образов: очередь без дублей, параллельные слои, крупные
/// блоки записи, честные скорость/ETA и этапы после байтов.
///
/// Замеры на телефоне делает владелец, а здесь проверяется механика: если она
/// неверна, никакая сеть не поможет.
final class LayerTransferTests: XCTestCase {
    /// Текст сообщения ядра по-русски: ядро отдаёт ключ и аргументы, слова
    /// выбирает приложение.
    private func ru(_ message: LocalizedMessage?) -> String? {
        guard let message else { return nil }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-transfer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func descriptor(_ size: Int64, seed: UInt8) -> OCIDescriptor {
        let data = Data(repeating: seed, count: Int(size))
        return OCIDescriptor(
            mediaType: "application/vnd.oci.image.layer.v1.tar+gzip",
            digest: SHA256.digest(of: data),
            size: size
        )
    }

    // MARK: - Очередь и сумма

    /// Сумма объёма — ровно сумма размеров слоёв из манифеста: это знаменатель
    /// «скачано X из Y МБ», и он не должен зависеть от того, что уже лежит на
    /// диске или встретилось дважды.
    func testVolumeIsSumOfManifestLayerSizes() throws {
        let layers = [descriptor(1200, seed: 1), descriptor(3400, seed: 2), descriptor(5600, seed: 3)]
        let total = layers.reduce(Int64(0)) { $0 + $1.size }
        XCTAssertEqual(total, 10200)

        let queue = LayerSchedule.standard.queued(layers, present: { _ in false })
        XCTAssertEqual(queue.count, 3)
        XCTAssertEqual(queue.reduce(Int64(0)) { $0 + $1.size }, total, "очередь не теряет и не добавляет объём")
        // Крупные первыми: хвост из одного большого слоя растягивает загрузку.
        XCTAssertEqual(queue.map(\.size), [5600, 3400, 1200])
    }

    /// Один и тот же слой дважды не качается, уже скачанный — тоже.
    func testQueueDropsRepeatsAndPresentBlobs() throws {
        let first = descriptor(100, seed: 7)
        let second = descriptor(200, seed: 8)
        let queue = LayerSchedule.standard.queued(
            [first, first, second],
            present: { $0 == second.digest }
        )
        XCTAssertEqual(queue.map(\.digest), [first.digest])
    }

    /// Конкуренция ограничена, окно скользящее, байты складываются по всем слоям.
    func testParallelDownloaderKeepsWindowAndSumsBytes() async throws {
        let layers = (1...7).map { descriptor(Int64($0) * 100, seed: UInt8($0)) }
        let counter = DownloadCounter()
        // Сколько слоёв одновременно было в работе: считаем так же, как это
        // видит прогресс, только без гонок.
        let observed = PeakBox()
        let transport = BarrierTransport(blobs: [:], expectedArrivals: 4)

        try await LayerDownloader.run(layers, concurrency: 4, counter: counter) { _ in
            observed.add(counter.snapshot.active)
        } fetch: { layer, onBytes in
            await transport.waitForPeers()
            var written: Int64 = 0
            while written < layer.size {
                onBytes(100)
                written += 100
                await Task.yield()
            }
            return written
        }

        XCTAssertEqual(observed.peak, 4, "четыре слоя должны были идти одновременно")
        XCTAssertEqual(counter.snapshot.bytes, layers.reduce(Int64(0)) { $0 + $1.size })
        XCTAssertEqual(counter.snapshot.layersDone, layers.count)
        XCTAssertEqual(counter.snapshot.active, 0, "все слои закрыты")
    }

    /// Ошибка одного слоя отменяет остальные: качать образ, который не соберётся,
    /// незачем.
    func testFailingLayerStopsTheRest() async throws {
        let layers = (1...6).map { descriptor(Int64($0) * 10, seed: UInt8($0)) }
        let counter = DownloadCounter()
        let started = PeakBox()

        do {
            try await LayerDownloader.run(layers, concurrency: 3, counter: counter) { _ in
                started.add(1)
            } fetch: { _, _ in
                throw RegistryTransferInterrupted(reason: "тест: обрыв")
            }
            XCTFail("обрыв должен был выйти наружу")
        } catch {
            XCTAssertTrue(error is RegistryTransferInterrupted)
            XCTAssertLessThan(counter.snapshot.layersDone, layers.count, "не все слои «готовы»")
        }
    }

    // MARK: - Запись на диск

    /// Мелкие куски сети пишутся блоками по 1 МиБ: три `write` на 2,5 МБ и один
    /// `fsync` на файл, а не полсотни мелких записей.
    func testBlobSinkWritesLargeBlocksAndSyncsOnce() throws {
        let url = root.appendingPathComponent("blob")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let sink = try BlobSink(url: url, bufferSize: 1 << 20) { _ in }
        let chunk = Data(repeating: 0x5A, count: 64 * 1024)
        for _ in 0..<40 { sink.write(chunk) }   // 2,5 МиБ кусками по 64 КБ
        let result = try sink.finish()

        XCTAssertEqual(result.bytes, 40 * 64 * 1024)
        let report = sink.report
        XCTAssertEqual(report.writes, 3, "2 полных блока по 1 МиБ и остаток")
        XCTAssertGreaterThanOrEqual(report.largestWrite, 1 << 20)
        XCTAssertEqual(report.syncs, 1, "fsync один раз на файл")
        XCTAssertEqual(report.bytes, result.bytes)
    }

    // MARK: - Сквозная загрузка из реестра

    /// Четыре слоя качаются один раз каждый, сумма сходится с манифестом, а
    /// прогресс называет проверку целостности и доходит до 100 %.
    func testPullDownloadsEachLayerOnceAndReportsFullVolume() async throws {
        let transport = BarrierTransport(blobs: [:], expectedArrivals: 4)
        let layerDatas = (1...4).map { Data(repeating: UInt8($0), count: 4096 * $0) }
        let config = ImageLayoutTests.configJSON(architecture: "arm64")
        let configDigest = SHA256.digest(of: config)
        let layerPairs = layerDatas.map { (SHA256.digest(of: $0), Int64($0.count)) }
        let manifest = ImageLayoutTests.manifestJSON(
            config: (configDigest, Int64(config.count)),
            layers: layerPairs
        )
        var blobs = [configDigest: config]
        for (data, pair) in zip(layerDatas, layerPairs) { blobs[pair.0] = data }
        transport.setup(blobs: blobs, manifest: manifest)

        let layout = ImageLayout(root: root)
        let box = SnapshotBox()
        let stored = try await RegistryClient(transport: transport)
            .pull(reference: "registry.example.test/app:1", into: layout) { box.append($0) }

        let totalBytes = Int64(config.count) + layerPairs.reduce(Int64(0)) { $0 + $1.1 }
        for pair in layerPairs {
            XCTAssertTrue(layout.hasBlob(pair.0), "слой \(pair.0) на месте")
            XCTAssertEqual(transport.downloadCount(for: pair.0), 1, "слой не качается дважды")
        }
        XCTAssertEqual(stored.sizeBytes, layout.imageSize(digest: stored.digest))

        let snapshots = box.snapshots
        XCTAssertEqual(snapshots.last?.downloadedBytes, totalBytes)
        XCTAssertEqual(snapshots.last?.totalBytes, totalBytes, "знаменатель — сумма манифеста")
        XCTAssertEqual(snapshots.last?.fraction, 1, "100 %, а не 99")
        XCTAssertTrue(snapshots.contains { $0.phase == .verifying })
        // Параллельность видна по снимкам: больше одного слоя в работе.
        XCTAssertTrue(
            snapshots.contains { $0.activeLayers > 1 },
            "загрузка должна идти параллельно, а не по одному слою"
        )
    }

    // MARK: - Слова интерфейса

    /// Медленная сеть называется словами через 30 с, а не превращается в
    /// «висит 15 минут».
    func testSlowNetworkHintAppearsAfterThirtySeconds() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var board = DownloadBoard()
        board.start(reference: "app:1", at: start)
        var slow = PullProgress(
            downloadedBytes: 1_000_000,
            totalBytes: 100_000_000,
            fraction: 0.01,
            layersDone: 0,
            layersKnown: 3,
            phase: .downloading,
            bytesPerSecond: 200_000,
            secondsRemaining: 400
        )
        slow.activeLayers = 2
        board.apply(slow, to: "app:1", at: start)

        let record = try XCTUnwrap(board.record("app:1"))
        XCTAssertNil(DownloadStatus.hint(record, at: start.addingTimeInterval(5)))
        XCTAssertEqual(
            ru(DownloadStatus.hint(record, at: start.addingTimeInterval(31))),
            "медленное соединение — возможно, мобильная сеть"
        )
        // Быстрое соединение снимает подсказку.
        var fast = slow
        fast.bytesPerSecond = 6_000_000
        board.apply(fast, to: "app:1", at: start.addingTimeInterval(40))
        XCTAssertNil(DownloadStatus.hint(board.record("app:1")!, at: start.addingTimeInterval(41)))
    }

    /// По завершении видно фактическое время и среднюю скорость.
    func testDoneSummaryShowsElapsedAndAverageSpeed() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var board = DownloadBoard()
        board.start(reference: "app:1", at: start)
        board.apply(
            PullProgress(
                downloadedBytes: 300_000_000,
                totalBytes: 300_000_000,
                fraction: 1,
                layersDone: 5,
                layersKnown: 5,
                phase: .registering
            ),
            to: "app:1",
            at: start.addingTimeInterval(100)
        )
        board.complete("app:1", at: start.addingTimeInterval(100))
        let record = try XCTUnwrap(board.record("app:1"))
        let summary = try XCTUnwrap(DownloadStatus.summary(record))
        let text = try XCTUnwrap(ru(summary))
        XCTAssertTrue(text.contains("за 1:40"), text)
        // 300 МБ за 100 с — это 2,9 МБ/с; цифра берётся из объёма и времени,
        // а не из последнего отсчёта скорости.
        XCTAssertTrue(text.contains("2.9 МБ/с"), text)
    }

    /// Застой называет этап: «застряло на этапе «проверка целостности»».
    func testStallNamesTheStage() {
        var record = ImageDownload(reference: "app:1", startedAt: Date(timeIntervalSince1970: 0))
        record.apply(
            PullProgress(downloadedBytes: 100, totalBytes: 100, fraction: 1, layersDone: 2, layersKnown: 2, phase: .verifying),
            at: Date(timeIntervalSince1970: 1)
        )
        let text = DownloadStatus.stallText(record, silence: 34)
        XCTAssertEqual(ru(text), "застряло на этапе «проверка целостности», прошло 34 с")
    }
}

/// Максимум увиденного: «сколько слоёв было в работе одновременно».
final class PeakBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func add(_ next: Int) {
        lock.lock()
        value = max(value, next)
        lock.unlock()
    }

    var peak: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// Реестр, который отдаёт слой только когда все одновременные загрузки дошли до
/// барьера: так параллельность проверяется, а не предполагается.
final class BarrierTransport: RegistryTransport, @unchecked Sendable {
    private let barriered: Bool
    private let lock = NSLock()
    private var blobs: [String: Data] = [:]
    private var manifest = Data()
    private var arrivals = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var downloads: [String: Int] = [:]
    private let expectedArrivals: Int

    init(blobs: [String: Data], expectedArrivals: Int) {
        self.blobs = blobs
        self.expectedArrivals = max(1, expectedArrivals)
        self.barriered = expectedArrivals > 0
    }

    func setup(blobs: [String: Data], manifest: Data) {
        lock.lock()
        self.blobs = blobs
        self.manifest = manifest
        lock.unlock()
    }

    func downloadCount(for digest: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return downloads[digest] ?? 0
    }

    /// Ждёт остальных участников окна (или две секунды — чтобы тест не висел).
    func waitForPeers() async {
        guard barriered else { return }
        let timer = Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.release()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            arrive(continuation)
        }
        timer.cancel()
    }

    /// Отмечает приход; последний участник будит всех. Синхронный helper —
    /// блокировку нельзя брать прямо в асинхронном контексте (Swift 6).
    private func arrive(_ continuation: CheckedContinuation<Void, Never>) {
        var release: [CheckedContinuation<Void, Never>] = []
        var resumeSelf = false
        lock.lock()
        arrivals += 1
        if arrivals >= expectedArrivals {
            release = waiters
            waiters.removeAll()
            resumeSelf = true
        } else {
            waiters.append(continuation)
        }
        lock.unlock()
        if resumeSelf { continuation.resume() }
        release.forEach { $0.resume() }
    }

    private func release() {
        lock.lock()
        let waiting = waiters
        waiters.removeAll()
        lock.unlock()
        waiting.forEach { $0.resume() }
    }

    private func manifestBody() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return manifest
    }

    private func blob(_ digest: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return blobs[digest]
    }

    private func countDownload(_ digest: String) {
        lock.lock()
        defer { lock.unlock() }
        downloads[digest, default: 0] += 1
    }

    func get(_ request: RegistryRequest) async throws -> RegistryResponse {
        let path = request.url.path
        if path.hasSuffix("/v2") || path == "/v2/" {
            return RegistryResponse(status: 200, headers: [:], body: Data())
        }
        if path.contains("/manifests/") {
            return RegistryResponse(
                status: 200,
                headers: ["Content-Type": "application/vnd.oci.image.manifest.v1+json"],
                body: manifestBody()
            )
        }
        if let digest = Self.digest(from: path), let data = blob(digest) {
            return RegistryResponse(status: 200, headers: [:], body: data)
        }
        return RegistryResponse(status: 404, headers: [:], body: Data())
    }

    func download(
        _ request: RegistryRequest,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> RegistryResponse {
        guard let digest = Self.digest(from: request.url.path) else {
            return RegistryResponse(status: 404, headers: [:], body: Data())
        }
        countDownload(digest)
        guard let data = blob(digest) else {
            return RegistryResponse(status: 404, headers: [:], body: Data())
        }
        await waitForPeers()
        // Куски как у сети — по 64 КБ.
        var offset = 0
        while offset < data.count {
            let end = min(offset + 64 * 1024, data.count)
            onChunk(data.subdata(in: offset..<end))
            offset = end
            await Task.yield()
        }
        return RegistryResponse(status: 200, headers: [:], body: Data())
    }

    private static func digest(from path: String) -> String? {
        guard let range = path.range(of: "/blobs/") else { return nil }
        let digest = String(path[range.upperBound...])
        return digest.isEmpty ? nil : digest
    }
}
