// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Транспорт движка, который отвечает только на перечисленные запросы.
/// Всё остальное — 404: так проверяется, что клиент спрашивает именно то, что
/// должен (`/images/{name}/json` после скачивания).
private struct ScreenedTransport: DockerTransport {
    var responses: [DockerRequest: DockerResponse]

    func send(_ request: DockerRequest) async throws -> DockerResponse {
        responses[request] ?? DockerResponse(status: 404, body: Data("not found".utf8))
    }
}

private func pullRequest() -> DockerRequest {
    DockerRequest(
        method: "POST",
        path: "/images/create",
        query: ["fromImage": "busybox", "tag": "latest", "platform": "linux/arm64"]
    )
}

private func inspectRequest(_ reference: String = "busybox:latest") -> DockerRequest {
    DockerRequest(method: "GET", path: "/images/\(reference)/json")
}

/// «Скачалось» подтверждает движок, а не код ответа `/images/create`.
///
/// Владелец видел прогресс на 1,5 % и мгновенное «готово», после чего контейнер
/// падал `500 RWLayer of container … is unexpectedly nil`: образ в списке есть, а
/// слоёв у него нет. Эти тесты держат правило: пока `GET /images/{name}/json` не
/// ответил 200, скачивание не считается успешным.
final class DockerImageVerificationTests: XCTestCase {
    func testPullIsConfirmedByEngineAfterwards() async throws {
        let transport = ScreenedTransport(responses: [
            pullRequest(): DockerResponse(status: 200, body: Data(#"{"status":"Pull complete"}"#.utf8)),
            inspectRequest(): DockerResponse(status: 200, body: Data(#"{"Id":"sha256:abc"}"#.utf8)),
        ])
        let client = DockerClient(transport: transport)
        try await client.pullImage(reference: "busybox:latest")
    }

    func testPullWithoutImageInEngineIsAFailure() async throws {
        // Демон ответил 200, но образа у него нет: «скачано» — ложь.
        let transport = ScreenedTransport(responses: [
            pullRequest(): DockerResponse(status: 200, body: Data(#"{"status":"Pull complete"}"#.utf8)),
        ])
        let client = DockerClient(transport: transport)
        do {
            try await client.pullImage(reference: "busybox:latest")
            XCTFail("образ, которого движок не видит, не может считаться скачанным")
        } catch let error as DockerClientError {
            guard case .imageNotUsable(let reference) = error else {
                return XCTFail("ожидали imageNotUsable, получили \(error)")
            }
            XCTAssertEqual(reference, "busybox:latest")
            XCTAssertTrue(error.description.contains("Перезагрузить образ"), error.description)
        }
    }

    func testUnpackErrorIsRecognisedInStream() async throws {
        // Docker 28 с containerd печатает ошибку распаковки строкой потока и
        // загрузку не отменяет — для клиента это не «готово».
        let body = Data(
            (#"{"status":"Loading layer"}"# + "\n"
                + #"{"status":"Error unpacking image busybox:latest: layer does not exist"}"# + "\n").utf8
        )
        let transport = ScreenedTransport(responses: [
            pullRequest(): DockerResponse(status: 200, body: body),
            inspectRequest(): DockerResponse(status: 200, body: Data(#"{"Id":"sha256:abc"}"#.utf8)),
        ])
        let client = DockerClient(transport: transport)
        do {
            try await client.pullImage(reference: "busybox:latest")
            XCTFail("ошибка распаковки должна быть отказом скачивания")
        } catch let error as DockerClientError {
            guard case .imageNotUsable = error else {
                return XCTFail("ожидали imageNotUsable, получили \(error)")
            }
        }
    }

    func testRWLayerErrorIsHumanText() {
        let raw = "Docker ответил 500: RWLayer of container 3f2b is unexpectedly nil"
        XCTAssertTrue(ContainerDiagnosis.isBrokenImage(raw))
        let text = ContainerDiagnosis.brokenImageExplanation(raw, image: "busybox:latest")
        XCTAssertEqual(
            text,
            "образ «busybox:latest» повреждён: Docker его видит, но слоёв для запуска нет. "
                + "Нажмите «Перезагрузить образ» — он скачается заново."
        )
    }

    func testMissingImageIsNotTheSameAsBrokenImage() {
        // «Нет образа» ведёт к предложению скачать, «образ повреждён» — к
        // перезагрузке. Смешать их значит предложить скачать то, что уже есть.
        XCTAssertFalse(ContainerDiagnosis.isBrokenImage("No such image: busybox:latest"))
        XCTAssertFalse(ContainerDiagnosis.isBrokenImage("движок ответил 404: no such image"))
    }
}

/// Отметки «качаем»: переживают перезапуск приложения, чтобы недокачанный образ
/// назывался «прервано», а не «скачано».
final class PullMarkerTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-marker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testMarkerSurvivesAndIsCleared() throws {
        let layout = ImageLayout(root: root)
        try layout.prepare()
        XCTAssertEqual(layout.pendingPulls(), [])

        layout.markPull("nginx:alpine")
        XCTAssertEqual(layout.pendingPulls(), ["nginx:alpine"])

        // Второй экземпляр — как после перезапуска приложения: тот же каталог.
        let afterRestart = ImageLayout(root: root)
        XCTAssertEqual(afterRestart.pendingPulls(), ["nginx:alpine"])

        afterRestart.clearPull("nginx:alpine")
        XCTAssertEqual(layout.pendingPulls(), [])
    }

    func testMarkersOfDifferentImagesDoNotInterfere() throws {
        let layout = ImageLayout(root: root)
        layout.markPull("registry.example.test/nginx:alpine")
        layout.markPull("busybox:latest")
        XCTAssertEqual(
            layout.pendingPulls(),
            ["busybox:latest", "registry.example.test/nginx:alpine"]
        )
        layout.clearPull("busybox:latest")
        XCTAssertEqual(layout.pendingPulls(), ["registry.example.test/nginx:alpine"])
    }

    func testIndexIsNotWrittenUntilEveryLayerIsOnDisk() throws {
        // Половина слоя на диске — не образ: индекс не пишется, иначе после
        // перезапуска список сказал бы «скачано» про недокачанное.
        let layout = ImageLayout(root: root)
        try layout.prepare()
        let layer = Data(repeating: 0x11, count: 64)
        let full = SHA256.digest(of: layer)
        // Урезанный файл лежит под именем полного digest — так выглядит обрыв
        // связи: имя есть, содержимого не хватает.
        try Data(layer.prefix(16)).write(to: try layout.blobURL(for: full))
        XCTAssertEqual(layout.blobSize(full), 16, "урезанный слой лежит на диске")
        XCTAssertTrue(try layout.images().isEmpty, "индекс не должен появиться без всех слоёв")
    }
}

/// Зависание загрузки: застывший процент — это тишина сервера, а не «всё».
final class PullStallTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testNoMessageWhileBytesFlow() {
        let stall = PullStall(lastChange: start)
        XCTAssertNil(stall.message(at: start.addingTimeInterval(5)))
        XCTAssertFalse(stall.isStalled(at: start.addingTimeInterval(PullStall.defaultLimit - 1)))
    }

    func testSilenceLongerThanLimitIsNamed() {
        let stall = PullStall(lastChange: start)
        let now = start.addingTimeInterval(PullStall.defaultLimit + 25)
        XCTAssertTrue(stall.isStalled(at: now))
        XCTAssertEqual(stall.message(at: now), "нет данных от сервера, ждём 45 с")
    }

    func testSilenceIsNeverNegative() {
        let stall = PullStall(lastChange: start)
        XCTAssertEqual(stall.silence(at: start.addingTimeInterval(-30)), 0)
    }
}

/// Проценты для маленького образа — шум: 2 МБ проходят за доли секунды, и
/// «1,5 %» мелькает как сбой (жалоба владельца 13.12).
final class PullPercentVisibilityTests: XCTestCase {
    func testSmallImageDoesNotFlashPercentages() {
        let small = PullProgress(
            downloadedBytes: 32_768,
            totalBytes: 1_915_390,
            fraction: 0.017,
            phase: .downloading
        )
        XCTAssertTrue(small.hasBytes)
        XCTAssertFalse(small.showsPercent, "на 1,5 % маленького образа процент не показываем")
    }

    func testLargeImageShowsPercentages() {
        let large = PullProgress(
            downloadedBytes: 60 << 20,
            totalBytes: 120 << 20,
            fraction: 0.5,
            phase: .downloading
        )
        XCTAssertTrue(large.showsPercent)
    }
}

/// Один образ — одна строка: хранилище и движок сводятся по digest.
final class ImageCatalogDeduplicationTests: XCTestCase {
    private let digest = "sha256:" + String(repeating: "ab", count: 32)

    private func stored(_ reference: String) -> StoredImage {
        StoredImage(
            reference: reference,
            digest: digest,
            sizeBytes: 1024,
            platform: "linux/arm64",
            downloadedAt: Date(timeIntervalSince1970: 0),
            sourceRegistry: "registry-1.docker.io"
        )
    }

    func testSameImageFromTwoSourcesIsOneRow() {
        // Демон знает образ под полным именем, хранилище — под коротким:
        // раньше это были две строки в списке.
        let engine = ImageSummary(
            id: "sha256:engine",
            repoTags: ["docker.io/library/nginx:alpine"],
            sizeBytes: 1024,
            repoDigests: ["nginx@\(digest)"]
        )
        let merged = ImageCatalog.merge(stored: [stored("nginx:alpine")], engine: [engine])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.id, "sha256:engine")
    }

    func testStoredImageWithoutEngineRowIsAddedOnce() {
        let merged = ImageCatalog.merge(
            stored: [stored("nginx:alpine"), stored("nginx:alpine")],
            engine: []
        )
        XCTAssertEqual(merged.count, 1, "дубли в хранилище не должны давать две строки")
        XCTAssertEqual(merged.first?.id, "oci:\(digest)")
        XCTAssertTrue(ImageCatalog.isStoredID(merged[0].id))
    }

    func testThreeStagesAreDistinct() {
        let engine = [ImageSummary(id: "sha256:engine", repoTags: ["nginx:alpine"], sizeBytes: 1)]
        XCTAssertEqual(
            ImageCatalog.stage(reference: "nginx:alpine", engine: engine),
            .ready
        )
        XCTAssertEqual(
            ImageCatalog.stage(reference: "nginx:alpine", engine: []),
            .stored
        )
        XCTAssertEqual(
            ImageCatalog.stage(
                reference: "nginx:alpine",
                engine: engine,
                downloading: ["nginx:alpine"]
            ),
            .downloading,
            "идущая загрузка важнее того, что уже есть в движке"
        )
    }

    func testStageMatchesByDigestWhenTagIsUnknown() {
        // Демон отдал образ без RepoTags (сборка без тега) — узнать его можно
        // только по digest.
        let engine = [ImageSummary(id: "sha256:engine", repoTags: [], sizeBytes: 1, repoDigests: ["x@\(digest)"])]
        XCTAssertEqual(
            ImageCatalog.stage(reference: "nginx:alpine", digest: digest, engine: engine),
            .ready
        )
    }
}
