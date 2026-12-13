// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Удаление образа: локально без движка, в очередь при выключенном Docker,
/// отказ при занятом образе и человеческий текст ошибки вместо
/// «The network connection was lost».
final class ImageRemovalTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-removal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func image(_ id: String, tags: [String]) -> ImageSummary {
        ImageSummary(id: id, repoTags: tags, sizeBytes: 0)
    }

    // MARK: - Хранилище iPhone: удаление без движка

    /// Образ, скачанный на iPhone, удаляется локально — сеть и движок не нужны.
    func testStoredImageIsRemovedLocallyWithoutEngine() throws {
        let plan = ImageRemovalRules.plan(
            image: image("oci:sha256:abc", tags: ["alpine:3.20"]),
            storedReferences: ["alpine:3.20"],
            containersUsing: [],
            engineReady: false
        )
        XCTAssertEqual(plan, .local(reference: "alpine:3.20"))
    }

    /// Тот же путь целиком: план говорит «локально», а хранилище после удаления
    /// пустое — ни записи в индексе, ни блобов.
    func testLocalRemovalLeavesNothingInStore() throws {
        let layout = ImageLayout(root: root.appendingPathComponent("oci", isDirectory: true))
        let layer = Data("layer".utf8)
        let layerDigest = try layout.storeBlob(layer)
        let manifest = ImageLayoutTests.manifestJSON(
            config: (layerDigest, Int64(layer.count)),
            layers: []
        )
        let digest = try layout.storeBlob(manifest)
        try layout.addImage(
            OCIDescriptor(
                mediaType: "application/vnd.oci.image.manifest.v1+json",
                digest: digest,
                size: Int64(manifest.count),
                annotations: [ImageLayout.referenceAnnotation: "alpine:3.20"]
            )
        )
        let catalog = ImageCatalog(storeRoot: root)
        let stored = try catalog.load()
        XCTAssertEqual(stored.map(\.reference), ["alpine:3.20"])

        // Движка нет вовсе — план всё равно велит удалять на месте.
        let plan = ImageRemovalRules.plan(
            image: image("oci:\(digest)", tags: ["alpine:3.20"]),
            storedReferences: Set(stored.map(\.reference)),
            containersUsing: [],
            engineReady: false
        )
        guard case .local(let reference) = plan else {
            return XCTFail("ожидали локальное удаление, а не \(plan)")
        }
        try layout.removeImage(reference: reference)

        XCTAssertEqual(try catalog.load(), [])
        XCTAssertFalse(layout.hasBlob(digest))
        XCTAssertFalse(layout.hasBlob(layerDigest))
    }

    // MARK: - Docker выключен: очередь вместо сетевой ошибки

    func testEngineImageIsQueuedWhenEngineIsDown() {
        let plan = ImageRemovalRules.plan(
            image: image("sha256:ffff", tags: ["nginx:1.27"]),
            storedReferences: [],
            containersUsing: [],
            engineReady: false
        )
        XCTAssertEqual(plan, .queued(reference: "nginx:1.27", storedReference: nil))
    }

    /// Образ есть и на iPhone, и в движке: локальная копия уходит сразу, движок
    /// получает задание на старт.
    func testImageInBothPlacesIsRemovedLocallyAndQueued() {
        let plan = ImageRemovalRules.plan(
            image: image("sha256:ffff", tags: ["nginx:1.27"]),
            storedReferences: ["nginx:1.27"],
            containersUsing: [],
            engineReady: false
        )
        XCTAssertEqual(plan, .queued(reference: "nginx:1.27", storedReference: "nginx:1.27"))
    }

    /// Задание без тега (образ `<none>`) ставится по id: другого имени у него нет.
    func testUntaggedEngineImageIsQueuedByID() {
        let plan = ImageRemovalRules.plan(
            image: image("sha256:ffff", tags: []),
            storedReferences: [],
            containersUsing: [],
            engineReady: false
        )
        XCTAssertEqual(plan, .queued(reference: "sha256:ffff", storedReference: nil))
    }

    func testEngineImageIsRemovedWhenEngineIsReady() {
        let plan = ImageRemovalRules.plan(
            image: image("sha256:ffff", tags: ["nginx:1.27"]),
            storedReferences: [],
            containersUsing: [],
            engineReady: true
        )
        XCTAssertEqual(plan, .engine(id: "sha256:ffff", storedReference: nil))
    }

    /// Строка идущей загрузки — не образ: её просто убираем из списка, движок и
    /// хранилище не трогаем.
    func testDownloadingRowIsDroppedWithoutEngine() {
        for id in ["downloading-1", "pending-2"] {
            XCTAssertEqual(
                ImageRemovalRules.plan(
                    image: image(id, tags: ["busybox:1.36"]),
                    storedReferences: ["busybox:1.36"],
                    containersUsing: [],
                    engineReady: false
                ),
                .dropRow
            )
        }
    }

    // MARK: - Занятый образ

    func testRefusesWhenContainerUsesImage() {
        let plan = ImageRemovalRules.plan(
            image: image("sha256:ffff", tags: ["nginx:1.27"]),
            storedReferences: [],
            containersUsing: ["web"],
            engineReady: true
        )
        guard case .refused(let reason) = plan else {
            return XCTFail("ожидали отказ, а не \(plan)")
        }
        XCTAssertTrue(reason.contains("web"), "причина обязана называть контейнер: \(reason)")
        XCTAssertTrue(reason.lowercased().contains("контейнер"), reason)
    }

    func testRefusalNamesEveryContainer() {
        let text = ImageRemovalRules.refusal(containers: ["web", "db", "cache"])
        for name in ["web", "db", "cache"] {
            XCTAssertTrue(text.contains(name), "«\(name)» не упомянут: \(text)")
        }
        XCTAssertTrue(text.contains("3"), text)
    }

    /// Отказ важнее всего остального: даже скачанный на iPhone образ, который
    /// держит контейнер, не удаляется.
    func testRefusalBeatsLocalRemoval() {
        let plan = ImageRemovalRules.plan(
            image: image("oci:sha256:abc", tags: ["alpine:3.20"]),
            storedReferences: ["alpine:3.20"],
            containersUsing: ["web"],
            engineReady: false
        )
        guard case .refused = plan else {
            return XCTFail("ожидали отказ, а не \(plan)")
        }
    }

    // MARK: - Человеческий текст ошибки

    func testNetworkErrorIsNotShownToHuman() {
        let error = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorNetworkConnectionLost,
            userInfo: [NSLocalizedDescriptionKey: "The network connection was lost."]
        )
        let text = ImageRemovalRules.reason(for: error)
        XCTAssertFalse(text.lowercased().contains("network"), text)
        XCTAssertFalse(text.lowercased().contains("connection"), text)
        XCTAssertTrue(text.contains("Docker не отвечает"), text)
    }

    func testSilentEngineIsReportedAsNotAnswering() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        XCTAssertTrue(ImageRemovalRules.reason(for: error).contains("Docker не отвечает"))
    }

    func testBusyImageAnswerFromDockerIsExplained() {
        let error = DockerClientError.unexpectedStatus(
            code: 409,
            message: "conflict: unable to delete 0123 (cannot be forced) - image is being used by running container 4567"
        )
        let text = ImageRemovalRules.reason(for: error)
        XCTAssertTrue(text.contains("контейнер"), text)
        XCTAssertFalse(text.contains("409"), text)
    }

    func testMissingImageIsNotAnError() {
        let error = DockerClientError.unexpectedStatus(code: 404, message: "No such image: nginx:1.27")
        XCTAssertTrue(ImageRemovalRules.isAlreadyGone(error))
        XCTAssertFalse(ImageRemovalRules.isAlreadyGone(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
    }

    func testQueuedNoteIsHonest() {
        let text = ImageRemovalRules.queuedNote(reference: "nginx:1.27")
        XCTAssertTrue(text.contains("Docker не запущен"), text)
        XCTAssertTrue(text.contains("после запуска"), text)
        XCTAssertTrue(text.contains("nginx:1.27"), text)
    }

    // MARK: - Очередь удаления

    func testQueueSurvivesRestart() {
        let url = root.appendingPathComponent("pending-removals.json")
        let queue = ImageRemovalQueue(url: url)
        queue.add("nginx:1.27")
        queue.add("redis:7")

        // Новый экземпляр — как после перезапуска приложения.
        XCTAssertEqual(ImageRemovalQueue(url: url).load(), ["nginx:1.27", "redis:7"])
    }

    func testQueueDoesNotDuplicate() {
        let queue = ImageRemovalQueue(url: root.appendingPathComponent("pending-removals.json"))
        queue.add("nginx:1.27")
        queue.add("nginx:1.27")
        XCTAssertEqual(queue.load(), ["nginx:1.27"])
    }

    func testQueueWithoutFileIsEmpty() {
        let queue = ImageRemovalQueue(url: root.appendingPathComponent("missing.json"))
        XCTAssertEqual(queue.load(), [])
    }

    /// Битый файл очереди не должен залипать навсегда: читаем как «пусто» и
    /// перезаписываем при следующем добавлении.
    func testCorruptedQueueIsTreatedAsEmpty() throws {
        let url = root.appendingPathComponent("pending-removals.json")
        try Data("не json".utf8).write(to: url)
        let queue = ImageRemovalQueue(url: url)
        XCTAssertEqual(queue.load(), [])
        queue.add("nginx:1.27")
        XCTAssertEqual(queue.load(), ["nginx:1.27"])
    }
}
