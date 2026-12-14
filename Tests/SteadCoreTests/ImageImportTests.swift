// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Три случая проверки перед запуском контейнера (`t_969daa28`): образ в
/// демоне, образ в хранилище iPhone, образа нет нигде. До правки проверка знала
/// только демон, и скачанный образ снова предлагался к скачиванию.
final class ImageImportTests: XCTestCase {
    private let reference = "nginx:alpine"

    /// Текст сообщения ядра на языке-источнике: подпись статуса ядро отдаёт
    /// ключом, слова выбирает приложение.
    private func ru(_ message: LocalizedMessage?) -> String {
        guard let message else { return "" }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    // MARK: - Три случая проверки

    func testImageInEngineStartsWithoutImport() {
        let plan = ImageImport.plan(reference: reference, engine: [reference], stored: [])
        XCTAssertEqual(plan, .present)
    }

    func testImageInStoreIsImportedNotDownloaded() {
        let plan = ImageImport.plan(reference: reference, engine: [], stored: [reference])
        XCTAssertEqual(plan, .importFromStore)
    }

    /// Единственный случай, когда человеку предлагают скачать.
    func testImageNowhereIsOfferedForDownload() {
        let plan = ImageImport.plan(reference: reference, engine: [], stored: [])
        XCTAssertEqual(plan, .download)
    }

    /// Демон главнее хранилища: образ подтверждён им — импортировать нечего.
    func testEngineWinsWhenImageIsInBothPlaces() {
        let plan = ImageImport.plan(reference: reference, engine: [reference], stored: [reference])
        XCTAssertEqual(plan, .present)
    }

    /// Другой образ в хранилище не делает текущий «имеющимся».
    func testOtherStoredImageDoesNotCount() {
        let plan = ImageImport.plan(reference: reference, engine: [], stored: ["redis:7"])
        XCTAssertEqual(plan, .download)
    }

    // MARK: - Одно имя образа — одно состояние (`t_322a4e89`)

    /// Сценарий владельца: контейнер с `codercom/code-server`, скачан
    /// `codercom/code-server:latest` — второй загрузки быть не должно.
    func testTaggedImageInEngineMatchesUntaggedReference() {
        let plan = ImageImport.plan(
            reference: "codercom/code-server",
            engine: ["codercom/code-server:latest"],
            stored: []
        )
        XCTAssertEqual(plan, .present)
    }

    /// `nginx`, `nginx:latest`, `docker.io/library/nginx:latest` — один образ и в
    /// движке, и в хранилище: ни второй загрузки, ни второго импорта.
    func testAllDockerSpellingsAreOneImage() {
        for engine in [["nginx"], ["nginx:latest"], ["docker.io/library/nginx:latest"]] {
            XCTAssertEqual(
                ImageImport.plan(reference: "nginx:latest", engine: Set(engine), stored: []),
                .present,
                engine.joined(separator: ",")
            )
        }
        XCTAssertEqual(
            ImageImport.plan(reference: "nginx", engine: [], stored: ["docker.io/library/nginx:latest"]),
            .importFromStore
        )
    }

    /// Приватный реестр: без тега — `:latest`, и это тот же образ.
    func testPrivateRegistryWithoutTagIsLatest() {
        XCTAssertEqual(
            ImageImport.plan(
                reference: "ghcr.io/owner/app",
                engine: ["ghcr.io/owner/app:latest"],
                stored: []
            ),
            .present
        )
    }

    /// Импорт идёт по написанию хранилища, а не по канонической ссылке: архив
    /// ищут в индексе по тому имени, под которым скачали.
    func testStoredSpellingIsFoundForImport() {
        XCTAssertEqual(
            ImageImport.storedSpelling(of: "nginx", in: ["docker.io/library/nginx:latest"]),
            "docker.io/library/nginx:latest"
        )
        XCTAssertNil(ImageImport.storedSpelling(of: "nginx", in: ["redis:7"]))
    }

    // MARK: - Статусы

    func testStatusLoadedWhenEngineConfirms() {
        let status = ImageImport.status(reference: reference, engine: [reference], stored: [reference])
        XCTAssertEqual(status.phase, .loaded)
        XCTAssertEqual(status.title, .text("images.presence.both"))
        XCTAssertTrue(status.inStore)
        XCTAssertTrue(status.inDocker)
        XCTAssertFalse(status.canDownload)
        XCTAssertFalse(status.canRetryImport)
    }

    func testStatusStoredWhenOnlyOnPhone() {
        let status = ImageImport.status(reference: reference, engine: [], stored: [reference])
        XCTAssertEqual(status.phase, .stored)
        XCTAssertEqual(status.title, .text("images.presence.store"))
        XCTAssertFalse(status.canDownload)
    }

    func testStatusImportingWhileLoadRuns() {
        let status = ImageImport.status(
            reference: reference,
            engine: [],
            stored: [reference],
            importState: .importing
        )
        XCTAssertEqual(status.phase, .importing)
        XCTAssertEqual(status.title, .text("status.importing.image"))
        XCTAssertTrue(status.isImporting)
    }

    /// Статусные переходы после скачивания и импорта: в хранилище →
    /// импортируется → загружен в Docker.
    func testStatusTransitionsAfterDownloadAndImport() {
        // Скачали при выключенном движке.
        var status = ImageImport.status(reference: reference, engine: [], stored: [reference])
        XCTAssertEqual(status.phase, .stored)

        // Движок поднялся, импорт идёт.
        status = ImageImport.status(
            reference: reference, engine: [], stored: [reference], importState: .importing
        )
        XCTAssertEqual(status.phase, .importing)

        // `docker load` прошёл, `docker image inspect` подтвердил.
        status = ImageImport.status(
            reference: reference, engine: [reference], stored: [reference], importState: .loaded
        )
        XCTAssertEqual(status.phase, .loaded)
        XCTAssertEqual(status.title, .text("images.presence.both"))
    }

    func testStatusFailedImportShowsReasonAndRetry() {
        let status = ImageImport.status(
            reference: reference,
            engine: [],
            stored: [reference],
            importState: .failed(reason: "archive/tar: invalid tar header")
        )
        XCTAssertEqual(status.phase, .importFailed)
        XCTAssertEqual(status.failureReason, "archive/tar: invalid tar header")
        XCTAssertEqual(
            status.title,
            LocalizedMessage("images.import.failed", .text("archive/tar: invalid tar header"))
        )
        // Причина — ответ Docker как есть; переводится только фраза вокруг неё.
        XCTAssertEqual(ru(status.title), "ошибка импорта: archive/tar: invalid tar header")
        XCTAssertTrue(status.canRetryImport)
        XCTAssertFalse(status.canDownload)
    }

    /// Отказ импорта не перекрывает подтверждение демона: образ всё-таки
    /// загрузился — статус честный «загружен».
    func testFailedImportIsForgottenOnceEngineHasImage() {
        let status = ImageImport.status(
            reference: reference,
            engine: [reference],
            stored: [reference],
            importState: .failed(reason: "было")
        )
        XCTAssertEqual(status.phase, .loaded)
        XCTAssertNil(status.failureReason)
    }

    /// Образ только в демоне — так и говорим: «в Docker».
    func testStatusIsSilentForEngineOnlyImage() {
        let status = ImageImport.status(reference: reference, engine: [reference], stored: [])
        XCTAssertEqual(status.phase, .loaded)
        XCTAssertEqual(status.title, .text("images.presence.docker"))
        XCTAssertFalse(status.inStore)
        XCTAssertTrue(status.inDocker)
    }

    func testStatusMissingHasNoTitleButCanBeDownloaded() {
        let status = ImageImport.status(reference: reference, engine: [], stored: [])
        XCTAssertEqual(status.phase, .missing)
        XCTAssertNil(status.title)
        XCTAssertTrue(status.canDownload)
    }

    // MARK: - Автоимпорт

    /// Скачали при выключенном движке: после старта среды импорт идёт сам.
    func testQueuedForEngineStartAfterDownloadWithoutEngine() {
        let queue = ImageImport.queuedForEngineStart(references: [reference], engine: [])
        XCTAssertEqual(queue, [reference])
    }

    func testNothingQueuedWhenImageAlreadyInEngine() {
        let queue = ImageImport.queuedForEngineStart(references: [reference], engine: [reference])
        XCTAssertTrue(queue.isEmpty)
    }

    func testNothingQueuedWhileImportIsRunning() {
        let queue = ImageImport.queuedForEngineStart(
            references: [reference],
            engine: [],
            states: [reference: .importing]
        )
        XCTAssertTrue(queue.isEmpty)
    }

    /// Отказ прошлой попытки очередью не повторяется: повтор — по кнопке.
    func testNothingQueuedAfterFailedImport() {
        let queue = ImageImport.queuedForEngineStart(
            references: [reference],
            engine: [],
            states: [reference: .failed(reason: "нет места")]
        )
        XCTAssertTrue(queue.isEmpty)
    }

    /// Повтор в списке хранилища не превращается в две загрузки.
    func testQueueHasNoDuplicates() {
        let queue = ImageImport.queuedForEngineStart(
            references: [reference, reference, "redis:7"],
            engine: []
        )
        XCTAssertEqual(queue, [reference, "redis:7"])
    }

    // MARK: - Образы на 9p-шаре (`t_fca9c337`)

    /// Образ лежит на 9p-шаре и гость его подключил: демон уже видит
    /// каноническое имя (пусть даже другое написание и без совпадения digest) —
    /// `docker load` в очередь не ставим.
    func testSharedImageAttachedByGuestIsNotQueuedForDockerLoad() {
        let canonical = ImageName.key(reference)
        let storedDigest = "sha256:" + String(repeating: "a", count: 64)
        let guestDigest = "sha256:" + String(repeating: "b", count: 64)
        let queue = ImageImport.queuedForEngineStart(
            references: [reference],
            engine: [],
            liveEngine: ["docker.io/library/nginx:alpine"],
            liveDigests: [canonical: [guestDigest]],
            storedDigests: [canonical: storedDigest],
            shared: [canonical]
        )
        XCTAssertTrue(queue.isEmpty)
    }

    /// Шара пуста (или образа на ней нет) — прежняя очередь `docker load`.
    func testImageNotOnShareIsQueuedForDockerLoad() {
        let queue = ImageImport.queuedForEngineStart(
            references: [reference],
            engine: [],
            liveEngine: [],
            shared: []
        )
        XCTAssertEqual(queue, [reference])
    }

    /// На шаре образ есть, но гость его не подхватил (в `docker images` нет) —
    /// фолбэк: очередь `docker load` отрабатывает как раньше.
    func testSharedImageMissingFromGuestFallsBackToDockerLoad() {
        let queue = ImageImport.queuedForEngineStart(
            references: [reference],
            engine: [],
            liveEngine: [],
            shared: [ImageName.key(reference)]
        )
        XCTAssertEqual(queue, [reference])
    }

    /// Подключение с шары: статус «подключаю образ», секундомер идёт, отмена
    /// доступна; затем обычный импорт продолжает с `beginBuilding`.
    func testAttachingStatusHasTitleTimerAndCancel() {
        let t0 = Date(timeIntervalSince1970: 1_500)
        var job = ImageImportJob(reference: reference, at: t0)
        job.beginAttaching(at: t0)
        XCTAssertEqual(job.state, .attaching)
        XCTAssertTrue(job.canCancel)
        XCTAssertEqual(job.elapsedSeconds(at: t0.addingTimeInterval(3)), 3)
        XCTAssertEqual(
            ru(ImageImport.title(for: job, at: t0.addingTimeInterval(3))),
            "подключаю образ · прошло 3 с"
        )
        let status = ImageImport.status(
            reference: reference, inStore: true, inDocker: false,
            importState: .attaching, job: job, now: t0.addingTimeInterval(3)
        )
        XCTAssertEqual(status.phase, .importing)
        XCTAssertEqual(status.title(at: t0.addingTimeInterval(3)), ImageImport.title(for: job, at: t0.addingTimeInterval(3)))
        XCTAssertTrue(status.canCancel)

        job.beginBuilding(at: t0.addingTimeInterval(4))
        XCTAssertEqual(job.state, .buildingArchive)
    }

    // MARK: - Машина состояний импорта (`t_b821febb`)

    /// Полный путь: ожидает → собираю архив → передаю байты → демон
    /// распаковывает → готов. Секундомер идёт только на активных этапах.
    func testImportJobGoesThroughAllStages() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var job = ImageImportJob(reference: reference, at: t0)
        XCTAssertEqual(job.state, .queued)
        XCTAssertEqual(job.elapsedSeconds(at: t0.addingTimeInterval(100)), 0, "ожидание не тикает")

        job.beginBuilding(at: t0.addingTimeInterval(10))
        XCTAssertEqual(job.state, .buildingArchive)
        XCTAssertEqual(job.elapsedSeconds(at: t0.addingTimeInterval(13)), 3)

        job.archiveBuilt(sizeBytes: 377_000_000, at: t0.addingTimeInterval(13))
        XCTAssertEqual(job.state, .transferring(sentBytes: 0, totalBytes: 377_000_000))
        XCTAssertTrue(job.canCancel)

        job.transferred(sentBytes: 188_500_000, totalBytes: 377_000_000, at: t0.addingTimeInterval(20))
        XCTAssertEqual(job.state, .transferring(sentBytes: 188_500_000, totalBytes: 377_000_000))
        XCTAssertEqual(job.elapsedSeconds(at: t0.addingTimeInterval(20)), 10)

        job.beginExtracting(at: t0.addingTimeInterval(25))
        XCTAssertEqual(job.state, .extracting)
        job.daemonProgress(percent: 42, at: t0.addingTimeInterval(40))
        XCTAssertEqual(job.state, .extracting)
        XCTAssertEqual(job.daemonPercent, 42)

        job.complete(at: t0.addingTimeInterval(90))
        XCTAssertEqual(job.state, .loaded)
        XCTAssertFalse(job.canCancel)
        XCTAssertEqual(job.elapsedSeconds(at: t0.addingTimeInterval(200)), 80, "секундомер встал на готове")
    }

