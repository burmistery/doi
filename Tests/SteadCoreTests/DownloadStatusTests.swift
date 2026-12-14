// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Статусы скачивания образа — одна модель на всё приложение (`t_7d63356c`).
///
/// Владелец начал качать `excalidraw` и две минуты не видел ничего: обратной
/// связи не было ни в строке списка, ни в блоке прогресса. Здесь проверяется,
/// что слова есть с первого мига и дальше идут по шагам: манифест → слои с
/// байтами → распаковка → сохранение → готов, а тишина и отказ называются
/// вслух.
final class DownloadStatusTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    /// Текст сообщения ядра по-русски: ядро отдаёт ключ и аргументы, слова
    /// выбирает приложение.
    private func ru(_ message: LocalizedMessage?) -> String? {
        guard let message else { return nil }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    /// Строка «фактов» ровно так, как её собирает приложение: части через « · ».
    private func factsText(_ download: ImageDownload) -> String {
        DownloadStatus.facts(download).map { ru($0) ?? "" }.joined(separator: " · ")
    }

    private func record(
        state: ImageDownload.State = .running,
        progress: PullProgress? = nil,
        message: LocalizedMessage? = nil
    ) -> ImageDownload {
        ImageDownload(
            reference: "excalidraw/excalidraw:latest",
            startedAt: base,
            state: state,
            progress: progress,
            message: message
        )
    }

    private func layers(
        phase: PullProgress.Phase,
        downloaded: Int64 = 0,
        total: Int64 = 0,
        done: Int = 0,
        known: Int = 0
    ) -> PullProgress {
        PullProgress(
            downloadedBytes: downloaded,
            totalBytes: total,
            fraction: total > 0 ? Double(downloaded) / Double(total) : 0,
            layersDone: done,
            layersKnown: known,
            phase: phase
        )
    }

    /// Первая секунда после нажатия «Скачать»: строка уже говорит, что делает.
    func testStatusExistsBeforeAnyAnswerFromRegistry() {
        XCTAssertEqual(ru(DownloadStatus.short(record())), "получаю манифест…")
        XCTAssertEqual(
            ru(DownloadStatus.short(record(progress: layers(phase: .starting)))),
            "получаю манифест…"
        )
        XCTAssertEqual(ru(DownloadStatus.detail(record())), "получаю манифест…")
    }

    /// Строка и статус появляются в тот же миг, а не «когда придут байты»:
    /// `start` — это и есть появление строки в списке, задержки между ними нет.
    func testRowAndStatusAppearOnStart() {
        var board = DownloadBoard()
        board.start(reference: "excalidraw/excalidraw:latest", at: base)

        let row = board.rows(present: []).first
        XCTAssertNotNil(row, "строка списка появляется сразу")
        XCTAssertEqual(row?.id, "downloading-excalidraw/excalidraw:latest")
        let record = board.record("excalidraw/excalidraw:latest")
        XCTAssertNotNil(record)
        XCTAssertEqual(record.map { ru(DownloadStatus.short($0)) }, "получаю манифест…")
    }

    /// Манифест долго не приходит — так и говорим, а не молчим.
    func testLongManifestSilenceIsNamedWait() {
        var board = DownloadBoard()
        board.start(reference: "excalidraw/excalidraw:latest", at: base)
        board.tick(now: base.addingTimeInterval(11))

        let stalled = board.record("excalidraw/excalidraw:latest")!
        XCTAssertEqual(stalled.state, .stalled)
        XCTAssertEqual(ru(DownloadStatus.short(stalled)), "нет ответа от registry, ждём")
        XCTAssertEqual(ru(DownloadStatus.detail(stalled)), "нет ответа от registry, ждём")
        // Загрузка жива: отменять её рано, «Отмена» доступна всё время.
        XCTAssertTrue(stalled.isRunning)
    }

    /// Тишина уже после манифеста — это «нет данных», а не «нет ответа».
    func testSilenceAfterManifestIsDataWait() {
        var board = DownloadBoard()
        board.start(reference: "nginx:alpine", at: base)
        board.apply(
            layers(phase: .downloading, downloaded: 1024, total: 4096, done: 0, known: 1),
            to: "nginx:alpine",
            at: base
        )
        board.tick(now: base.addingTimeInterval(11))

        XCTAssertEqual(ru(DownloadStatus.short(board.record("nginx:alpine")!)), "нет данных, ждём")
    }

    /// Байты идут: «слой N из M — X из Y МБ», как просил владелец.
    func testDownloadingShowsLayerAndBytes() {
        let progress = layers(
            phase: .downloading,
            downloaded: 5 * 1024 * 1024,
            total: 10 * 1024 * 1024,
            done: 1,
            known: 3
        )
        XCTAssertEqual(
            ru(DownloadStatus.short(record(progress: progress))),
            "скачивается слой 2 из 3 — 5.0 МБ из 10 МБ"
        )
        XCTAssertEqual(ru(DownloadStatus.detail(record(progress: progress))), "скачивается слой 2 из 3")
        XCTAssertEqual(
            factsText(record(progress: progress)),
            "скачано 5.0 МБ из 10 МБ · слоёв 1 из 3"
        )
    }

    /// Слои скачаны: проценты больше не честные, говорим словами.
    func testUnpackingAndSavingHaveTheirOwnWords() {
        XCTAssertEqual(
            ru(DownloadStatus.short(record(progress: layers(phase: .extracting, done: 2, known: 3)))),
            "распаковка"
        )
        XCTAssertEqual(
            ru(DownloadStatus.detail(record(progress: layers(phase: .extracting, done: 2, known: 3)))),
            "распаковка слоя 3 из 3"
        )
        XCTAssertEqual(
            ru(DownloadStatus.short(record(progress: layers(phase: .registering, downloaded: 4096, total: 4096)))),
            "сохранение"
        )
    }

    /// Проверка целостности — отдельный этап, а скорость и остаток видны, пока
    /// идут байты. На паузе оценка снимается, а не висит вчерашним числом
    /// (`t_6d0e7bb4`).
    func testDigestStageAndTransferEstimate() {
        let verifying = layers(phase: .verifying, downloaded: 4096, total: 4096, done: 1, known: 1)
        XCTAssertEqual(ru(DownloadStatus.short(record(progress: verifying))), "проверка целостности")
        // Байты получены — 100 %, а не 99: этап назван словами, а не застывшей полосой.
        XCTAssertEqual(
            ru(DownloadStatus.detail(record(progress: verifying))),
            "100 % скачано — проверяю целостность (1 из 1)"
        )
        XCTAssertEqual(DownloadStatus.percent(record(progress: verifying)), "100 %")

        var moving = layers(phase: .downloading, downloaded: 3_000_000, total: 10_000_000, done: 1, known: 4)
        moving.bytesPerSecond = 1_500_000
        moving.secondsRemaining = 5
        let facts = factsText(record(progress: moving))
        XCTAssertTrue(facts.contains("скачано 2.9 МБ из 9.5 МБ"), facts)
        XCTAssertTrue(facts.contains("1.4 МБ/с"), facts)
        XCTAssertTrue(facts.contains("осталось ~5 с"), facts)

        // Пауза в сети: скорости нет, остатка тоже — «нет данных, ждём» в строке.
        moving.bytesPerSecond = 0
        moving.secondsRemaining = nil
        XCTAssertFalse(factsText(record(progress: moving)).contains("осталось"))

        XCTAssertEqual(ru(DownloadStatus.remaining(95)), "~1 мин")
        XCTAssertEqual(ru(DownloadStatus.remaining(3700)), "~1 ч 1 мин")
    }

    /// Конец загрузки виден: «готов», и только потом сообщение уходит.
    func testDoneIsVisible() {
        var board = DownloadBoard()
        board.start(reference: "nginx:alpine", at: base)
        board.apply(
            layers(phase: .registering, downloaded: 4096, total: 4096, done: 1, known: 1),
            to: "nginx:alpine",
            at: base
        )
        board.complete("nginx:alpine", at: base)

        let done = board.record("nginx:alpine")!
        XCTAssertEqual(done.state, .done)
        XCTAssertEqual(ru(DownloadStatus.short(done)), "готов")
        XCTAssertFalse(done.isRunning)
        // Образ уже настоящей строкой в списке — дубля «скачивается» нет.
        XCTAssertTrue(board.rows(present: []).isEmpty)
    }

    /// Отказ мгновенный — статус с причиной, а не пустота.
    func testFailureShowsReason() {
        var board = DownloadBoard()
        board.start(reference: "memos:latest", at: base)
        // Причина — ответ Docker как есть: подстановка без слов.
        board.fail(
            "memos:latest",
            message: LocalizedMessage("core.text.as.is", .text("нет места на телефоне")),
            at: base
        )

        let failed = board.record("memos:latest")!
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(ru(DownloadStatus.short(failed)), "ошибка")
        XCTAssertEqual(ru(failed.failure), "нет места на телефоне")
    }

    /// Перезапуск интерфейса не оставляет «готов» из прошлого запуска и не
    /// теряет идущую загрузку: она становится «прервано» с прогрессом.
    func testRelaunchDropsDoneAndInterruptsRunning() {
        var board = DownloadBoard()
        board.start(reference: "nginx:alpine", at: base)
        board.apply(layers(phase: .downloading, downloaded: 1024, total: 4096), to: "nginx:alpine", at: base)
        board.start(reference: "redis:7", at: base)
        board.complete("redis:7", at: base)

        board.restoreAfterRelaunch()
        XCTAssertNil(board.record("redis:7"), "«готов» из прошлого запуска — сообщение ни о чём")
        XCTAssertEqual(board.record("nginx:alpine")?.state, .interrupted)
        XCTAssertTrue(board.record("nginx:alpine")!.canResume)
        XCTAssertEqual(
            ru(board.record("nginx:alpine")?.message),
            "приложение перезапускалось — загрузка прервана"
        )
    }
}
