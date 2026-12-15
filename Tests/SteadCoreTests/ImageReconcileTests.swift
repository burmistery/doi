// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Сверка iPhone↔docker, очередь отложенных удалений и правило журнала
/// «removed from the iPhone» (`t_71caa17a`).
final class ImageReconcileTests: XCTestCase {
    private func stored(_ reference: String, digest: String = "sha256:aaa") -> StoredImage {
        StoredImage(
            reference: reference,
            digest: digest,
            sizeBytes: 10,
            platform: "linux/arm64",
            downloadedAt: Date(timeIntervalSince1970: 0),
            sourceRegistry: "registry-1.docker.io"
        )
    }

    private func engine(_ id: String, tags: [String], digests: [String] = []) -> ImageSummary {
        ImageSummary(
            id: id,
            repoTags: tags,
            sizeBytes: 10,
            repoDigests: digests,
            inStore: false,
            inDocker: true
        )
    }

    /// nginx остался только в docker (удалён на iPhone) → удалить из движка;
    /// образ из хранилища, которого нет в движке, → импортировать.
    func testReconcileRemovesExtraEngineImageAndQueuesMissingStoreImage() {
        let plan = ImageReconcile.plan(
            stored: [stored("nginx:alpine"), stored("redis:7")],
            engine: [
                engine("sha256:1", tags: ["docker.io/library/nginx:alpine"]),
                engine("sha256:2", tags: ["docker.io/library/nginx:alpine"]),
                engine("sha256:3", tags: ["docker.io/library/codercom/code-server:latest"]),
            ]
        )
        XCTAssertEqual(plan.imagesToRemove.map(\.id), ["sha256:3"])
        XCTAssertEqual(plan.referencesToImport, ["redis:7"])
    }

    /// Совпавший образ не импортируется и не удаляется; общий digest не мешает.
    func testReconcileNoopWhenBothSidesMatch() {
        let plan = ImageReconcile.plan(
            stored: [stored("nginx:alpine", digest: "sha256:xxx")],
            engine: [engine("sha256:1", tags: ["docker.io/library/nginx:alpine"], digests: ["sha256:xxx"])],
            liveDigests: ["docker.io/library/nginx:alpine": ["sha256:xxx"]]
        )
        XCTAssertTrue(plan.isEmpty)
    }

    /// Отложенно удаляемый образ не встаёт в импорт, пока очередь не выполнена.
    func testReconcileSkipsPendingDeletion() {
        let plan = ImageReconcile.plan(
            stored: [stored("nginx:alpine")],
            engine: [],
            pendingDeletions: ["docker.io/library/nginx:alpine"]
        )
        XCTAssertTrue(plan.referencesToImport.isEmpty)
    }

    /// Очередь удалений переживает перезапуск: запись читается новым экземпляром
    /// и снимается после фактического удаления из движка.
    func testPendingDeletionsPersistAcrossInstances() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-pending-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = PendingImageDeletions(storeRoot: root)
        XCTAssertEqual(queue.load(), [])

        try queue.add(PendingImageDeletion(
            reference: "nginx:alpine",
            engineID: "sha256:9566ac",
            repoTags: ["docker.io/library/nginx:alpine"]
        ))
        try queue.add(PendingImageDeletion(reference: "nginx:alpine", engineID: "sha256:new"))
        let reopened = PendingImageDeletions(storeRoot: root)
        let loaded = reopened.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.reference, "nginx:alpine")
        XCTAssertEqual(loaded.first?.engineID, "sha256:new")

        try reopened.remove(reference: "docker.io/library/nginx:alpine")
        XCTAssertEqual(PendingImageDeletions(storeRoot: root).load(), [])
    }

    /// -1005 (соединение потеряно) → удаление в очередь, а не ошибка;
    /// движок не готов → очередь при любой ошибке.
    func testConnectionLostQueuesDeletion() {
        let lost = URLError(.networkConnectionLost)
        XCTAssertEqual((lost as NSError).code, NSURLErrorNetworkConnectionLost)
        XCTAssertTrue(ImageDeletionRules.isEngineUnavailable(lost))
        XCTAssertTrue(ImageDeletionRules.shouldQueue(engineReady: true, error: lost))
        XCTAssertTrue(ImageDeletionRules.shouldQueue(engineReady: false, error: nil))
        XCTAssertFalse(ImageDeletionRules.isEngineUnavailable(DockerClientError.unexpectedStatus(code: 409, message: "in use")))
        XCTAssertFalse(ImageDeletionRules.shouldQueue(engineReady: true, error: DockerClientError.unexpectedStatus(code: 409, message: "in use")))
    }

    /// Журнал «removed from the iPhone» — только когда хранилище очищено и
    /// движок подтвердил удаление.
    func testRemovedFromPhoneLoggedOnlyAfterBoth() {
        XCTAssertTrue(ImageDeletionRules.logsRemovedFromPhone(storeRemoved: true, engineRemoved: true))
        XCTAssertFalse(ImageDeletionRules.logsRemovedFromPhone(storeRemoved: true, engineRemoved: false))
        XCTAssertFalse(ImageDeletionRules.logsRemovedFromPhone(storeRemoved: false, engineRemoved: true))
    }
}