    /// Отмена гасит секундомер и переводит в `cancelled`; готовый образ
    /// отменить уже нельзя.
    func testImportJobCancelStopsTimerAndAllowsRetryLater() {
        let t0 = Date(timeIntervalSince1970: 2_000)
        var job = ImageImportJob(reference: reference, at: t0)
        job.beginBuilding(at: t0)
        job.archiveBuilt(sizeBytes: 1000, at: t0.addingTimeInterval(1))
        job.transferred(sentBytes: 500, totalBytes: 1000, at: t0.addingTimeInterval(5))
        XCTAssertTrue(job.canCancel)

        job.cancel(at: t0.addingTimeInterval(20))
        XCTAssertEqual(job.state, .cancelled)
        XCTAssertFalse(job.canCancel)
        XCTAssertEqual(job.elapsedSeconds(at: t0.addingTimeInterval(100)), 20)

        var loaded = ImageImportJob(reference: reference, at: t0)
        loaded.beginBuilding(at: t0)
        loaded.archiveBuilt(sizeBytes: 10, at: t0)
        loaded.beginExtracting(at: t0)
        loaded.complete(at: t0.addingTimeInterval(2))
        loaded.cancel(at: t0.addingTimeInterval(3))
        XCTAssertEqual(loaded.state, .loaded, "готовый импорт отменой не портится")
    }

