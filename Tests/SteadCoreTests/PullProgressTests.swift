// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Дефект `t_8b298614`: проценты скачут назад (80 → 60 → 2), а состояние
/// загрузки не должно зависеть от того, что видит экран.
///
/// Здесь проверяется вторая половина — арифметика: доля в рамках одной попытки
/// не убывает ни при росте знаменателя, ни при повторе слоя; есть опора на
/// реальность (байты, слои, фаза), и новая попытка честно начинается с нуля.
final class PullProgressTests: XCTestCase {
    /// Поток Docker — NDJSON: каждая строка с переводом строки на конце.
    private func events(_ lines: [String]) -> Data {
        Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    /// Слой скачал часть: `current` из `total`.
    private func downloading(_ id: String, _ current: Int, of total: Int) -> String {
        """
        {"status":"Downloading","progressDetail":{"current":\(current),"total":\(total)},"progress":"x","id":"\(id)"}
        """
    }

    private func pulling(_ id: String) -> String {
        """
        {"status":"Pulling fs layer","progressDetail":{},"id":"\(id)"}
        """
    }

    private func complete(_ id: String) -> String {
        """
        {"status":"Pull complete","progressDetail":{},"id":"\(id)"}
        """
    }

    private func extracting(_ id: String) -> String {
        """
        {"status":"Extracting","progressDetail":{"current":1,"total":1},"id":"\(id)"}
        """
    }

    /// Главный сценарий дефекта: пока качается первый слой, реестр отдаёт
    /// манифест остальных, и знаменатель растёт. Доля не имеет права упасть.
    func testFractionNeverDecreasesWhenNewLayersAppear() {
        let tracker = PullProgressTracker()
        var seen: [Double] = []

        tracker.consume(events([pulling("a"), downloading("a", 80, of: 100)]))
        seen.append(tracker.snapshot!.fraction)

        // Нашли новый слой — знаменатель вырос вдвое, скачанного больше нет.
        tracker.consume(events([pulling("b"), pulling("c")]))
        seen.append(tracker.snapshot!.fraction)

        tracker.consume(events([downloading("b", 10, of: 900)]))
        seen.append(tracker.snapshot!.fraction)

        tracker.consume(events([downloading("c", 5, of: 700)]))
        seen.append(tracker.snapshot!.fraction)

        for (previous, next) in zip(seen, seen.dropFirst()) {
            XCTAssertLessThanOrEqual(next, previous + 0.0001, "доля упала: \(previous) → \(next)")
        }
        // Правда о размере не потерялась: знаменатель вырос после показа числа.
        XCTAssertTrue(tracker.snapshot!.sizeRefined)
        XCTAssertEqual(tracker.snapshot!.downloadedBytes, 80 + 10 + 5)
        XCTAssertEqual(tracker.snapshot!.totalBytes, 100 + 900 + 700)
    }

    /// Демон начал слой заново (сменилось соединение) и прислал `current`
    /// меньше прежнего. Сумма скачанного не уменьшается, проценты тоже.
    func testLayerRetryDoesNotRollBackBytes() {
        let tracker = PullProgressTracker()
        tracker.consume(events([downloading("a", 70, of: 100)]))
        let before = tracker.snapshot!

        tracker.consume(events([downloading("a", 2, of: 100)]))
        let after = tracker.snapshot!

        XCTAssertEqual(after.downloadedBytes, before.downloadedBytes)
        XCTAssertGreaterThanOrEqual(after.fraction, before.fraction)
    }

    /// Опорa на реальность: байты и слои рядом с процентами, а не вместо них.
    func testSnapshotCarriesBytesAndLayerCounts() {
        let tracker = PullProgressTracker()
        tracker.consume(events([
            pulling("a"), complete("a"),
            pulling("b"), downloading("b", 42, of: 118),
            pulling("c"),
        ]))
        let snapshot = tracker.snapshot!
        XCTAssertEqual(snapshot.layersKnown, 3)
        XCTAssertEqual(snapshot.layersDone, 1)
        XCTAssertEqual(snapshot.downloadedBytes, 42)
        XCTAssertEqual(snapshot.totalBytes, 118)
        XCTAssertEqual(snapshot.phase, .downloading)
    }

    /// Распаковка: байты уже все, но образ ещё не готов. Честная фаза вместо
    /// зависшего процента и без откатов.
    func testExtractingPhaseIsReportedInsteadOfFrozenPercent() {
        let tracker = PullProgressTracker()
        tracker.consume(events([downloading("a", 100, of: 100)]))
        let downloading = tracker.snapshot!
        XCTAssertEqual(downloading.phase, .downloading)
        XCTAssertEqual(downloading.fraction, 0.99, accuracy: 0.0001, "100 % не рисуем до готовности")

        tracker.consume(events([extracting("a")]))
        let extracting = tracker.snapshot!
        XCTAssertEqual(extracting.phase, .extracting)
        XCTAssertGreaterThanOrEqual(extracting.fraction, downloading.fraction)
        XCTAssertEqual(extracting.layersDone, 0)

        // Слой готов: качать больше нечего, демон пишет образ.
        tracker.consume(events([complete("a")]))
        let registering = tracker.snapshot!
        XCTAssertEqual(registering.phase, .registering)
        XCTAssertEqual(registering.layersDone, 1)
        XCTAssertGreaterThanOrEqual(registering.fraction, extracting.fraction)
    }

    /// Новая попытка — не откат: она начинается с нуля и называет себя номером,
    /// чтобы интерфейс сказал «попытка 2», а не молча прыгнул с 80 на 2.
    func testNewAttemptStartsFromZeroAndIsLabelled() {
        let first = PullProgressTracker(attempt: 1)
        first.consume(events([downloading("a", 80, of: 100)]))
        XCTAssertEqual(first.snapshot!.attempt, 1)

        let second = PullProgressTracker(attempt: 2)
        second.consume(events([pulling("a")]))
        let restarted = second.snapshot!
        XCTAssertEqual(restarted.attempt, 2)
        XCTAssertEqual(restarted.fraction, 0)
        XCTAssertEqual(restarted.downloadedBytes, 0)
    }

    /// Состояние загрузки — значение в модели, а не в экране: снимок, взятый до
    /// ухода с вкладки, не меняется задним числом, а трекер продолжает считать
    /// без участия вида.
    func testSnapshotIsAValueThatViewsCannotCorrupt() {
        let tracker = PullProgressTracker()
        tracker.consume(events([downloading("a", 30, of: 100)]))
        let onImagesTab = tracker.snapshot!
        XCTAssertEqual(onImagesTab.fraction, 0.3)

        tracker.consume(events([downloading("a", 60, of: 100)]))
        // Старый снимок не «поехал»: ушёл с вкладки — вернулся к тому же числу.
        XCTAssertEqual(onImagesTab.fraction, 0.3)
        XCTAssertEqual(tracker.snapshot!.fraction, 0.6)
    }

    /// Поток приходит кусками на границе строки — буфер склеивает.
    func testChunkSplitInTheMiddleOfLineIsHandled() {
        let tracker = PullProgressTracker()
        let line = events([downloading("a", 50, of: 100)])
        tracker.consume(Data(line.prefix(10)))
        XCTAssertNil(tracker.snapshot)
        tracker.consume(Data(line.dropFirst(10)))
        XCTAssertEqual(tracker.snapshot!.fraction, 0.5)
    }

    /// Сведение снимков в модели — тоже арифметика, а не экран.
    ///
    /// Каждый чанк потока кладёт свой снимок своей задачей, порядок не
    /// гарантирован. Сведение обязано брать максимум: запоздавший снимок с
    /// меньшим `current` не имеет права откатить проценты.
    func testMergedSnapshotsNeverReduceFraction() {
        let early = PullProgress(downloadedBytes: 42, totalBytes: 118, fraction: 0.35, layersDone: 1, layersKnown: 3, phase: .downloading)
        let late = PullProgress(downloadedBytes: 17, totalBytes: 118, fraction: 0.14, layersDone: 0, layersKnown: 2, phase: .downloading)

        let merged = early.merged(with: late)
        XCTAssertEqual(merged.fraction, 0.35)
        XCTAssertEqual(merged.downloadedBytes, 42)
        XCTAssertEqual(merged.layersDone, 1)
        XCTAssertEqual(merged.layersKnown, 3)
        // Пустой снимок не откатывает и обратно: большее остаётся.
        XCTAssertEqual(late.merged(with: early).fraction, 0.35)
    }

    /// Запоздавший снимок прошлой попытки выбрасывается, а не смешивается с
    /// новой: иначе проценты подскочили бы до старых и упали обратно (62 → 2).
    func testMergedDiscardsSnapshotOfPreviousAttempt() {
        let second = PullProgress(downloadedBytes: 3, totalBytes: 100, fraction: 0.03, attempt: 2)
        let lateFirst = PullProgress(downloadedBytes: 62, totalBytes: 100, fraction: 0.62, attempt: 1)

        let merged = second.merged(with: lateFirst)
        XCTAssertEqual(merged.attempt, 2, "снимок прошлой попытки не должен возвращать её шкалу")
        XCTAssertEqual(merged.fraction, 0.03)
        XCTAssertEqual(merged.downloadedBytes, 3)
    }

    /// Свежая попытка — новое состояние целиком: честный ноль, а не откат.
    func testMergedAcceptsNewAttemptWhole() {
        let first = PullProgress(downloadedBytes: 80, totalBytes: 100, fraction: 0.8, attempt: 1)
        let second = PullProgress(downloadedBytes: 0, totalBytes: 0, fraction: 0, attempt: 2)

        let merged = first.merged(with: second)
        XCTAssertEqual(merged.attempt, 2)
        XCTAssertEqual(merged.fraction, 0)
        XCTAssertEqual(merged.downloadedBytes, 0)
    }

    /// Повтор слоя: демон начинает слой заново, общий прогресс не падает, а
    /// в снимке появляется «повтор слоя» — словами, а не молчаливым откатом.
    func testRetryingLayerIsNamedAndDoesNotResetProgress() {
        let tracker = PullProgressTracker()
        tracker.consume(events([pulling("a"), downloading("a", 70, of: 100)]))
        let before = tracker.snapshot!

        tracker.consume(events([
            """
            {"status":"Retrying in 5 seconds","progressDetail":{"current":2,"total":100},"id":"a"}
            """
        ]))
        let retrying = tracker.snapshot!

        XCTAssertEqual(retrying.retryingLayers, 1)
        XCTAssertGreaterThanOrEqual(retrying.fraction, before.fraction)
        XCTAssertGreaterThanOrEqual(retrying.downloadedBytes, before.downloadedBytes)

        // Повтор закончился — пометка снимается.
        tracker.consume(events([extracting("a")]))
        XCTAssertEqual(tracker.snapshot!.retryingLayers, 0)
    }

    /// Пауза в байтах: процент замирать не должен — вместо него честная фаза.
    func testStalledBytesAreReportedInsteadOfFrozenPercent() {
        let now = Date()
        let snapshot = PullProgress(
            downloadedBytes: 40, totalBytes: 100, fraction: 0.4,
            layersDone: 2, layersKnown: 7, phase: .downloading
        )
        XCTAssertFalse(snapshot.bytesAreStalled(now: now, since: now.addingTimeInterval(-0.5)))
        XCTAssertTrue(snapshot.bytesAreStalled(now: now, since: now.addingTimeInterval(-2)))
        // Пока идёт распаковка, «нет данных о байтах» говорит фаза, а не порог.
        var extracting = snapshot
        extracting.phase = .extracting
        XCTAssertFalse(extracting.bytesAreStalled(now: now, since: now.addingTimeInterval(-30)))
    }

    /// Состояние загрузки живёт в модели: снимок, взятый на одной вкладке,
    /// дальше только растёт, пока экран другой вкладки вообще не смотрит на
    /// загрузку. Вернувшись, видно настоящий прогресс, а не прежний.
    func testDownloadStateOutlivesTabSwitch() {
        let tracker = PullProgressTracker()
        tracker.consume(events([downloading("a", 20, of: 100)]))
        // Это число видел экран «Образы» перед уходом на «Контейнеры».
        let seenOnImagesTab = tracker.snapshot!
        XCTAssertEqual(seenOnImagesTab.fraction, 0.2)

        // Вкладку сменили: вида нет, а поток идёт и кладёт снимки в модель.
        tracker.consume(events([downloading("a", 50, of: 100)]))
        let onContainersTab = seenOnImagesTab.merged(with: tracker.snapshot!)
        tracker.consume(events([downloading("a", 90, of: 100)]))
        let backOnImages = onContainersTab.merged(with: tracker.snapshot!)

        XCTAssertGreaterThanOrEqual(onContainersTab.fraction, seenOnImagesTab.fraction)
        XCTAssertGreaterThanOrEqual(backOnImages.fraction, onContainersTab.fraction)
        XCTAssertEqual(backOnImages.fraction, 0.9)
        XCTAssertEqual(backOnImages.downloadedBytes, 90)
    }

    /// Дефект владельца (`t_9f343b4c`): «скачано 27 МБ из 28 МБ, слоёв 7 из 11»,
    /// и так три минуты. Последний `current` по слою демон часто не присылает —
    /// за ним сразу идёт `Pull complete` без `progressDetail`. Слой, названный
    /// готовым, обязан считаться скачанным целиком: иначе сумма байтов не
    /// сходится со знаменателем, а процент стоит на 96 %, хотя качать нечего.
    func testFinishedLayerCountsInFullSoSumMatchesTheVolume() {
        let tracker = PullProgressTracker()
        tracker.consume(events([
            downloading("a", 14 * 1024 * 1024, of: 14 * 1024 * 1024),
            pulling("b"),
            downloading("b", 13 * 1024 * 1024, of: 14 * 1024 * 1024),
        ]))
        let before = tracker.snapshot!
        XCTAssertLessThan(before.downloadedBytes, before.totalBytes, "пока слой не готов, сумма честно меньше")

        // Первый слой демон закрыл.
        tracker.consume(events([complete("a")]))

        // Второй слой тоже «готов» без финального `current` — тот самый момент,
        // когда на экране висело «27 из 28 при 96 %».
        tracker.consume(events([complete("b")]))
        let after = tracker.snapshot!
        XCTAssertEqual(after.totalBytes, 28 * 1024 * 1024)
        XCTAssertEqual(after.downloadedBytes, after.totalBytes, "28 из 28, а не 27 из 28")
        XCTAssertEqual(after.layersDone, after.layersKnown)
        XCTAssertNotEqual(after.phase, .downloading, "качать больше нечего — не «скачивание»")
    }

    /// Фазы идут по порядку и называются словами: скачивание → распаковка →
    /// сохранение. Застывших 96 % на распаковке быть не должно.
    func testPhasesMoveForwardFromDownloadingToSaving() {
        let tracker = PullProgressTracker()
        tracker.consume(events([downloading("a", 100, of: 100)]))
        XCTAssertEqual(tracker.snapshot!.phase, .downloading)

        tracker.consume(events([extracting("a")]))
        XCTAssertEqual(tracker.snapshot!.phase, .extracting)

        tracker.consume(events([complete("a")]))
        XCTAssertEqual(tracker.snapshot!.phase, .registering)
        XCTAssertGreaterThanOrEqual(tracker.snapshot!.fraction, 0.99)
    }
}
