// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Список образов = всё, что реально доступно (`t_7d63356c`).
///
/// Два источника: хранилище iPhone (OCI) и ответ движка `/images/json`. Строка
/// одна на образ даже при совпадении по digest, и у неё два признака — «в
/// хранилище» и/или «в Docker». Образ, попавший в Docker мимо приложения
/// (`memos` через контейнер, `docker build`, прошлые версии), обязан быть в
/// списке: раньше он не показывался вовсе.
final class ImageRowTests: XCTestCase {
    private func stored(_ reference: String, digest: String) -> StoredImage {
        StoredImage(
            reference: reference,
            digest: digest,
            sizeBytes: 12_000_000,
            platform: "linux/arm64",
            downloadedAt: Date(timeIntervalSince1970: 0),
            sourceRegistry: "registry-1.docker.io"
        )
    }

    private func engine(
        id: String,
        tags: [String],
        digests: [String] = [],
        size: Int64 = 12_000_000
    ) -> ImageSummary {
        ImageSummary(id: id, repoTags: tags, sizeBytes: size, repoDigests: digests)
    }

    /// Ответ `/images/json` с висячим образом (`RepoTags: null`) читается
    /// целиком. Раньше строгое чтение валило весь список — и в разделе
    /// «Образы» не появлялся ни один образ движка, включая `memos`.
    func testDanglingImageDoesNotBreakTheEngineList() throws {
        let json = Data(
            #"""
            [
              {"Id":"sha256:aaa","RepoTags":["memos:latest"],"RepoDigests":["memos@sha256:1111"],"Size":123},
              {"Id":"sha256:bbb","RepoTags":null,"RepoDigests":null,"Size":456},
              {"Id":"sha256:ccc"}
            ]
            """#.utf8
        )
        let rows = try JSONDecoder().decode([ImageSummary].self, from: json)

        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0].repoTags, ["memos:latest"])
        XCTAssertEqual(rows[0].manifestDigests, ["sha256:1111"])
        XCTAssertEqual(rows[1].repoTags, [], "образ без тегов — строка без имени, а не ошибка чтения")
        XCTAssertEqual(rows[2].sizeBytes, 0)
        // Всё, что пришло от движка, — «в Docker» и не «в хранилище».
        XCTAssertTrue(rows.allSatisfy { $0.inDocker && !$0.inStore })
    }

    /// Образ только в Docker: именно случай `memos`, загруженного контейнером.
    func testDockerOnlyImageIsListed() {
        let rows = ImageCatalog.merge(
            stored: [],
            engine: [engine(id: "sha256:aaa", tags: ["memos:latest"], digests: ["memos@sha256:1111"])]
        )

        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.repoTags, ["memos:latest"])
        XCTAssertEqual(rows.first?.inDocker, true)
        XCTAssertEqual(rows.first?.inStore, false)
    }

    /// Образ в двух местах — одна строка с двумя признаками, сведённая по digest.
    func testSameDigestIsOneRowWithBothMarks() {
        let rows = ImageCatalog.merge(
            stored: [stored("memos:latest", digest: "sha256:1111")],
            engine: [engine(id: "sha256:aaa", tags: ["memos:latest"], digests: ["memos@sha256:1111"])]
        )

        XCTAssertEqual(rows.count, 1, "дубля того же образа быть не должно")
        XCTAssertEqual(rows.first?.id, "sha256:aaa", "id остаётся движковым: удалять нужно по нему")
        XCTAssertEqual(rows.first?.inStore, true)
        XCTAssertEqual(rows.first?.inDocker, true)
    }

    /// Совпадение по digest, а не по имени: переименованный в движке образ всё
    /// равно тот же самый.
    func testDigestMergeWorksAcrossDifferentTags() {
        let rows = ImageCatalog.merge(
            stored: [stored("excalidraw/excalidraw:latest", digest: "sha256:2222")],
            engine: [engine(id: "sha256:bbb", tags: ["excalidraw:local"], digests: ["excalidraw@sha256:2222"])]
        )

        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.inStore, true)
        XCTAssertEqual(rows.first?.inDocker, true)
        XCTAssertTrue(rows.first?.repoTags.contains("excalidraw/excalidraw:latest") ?? false)
    }

    /// Образ только в хранилище iPhone: строка с id `oci:<digest>`, по нему и
    /// удаляют — локально, без движка.
    func testStoredOnlyRowKeepsOciID() {
        let rows = ImageCatalog.merge(
            stored: [stored("nginx:alpine", digest: "sha256:3333")],
            engine: []
        )

        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.id, "oci:sha256:3333")
        XCTAssertTrue(ImageCatalog.isStoredID(rows.first?.id ?? ""))
        XCTAssertEqual(rows.first?.inStore, true)
        XCTAssertEqual(rows.first?.inDocker, false)
    }

    /// Разные образы остаются разными строками: сводим по digest, а не «всё в
    /// одну кучу».
    func testDifferentDigestsStayDifferentRows() {
        let rows = ImageCatalog.merge(
            stored: [stored("nginx:alpine", digest: "sha256:4444")],
            engine: [engine(id: "sha256:ccc", tags: ["redis:7"], digests: ["redis@sha256:5555"])]
        )

        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.filter { $0.inDocker }.count, 1)
        XCTAssertEqual(rows.filter { $0.inStore }.count, 1)
    }

    /// Повтор того же образа в индексе хранилища не плодит строк.
    func testDuplicateStoredEntriesDoNotDuplicateRows() {
        let rows = ImageCatalog.merge(
            stored: [
                stored("nginx:alpine", digest: "sha256:6666"),
                stored("nginx:alpine", digest: "sha256:6666"),
            ],
            engine: []
        )

        XCTAssertEqual(rows.count, 1)
    }
}