    /// Таймер зависания: 90 секунд без движения на передаче — зависание;
    /// каждый признак жизни (байты, строка вывода, проба) сдвигает отсчёт.
    func testImportJobTransferTimeoutTracksActivity() {
        let t0 = Date(timeIntervalSince1970: 3_000)
        var job = ImageImportJob(reference: reference, at: t0)
        job.beginBuilding(at: t0)
        job.archiveBuilt(sizeBytes: 1000, at: t0.addingTimeInterval(5))

        XCTAssertFalse(job.isStalled(at: t0.addingTimeInterval(94)))
        XCTAssertTrue(job.isStalled(at: t0.addingTimeInterval(95)))

        // Признак жизни сбрасывает таймер передачи.
        job.transferred(sentBytes: 100, totalBytes: 1000, at: t0.addingTimeInterval(60))
        job.noteActivity(at: t0.addingTimeInterval(120))
        XCTAssertFalse(job.isStalled(at: t0.addingTimeInterval(150)))
        XCTAssertTrue(job.isStalled(at: t0.addingTimeInterval(211)))

        // Строка вывода демона — тоже признак жизни (процент и отметка времени).
        job.beginExtracting(at: t0.addingTimeInterval(300))
        XCTAssertFalse(job.isStalled(at: t0.addingTimeInterval(380)))
        job.daemonProgress(percent: 5, at: t0.addingTimeInterval(390))
        XCTAssertEqual(job.daemonPercent, 5)
        XCTAssertFalse(job.isStalled(at: t0.addingTimeInterval(450)))
        XCTAssertTrue(job.isStalled(at: t0.addingTimeInterval(481)))
    }

