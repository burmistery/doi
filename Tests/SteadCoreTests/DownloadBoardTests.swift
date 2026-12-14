// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Дефект `t_f9169416`: загрузка `nginx:alpine` зависла на 31 %, пропала из всех
/// списков, а потом появилась уже скачанной.
///
/// Здесь проверяется само состояние: одна модель на всё приложение, строка
/// списка выводится из записи (её нельзя «потерять» обновлением вкладки),
/// тишина в байтах даёт «нет данных, ждём», таймаут — «прервано» с сохранённым
/// прогрессом, повтор не создаёт второй записи, а перезапуск интерфейса не
/// оставляет пустоты.
final class DownloadBoardTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    private func progress(_ fraction: Double, bytes: Int64 = 0, total: Int64 = 100) -> PullProgress {
        PullProgress(
            downloadedBytes: bytes,
            totalBytes: total,
            fraction: fraction,
            layersDone: 0,
            layersKnown: 1,
            phase: .downloading
        )
    }

    /// Строка «скачивается» живёт в модели, а не в списке: сколько раз список ни
    /// пересобирай (уход с вкладки, возврат, опрос движка), она на месте.
    func testRowSurvivesListRebuilds() {
        var board = DownloadBoard()
        XCTAssertNotNil(board.start(reference: "nginx:alpine", at: base))
        board.apply(progress(0.31, bytes: 31), to: "nginx:alpine", at: base.addingTimeInterval(1))

        // Пустой список движка — образ ещё не в хранилище и не в госте.
        let first = board.rows(present: [])
        XCTAssertEqual(first.map(\.id), ["downloading-nginx:alpine"])
        XCTAssertEqual(first.first?.repoTags, ["nginx:alpine"])

        // «Вернулись на вкладку»: список пересобрали из пустых источников ещё
        // раз, и ещё раз — запись не стёрлась.
        for _ in 0..<3 {
            XCTAssertEqual(board.rows(present: []).map(\.id), ["downloading-nginx:alpine"])
            XCTAssertEqual(board.record("nginx:alpine")?.progress?.fraction, 0.31)
        }
    }

    /// Повторное нажатие «скачать» не создаёт вторую запись и не начинает
    /// загрузку заново: одна строка на образ.
    func testSecondStartIsDeduplicated() {
        var board = DownloadBoard()
        board.start(reference: "nginx:alpine", at: base)
        board.apply(progress(0.31, bytes: 31), to: "nginx:alpine", at: base.addingTimeInterval(1))

        XCTAssertNil(board.start(reference: "nginx:alpine", at: base.addingTimeInterval(2)))
        XCTAssertEqual(board.records.count, 1)
        XCTAssertEqual(board.record("nginx:alpine")?.progress?.fraction, 0.31)
        XCTAssertEqual(board.rows(present: []).count, 1)
    }

    /// Десять секунд тишины — «нет данных, ждём», но загрузку не обрываем:
    /// байты могут прийти снова, и проценты остаются на месте.
    func testSilenceStallsWithoutLosingProgress() {
        var board = DownloadBoard()
        board.start(reference: "nginx:alpine", at: base)
        board.apply(progress(0.31, bytes: 31), to: "nginx:alpine", at: base)

        XCTAssertTrue(board.tick(now: base.addingTimeInterval(5)).isEmpty)
        XCTAssertEqual(board.record("nginx:alpine")?.state, .running)

        XCTAssertTrue(board.tick(now: base.addingTimeInterval(11)).isEmpty, "10 с тишины — ещё не обрыв")
        XCTAssertEqual(board.record("nginx:alpine")?.state, .stalled)
        XCTAssertEqual(board.record("nginx:alpine")?.progress?.fraction, 0.31)

        // Байты снова пошли — загрузка жива, состояние вернулось в «идёт».
        board.apply(progress(0.32, bytes: 32), to: "nginx:alpine", at: base.addingTimeInterval(12))
        XCTAssertEqual(board.record("nginx:alpine")?.state, .running)
        XCTAssertEqual(board.rows(present: []).count, 1)
    }

    /// Минута тишины — честное «прервано» с сохранённым прогрессом и строкой в
    /// списке (пустоты нет). Задачу такой записи отменяет вызывающий.
    func testTimeoutInterruptsWithProgressKept() {
        var board = DownloadBoard()
        board.start(reference: "nginx:alpine", at: base)
        board.apply(progress(0.31, bytes: 31), to: "nginx:alpine", at: base)

        let interrupted = board.tick(now: base.addingTimeInterval(61))
        XCTAssertEqual(interrupted.map(\.reference), ["nginx:alpine"])

        let record = board.record("nginx:alpine")!
        XCTAssertEqual(record.state, .interrupted)
        XCTAssertTrue(record.canResume)
        XCTAssertEqual(record.progress?.fraction, 0.31, "прогресс не потерян")
        XCTAssertEqual(record.progress?.downloadedBytes, 31)
        XCTAssertNotNil(record.message)
        XCTAssertEqual(board.rows(present: []).map(\.id), ["downloading-nginx:alpine"])
    }

    /// «Продолжить» после обрыва: та же запись, следующая попытка, прогресс не
    /// обнуляется, второй строки нет.
    func testResumeKeepsProgressAndAttempt() {
        var board = DownloadBoard()
        board.start(reference: "nginx:alpine", at: base)
        board.apply(progress(0.31, bytes: 31), to: "nginx:alpine", at: base)
        board.tick(now: base.addingTimeInterval(61))

        let resumed = board.resume("nginx:alpine", at: base.addingTimeInterval(70))
        XCTAssertEqual(resumed?.state, .running)
        XCTAssertEqual(resumed?.attempt, 2)
        XCTAssertEqual(resumed?.progress?.fraction, 0.31)
        XCTAssertNil(resumed?.message)
        XCTAssertEqual(board.records.count, 1)
        XCTAssertEqual(board.rows(present: []).count, 1)

        // Свежий снимок новой попытки с меньшей долей (слой начали заново) не
        // откатывает показанное число назад.
        board.apply(progress(0.05, bytes: 5), to: "nginx:alpine", at: base.addingTimeInterval(71))
        XCTAssertEqual(board.record("nginx:alpine")?.progress?.fraction, 0.31)
        XCTAssertEqual(board.record("nginx:alpine")?.progress?.attempt, 2)
    }

    /// Приложение перезапустили: задачи загрузки больше нет. Запись не исчезает
    /// — она становится «прервано» с тем же прогрессом.
    func testRelaunchRestoresInterruptedRecord() throws {
        var board = DownloadBoard()
        board.start(reference: "nginx:alpine", serviceTitle: "nginx", at: base)
        board.apply(progress(0.31, bytes: 31), to: "nginx:alpine", at: base)

        // Файл на диск и обратно — как при перезапуске интерфейса.
        let data = try board.encoded()
        var restored = try DownloadBoard(decoding: data)
        XCTAssertEqual(restored.record("nginx:alpine")?.state, .running)

        restored.restoreAfterRelaunch()
        let record = restored.record("nginx:alpine")!
        XCTAssertEqual(record.state, .interrupted)
        XCTAssertEqual(record.progress?.fraction, 0.31)
        XCTAssertEqual(record.serviceTitle, "nginx", "видно, ради кого качали")
        XCTAssertNotNil(record.message)
        XCTAssertEqual(restored.rows(present: []).map(\.id), ["downloading-nginx:alpine"])
    }

    /// Образ уже есть в списке — второй строки «скачивается» не появляется
    /// (одна запись на образ, в каком бы источнике он ни нашёлся).
    func testRowIsNotDuplicatedWhenImageAlreadyListed() {
        var board = DownloadBoard()
        board.start(reference: "nginx:alpine", at: base)
        let engineRow = ImageSummary(id: "sha256:abc", repoTags: ["nginx:alpine"], sizeBytes: 20_000_000)

        XCTAssertTrue(board.rows(present: [engineRow]).isEmpty)
    }

    /// Готово: запись уходит, строка загрузки тоже — образ становится обычной
    /// строкой списка.
    func testFinishRemovesRecord() {
        var board = DownloadBoard()
        board.start(reference: "nginx:alpine", at: base)
        board.finish("nginx:alpine")
        XCTAssertTrue(board.isEmpty)
        XCTAssertTrue(board.rows(present: []).isEmpty)
    }

    /// Отказ: причина остаётся в записи, второй записи нет, после закрытия
    /// человеком — уходит.
    func testFailureKeepsReasonUntilDismissed() {
        var board = DownloadBoard()
        board.start(reference: "old:amd64", at: base)
        board.fail(
            "old:amd64",
            message: LocalizedMessage("core.text.as.is", .text("образ не для arm64")),
            at: base
        )

        XCTAssertEqual(
            board.record("old:amd64")?.failure,
            LocalizedMessage("core.text.as.is", .text("образ не для arm64"))
        )
        XCTAssertTrue(board.rows(present: []).isEmpty, "недокачанный образ не занимает место в списке")
        XCTAssertEqual(board.active.count, 0)

        board.dismiss("old:amd64")
        XCTAssertNil(board.record("old:amd64"))
    }

    /// Отмена человеком убирает запись и строку целиком.
    func testCancelRemovesRecord() {
        var board = DownloadBoard()
        board.start(reference: "nginx:alpine", at: base)
        board.cancel("nginx:alpine")
        XCTAssertTrue(board.isEmpty)
        XCTAssertTrue(board.rows(present: []).isEmpty)
    }

    /// Возврат из фона не считается тишиной сети: отсчёт начинается заново.
    func testTouchRestartsSilenceClock() {
        var board = DownloadBoard()
        board.start(reference: "nginx:alpine", at: base)
        board.apply(progress(0.31, bytes: 31), to: "nginx:alpine", at: base)

        // Приложение спало 30 секунд: тишина была не про сеть.
        board.touch("nginx:alpine", at: base.addingTimeInterval(30))
        XCTAssertTrue(board.tick(now: base.addingTimeInterval(35)).isEmpty)
        XCTAssertEqual(board.record("nginx:alpine")?.state, .running)
        // Но если байтов нет ещё минуту после возврата — честное «прервано».
        XCTAssertEqual(board.tick(now: base.addingTimeInterval(95)).map(\.reference), ["nginx:alpine"])
    }

    /// Служебные имена строк: по id видно, что это загрузка, и можно вернуть имя
    /// образа обратно.
    func testRowIdentifierRoundTrip() {
        XCTAssertEqual(DownloadBoard.rowID("nginx:alpine"), "downloading-nginx:alpine")
        XCTAssertEqual(DownloadBoard.reference(fromRow: "downloading-nginx:alpine"), "nginx:alpine")
        XCTAssertNil(DownloadBoard.reference(fromRow: "sha256:abc"))
        XCTAssertNil(DownloadBoard.reference(fromRow: "downloading-"))
    }

    /// Скорость и остаток — текущие, а не накопленные: «осталось 5 с» после
    /// «осталось 30 с» это не откат процентов, а новая оценка.
    /// Продолжение после обрыва вчерашнюю скорость не тащит: до первых байт
    /// остатка не существует.
    func testEstimateIsCurrentAndResumeClearsIt() {
        var board = DownloadBoard()
        board.start(reference: "nginx:alpine", at: base)

        var first = progress(0.2, bytes: 20)
        first.bytesPerSecond = 1_000_000
        first.secondsRemaining = 30
        board.apply(first, to: "nginx:alpine", at: base.addingTimeInterval(1))
        XCTAssertEqual(board.record("nginx:alpine")?.progress?.secondsRemaining, 30)

        var later = progress(0.4, bytes: 40)
        later.bytesPerSecond = 2_000_000
        later.secondsRemaining = 5
        board.apply(later, to: "nginx:alpine", at: base.addingTimeInterval(2))
        XCTAssertEqual(board.record("nginx:alpine")?.progress?.fraction, 0.4, "проценты — только вверх")
        XCTAssertEqual(board.record("nginx:alpine")?.progress?.secondsRemaining, 5, "остаток — оценка последнего снимка")
        XCTAssertEqual(board.record("nginx:alpine")?.progress?.bytesPerSecond, 2_000_000)

        // Данные встали: оценки нет, а показанные проценты и байты остаются.
        board.apply(progress(0.4, bytes: 40), to: "nginx:alpine", at: base.addingTimeInterval(12))
        XCTAssertNil(board.record("nginx:alpine")?.progress?.secondsRemaining)
        XCTAssertEqual(board.record("nginx:alpine")?.progress?.fraction, 0.4)

        // Обрыв и продолжение: старая скорость к новой попытке не относится.
        board.interrupt(
            "nginx:alpine",
            message: LocalizedMessage("core.text.as.is", .text("нет данных 60 с")),
            at: base.addingTimeInterval(13)
        )
        XCTAssertNotNil(board.resume("nginx:alpine", at: base.addingTimeInterval(14)))
        XCTAssertEqual(board.record("nginx:alpine")?.progress?.bytesPerSecond, 0)
        XCTAssertNil(board.record("nginx:alpine")?.progress?.secondsRemaining)
        XCTAssertEqual(board.record("nginx:alpine")?.attempt, 2)
    }

    // MARK: - Одно имя образа — одна загрузка (`t_322a4e89`)

    /// Сценарий владельца: `codercom/code-server` и `codercom/code-server:latest`
    /// — одна запись, второй загрузки нет.
    func testDifferentSpellingsOfOneImageShareOneRecord() {
        var board = DownloadBoard()
        XCTAssertNotNil(board.start(reference: "codercom/code-server", at: base))
        XCTAssertNil(
            board.start(reference: "codercom/code-server:latest", at: base),
            "вторая загрузка того же образа не начинается"
        )
        XCTAssertEqual(board.records.count, 1)
        XCTAssertEqual(board.record("codercom/code-server")?.reference, "codercom/code-server:latest")
    }

    /// `docker.io/library/nginx:latest` — то же, что `nginx:latest`: и запись, и
    /// строка списка совпадают.
    func testHubSpellingsAreOneDownloadAndOneRow() {
        var board = DownloadBoard()
        board.start(reference: "nginx", at: base)
        XCTAssertEqual(board.records.count, 1)
        XCTAssertEqual(board.records.first?.reference, "nginx:latest")
        XCTAssertEqual(board.rows(present: []).map(\.id), ["downloading-nginx:latest"])
        // Образ уже в списке под полным написанием — второй строки нет.
        let engineRow = ImageSummary(
            id: "sha256:abc",
            repoTags: ["docker.io/library/nginx:latest"],
            sizeBytes: 1_000
        )
        XCTAssertTrue(board.rows(present: [engineRow]).isEmpty)
    }
}