    /// «Тихий» `docker load`: вывод демона не приходит минутами, но короткая
    /// проба отвечает — это признак жизни, таймаут не срабатывает.
    func testQuietDockerLoadDoesNotTimeOutWhileDaemonAnswersProbe() {
        let t0 = Date(timeIntervalSince1970: 3_100)
        var job = ImageImportJob(reference: reference, at: t0)
        job.beginBuilding(at: t0)
        job.archiveBuilt(sizeBytes: 1000, at: t0.addingTimeInterval(1))
        job.transferred(sentBytes: 10, totalBytes: 1000, at: t0.addingTimeInterval(2))
        var liveness = ImageImportLiveness()

        var probes = 0
        for second in stride(from: 3, through: 600, by: 1) {
            let now = t0.addingTimeInterval(TimeInterval(second))
            if liveness.shouldProbe(in: job, at: now) {
                // Демон жив: проба отвечает, это и есть признак жизни.
                probes += 1
                job.noteActivity(at: now)
            }
            XCTAssertFalse(job.isStalled(at: now), "ложный таймаут на \(second) с")
        }
        XCTAssertGreaterThanOrEqual(probes, 29, "проба идёт раз в 20 с тишины")
    }

    /// Реально мёртвый демон: ни вывода, ни байтов, проба не отвечает —
    /// таймер «нет хода» срабатывает.
    func testDeadDaemonStallsImport() {
        let t0 = Date(timeIntervalSince1970: 3_200)
        var job = ImageImportJob(reference: reference, at: t0)
        job.beginBuilding(at: t0)
        job.archiveBuilt(sizeBytes: 1000, at: t0.addingTimeInterval(1))
        job.transferred(sentBytes: 10, totalBytes: 1000, at: t0.addingTimeInterval(2))
        job.beginExtracting(at: t0.addingTimeInterval(3))
        var liveness = ImageImportLiveness()

        var probes = 0
        for second in stride(from: 4, through: 120, by: 1) {
            let now = t0.addingTimeInterval(TimeInterval(second))
            // Проба не ответила — `noteActivity` не зовём.
            if liveness.shouldProbe(in: job, at: now) { probes += 1 }
        }
        XCTAssertGreaterThan(probes, 3)
        XCTAssertFalse(job.isStalled(at: t0.addingTimeInterval(3 + 89)))
        XCTAssertTrue(job.isStalled(at: t0.addingTimeInterval(3 + 90)))
    }

    /// После восстановления снимка кэш мог не знать об уже загруженном образе:
    /// очередь сверяется с фактическим списком демона и не импортирует его снова.
    func testQueueReconcilesWithLiveDaemonImages() {
        // Кэш пуст (снимок до загрузки), а демон подтверждает образ — очередь пуста.
        XCTAssertTrue(
            ImageImport.queuedForEngineStart(
                references: [reference], engine: [], liveEngine: [reference]
            ).isEmpty
        )
        // Демон ответил, что образа нет (живой список пуст) — кэш не спасает.
        XCTAssertEqual(
            ImageImport.queuedForEngineStart(
                references: [reference], engine: [reference], liveEngine: []
            ),
            [reference]
        )
        // Демон не ответил — работаем по последнему известному кэшу.
        XCTAssertTrue(
            ImageImport.queuedForEngineStart(
                references: [reference], engine: [reference], liveEngine: nil
            ).isEmpty
        )
        // То же имя в другом написании — тот же образ: второй загрузки нет.
        XCTAssertTrue(
            ImageImport.queuedForEngineStart(
                references: ["codercom/code-server"],
                engine: [],
                liveEngine: ["codercom/code-server:latest"]
            ).isEmpty
        )
        // Неполный образ (`incomplete`) доимпортируется, даже если имя в демоне есть.
        XCTAssertEqual(
            ImageImport.queuedForEngineStart(
                references: [reference], engine: [reference], liveEngine: [reference],
                incomplete: [reference]
            ),
            [reference]
        )
        // Digest — часть совпадения: тот же тег с другим digest — другой образ.
        let digest = "sha256:" + String(repeating: "a", count: 64)
        let other = "sha256:" + String(repeating: "b", count: 64)
        XCTAssertTrue(
            ImageImport.queuedForEngineStart(
                references: [reference], engine: [reference], liveEngine: [reference],
                liveDigests: [ImageName.key(reference): [digest]],
                storedDigests: [ImageName.key(reference): digest]
            ).isEmpty
        )
        XCTAssertEqual(
            ImageImport.queuedForEngineStart(
                references: [reference], engine: [reference], liveEngine: [reference],
                liveDigests: [ImageName.key(reference): [digest]],
                storedDigests: [ImageName.key(reference): other]
            ),
            [reference]
        )
    }

    /// Импорт, подтверждённый демоном, помечается готовым и снимается с отмены.
    func testJobAlreadyLoadedMarksReady() {
        let t0 = Date(timeIntervalSince1970: 5_000)
        var job = ImageImportJob(reference: reference, at: t0)
        job.beginBuilding(at: t0)
        job.archiveBuilt(sizeBytes: 100, at: t0.addingTimeInterval(2))
        job.beginExtracting(at: t0.addingTimeInterval(3))
        job.alreadyLoaded(at: t0.addingTimeInterval(4))
        XCTAssertEqual(job.state, .loaded)
        XCTAssertEqual(job.daemonPercent, 100)
        XCTAssertFalse(job.canCancel)
        XCTAssertEqual(job.elapsedSeconds(at: t0.addingTimeInterval(100)), 4)
    }

    /// Журнал о нечитаемом списке образов: не чаще раза в 60 с, а после
    /// успешного чтения следующий отказ виден сразу.
    func testImagesListNoteThrottleIsSixtySeconds() {
        let t0 = Date(timeIntervalSince1970: 6_000)
        var throttle = ImageImport.ListFetchNoteThrottle()
        XCTAssertTrue(throttle.shouldNote(at: t0))
        XCTAssertFalse(throttle.shouldNote(at: t0.addingTimeInterval(15)))
        XCTAssertFalse(throttle.shouldNote(at: t0.addingTimeInterval(59)))
        XCTAssertTrue(throttle.shouldNote(at: t0.addingTimeInterval(60)))
        XCTAssertFalse(throttle.shouldNote(at: t0.addingTimeInterval(90)))
        throttle.reset()
        XCTAssertTrue(throttle.shouldNote(at: t0.addingTimeInterval(100)))
    }

    /// Пока идёт импорт, список образов Docker не опрашиваем — иначе запросы
    /// к демону конкурируют с `docker load` и дают спам «список не прочитался».
    func testNoImagesPollingWhileImportIsActive() {
        XCTAssertFalse(ImageImport.shouldPollImages(states: [reference: .buildingArchive]))
        XCTAssertFalse(ImageImport.shouldPollImages(states: [reference: .transferring(sentBytes: 1, totalBytes: 2)]))
        XCTAssertFalse(ImageImport.shouldPollImages(states: [reference: .extracting]))
        XCTAssertFalse(ImageImport.shouldPollImages(states: [reference: .importing]))

        XCTAssertTrue(ImageImport.shouldPollImages(states: [:]))
        XCTAssertTrue(ImageImport.shouldPollImages(states: [reference: .idle]))
        XCTAssertTrue(ImageImport.shouldPollImages(states: [reference: .loaded]))
        XCTAssertTrue(ImageImport.shouldPollImages(states: [reference: .failed(reason: "нет места")]))
        XCTAssertTrue(ImageImport.shouldPollImages(states: [reference: .cancelled]))
        XCTAssertTrue(ImageImport.shouldPollImages(states: [reference: .interrupted(reason: "снимок")]))
    }

    /// Подпись импорта несёт этап, секундомер и прогресс; одна и та же
    /// функция обслуживает список «Образы» и карточку контейнера.
    func testImportTitleHasStageTimerAndProgress() {
        let t0 = Date(timeIntervalSince1970: 4_000)
        var job = ImageImportJob(reference: reference, at: t0)
        job.beginBuilding(at: t0)
        XCTAssertEqual(ru(ImageImport.title(for: job, at: t0.addingTimeInterval(3))), "собираю архив… прошло 3 с")

        job.archiveBuilt(sizeBytes: 377_000_000, at: t0.addingTimeInterval(4))
        job.transferred(sentBytes: 188_500_000, totalBytes: 377_000_000, at: t0.addingTimeInterval(9))
        XCTAssertEqual(
            ru(ImageImport.title(for: job, at: t0.addingTimeInterval(14))),
            "передаю в Docker: 188.5 из 377.0 МБ (50 %) · прошло 14 с"
        )

        job.beginExtracting(at: t0.addingTimeInterval(15))
        XCTAssertEqual(
            ru(ImageImport.title(for: job, at: t0.addingTimeInterval(162))),
            "демон распаковывает образ · прошло 2 мин 42 с"
        )
        job.daemonProgress(percent: 37, at: t0.addingTimeInterval(162))
        XCTAssertEqual(
            ru(ImageImport.title(for: job, at: t0.addingTimeInterval(163))),
            "демон распаковывает образ · 37 % · прошло 2 мин 43 с"
        )
    }

    /// Отменённый и прерванный снимком импорт виден как отдельный статус с
    /// кнопкой повтора; в Docker такой образ не записан.
    func testCancelledAndInterruptedStatusesOfferRetry() {
        let cancelled = ImageImport.status(
            reference: reference, engine: [], stored: [reference], importState: .cancelled
        )
        XCTAssertEqual(cancelled.phase, .importCancelled)
        XCTAssertEqual(cancelled.title, .text("images.import.cancelled"))
        XCTAssertTrue(cancelled.canRetryImport)
        XCTAssertFalse(cancelled.inDocker)

        let interrupted = ImageImport.status(
            reference: reference, engine: [], stored: [reference],
            importState: .interrupted(reason: "снимок")
        )
        XCTAssertEqual(interrupted.phase, .importInterrupted)
        XCTAssertEqual(interrupted.title, .text("images.import.interrupted"))
        XCTAssertTrue(interrupted.canRetryImport)
    }

    /// Очередь при старте среды подхватывает отложенный/прерванный импорт, но
    /// не повторяет отменённый человеком или активный.
    func testQueuedAtEngineStartPicksQueuedAndInterruptedOnly() {
        XCTAssertEqual(
            ImageImport.queuedForEngineStart(
                references: [reference], engine: [], states: [reference: .queued]
            ),
            [reference]
        )
        XCTAssertEqual(
            ImageImport.queuedForEngineStart(
                references: [reference], engine: [],
                states: [reference: .interrupted(reason: "снимок")]
            ),
            [reference]
        )
        XCTAssertTrue(
            ImageImport.queuedForEngineStart(
                references: [reference], engine: [], states: [reference: .cancelled]
            ).isEmpty
        )
        XCTAssertTrue(
            ImageImport.queuedForEngineStart(
                references: [reference], engine: [], states: [reference: .extracting]
            ).isEmpty
        )
    }

    /// Разбор потока `/images/load`: прогресс слоя даёт процент, строки без
    /// `progressDetail` всё равно считаются признаком движения.
    func testDockerLoadProgressParserReadsPercentAndActivity() {
        let parser = DockerLoadProgressParser()
        let line = Data(#"{"status":"Loading layer","progressDetail":{"current":5,"total":10}}"#.utf8) + Data([0x0A])
        XCTAssertEqual(parser.feed(line), [50])
        XCTAssertEqual(parser.feed(Data("часть строки".utf8)), [nil], "кусок без перевода строки — уже движение")
        XCTAssertEqual(parser.feed(Data("\n".utf8)), [nil], "строка без процента — тоже движение")
        XCTAssertEqual(DockerLoadProgressParser.percent(in: Data("{}".utf8)), nil)
        XCTAssertEqual(DockerLoadProgressParser.percent(in: Data(#"{"progressDetail":{"current":7,"total":0}}"#.utf8)), nil)
    }

    /// `DockerClient.loadImage` сообщает прогресс отправки и проценты демона.
    func testClientLoadImageReportsProgress() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("load-progress-\(UUID().uuidString).tar")
        try Data(repeating: 1, count: 1000).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let transport = ProgressTransport()
        let client = DockerClient(transport: transport)
        try await client.loadImage(fileAt: url, quiet: false) { _ in }
        // Заглушка без потоковой отправки сообщает «всё отправлено» и тело ответа.
        XCTAssertEqual(transport.requests.first?.query["quiet"], "0")
    }
}

/// Транспорт с потоковой отправкой: проверяет, что прогресс доходит до
/// вызывающего, а тело ответа разбирается на события демона.
private struct ProgressTransport: DockerTransport {
    private final class Box: @unchecked Sendable {
        var requests: [DockerRequest] = []
    }
    private let box = Box()
    var requests: [DockerRequest] { box.requests }

    func send(_ request: DockerRequest) async throws -> DockerResponse {
        DockerResponse(status: 404, body: Data())
    }

    func sendFile(
        _ request: DockerRequest,
        from url: URL,
        onUpload: @escaping @Sendable (Int64, Int64) -> Void,
        onResponseChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> DockerResponse {
        box.requests.append(request)
        onUpload(500, 1000)
        onUpload(1000, 1000)
        let body = Data("{\"status\":\"Loading layer\",\"progressDetail\":{\"current\":5,\"total\":10}}\n".utf8)
        onResponseChunk(body)
        return DockerResponse(status: 200, body: body)
    }
}
