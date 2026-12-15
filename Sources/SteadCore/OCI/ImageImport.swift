// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что делать с образом, который нужен контейнеру.
///
/// Три случая и только три: образ уже в демоне, образ лежит в хранилище iPhone
/// и его надо импортировать, образа нет нигде. До `t_969daa28` проверка знала
/// только демон, поэтому скачанный на iPhone образ при запуске контейнера снова
/// «предлагался к скачиванию».
public enum ImageImportPlan: Equatable, Sendable {
    /// Образ в демоне — запускаем сразу.
    case present
    /// Образ в хранилище iPhone, но не в демоне — импортировать (`docker load`).
    case importFromStore
    /// Образа нет нигде — единственный случай, когда предлагаем скачать.
    case download
}

/// Что происходит с импортом конкретного образа прямо сейчас.
public enum ImageImportState: Equatable, Sendable {
    /// Импорт не начинался (или ждёт старта среды).
    case idle
    /// В очереди: ждёт, пока закончится предыдущий импорт или поднимется среда.
    case queued
    /// Собираем docker-archive из OCI-хранилища на телефоне.
    case buildingArchive
    /// Передаём архив в Docker: сколько байтов уже ушло и сколько всего.
    case transferring(sentBytes: Int64, totalBytes: Int64)
    /// Архив передан, демон распаковывает слои.
    case extracting
    /// Идёт `docker load` (старое общее состояние; сохранено для совместимости).
    case importing
    /// `docker load` закончился и `docker image inspect` подтвердил образ.
    case loaded
    /// Импорт не удался: причина словами, человеку показывается с «Повторить импорт».
    case failed(reason: String)
    /// Человек отменил импорт: можно запустить заново.
    case cancelled
    /// Импорт прерван паузой/снимком: повторится при возврате на экран.
    case interrupted(reason: String)
}

/// Честный статус образа для интерфейса: он и подпись, и решение о кнопках.
///
/// Статус — производная от наблюдаемого состояния (что ответил демон, что лежит
/// в хранилище, что происходит с импортом), а не сохранённый флаг: иначе UI
/// показывал бы «в хранилище» для образа, который уже загружен, и наоборот.
///
/// Здесь же два признака места — «в хранилище» и/или «в Docker» (`t_7d63356c`):
/// раздел «Образы» показывает всё, что реально доступно, и одна строка может
/// лежать сразу в двух местах. Подпись и признаки — одна модель, а не третья
/// реализация рядом с импортом.
public struct ImageStatus: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Нет ни в демоне, ни в хранилище.
        case missing
        /// Лежит в хранилище iPhone, в демоне его нет.
        case stored
        /// Идёт импорт в демон.
        case importing
        /// Подтверждён в демоне.
        case loaded
        /// Импорт не удался.
        case importFailed
        /// Импорт отменён человеком.
        case importCancelled
        /// Импорт прерван снимком/паузой.
        case importInterrupted
    }

    public var phase: Phase
    /// Подпись для строки списка. `nil` — говорить нечего (образа нет нигде).
    public var title: LocalizedMessage?
    /// Причина отказа импорта — только у `.importFailed`.
    public var failureReason: String?
    /// Образ лежит в хранилище iPhone.
    public var inStore: Bool
    /// Образ есть в Docker.
    public var inDocker: Bool
    /// Живой импорт, если он идёт: из него подпись берёт секундомер и прогресс.
    public var importJob: ImageImportJob?
    /// Идёт быстрая запись слоёв в диск данных — стадия видна в той же
    /// строке статуса, что и `docker load` (без отдельной косметики).
    public var layerFill: LayerFillStatus?

    public init(
        phase: Phase,
        title: LocalizedMessage?,
        failureReason: String? = nil,
        inStore: Bool = false,
        inDocker: Bool = false,
        importJob: ImageImportJob? = nil,
        layerFill: LayerFillStatus? = nil
    ) {
        self.phase = phase
        self.title = title
        self.failureReason = failureReason
        self.inStore = inStore
        self.inDocker = inDocker
        self.importJob = importJob
        self.layerFill = layerFill
    }

    /// Подпись на момент `now`: секундомер и процент идут от живой метки, а не
    /// от последнего ответа движка.
    public func title(at now: Date) -> LocalizedMessage? {
        guard let job = importJob, phase == .importing else { return title }
        return ImageImport.title(for: job, at: now)
    }

    /// Метка для тикающего секундомера (`TickingText`).
    public var timerAnchor: Date? { importJob?.timer.tickAnchor }

    /// Предложение скачать — единственный случай, когда образа нет нигде.
    public var canDownload: Bool { phase == .missing }
    /// «Повторить импорт» — после отказа, отмены или прерывания снимком.
    public var canRetryImport: Bool {
        phase == .importFailed || phase == .importCancelled || phase == .importInterrupted
    }
    /// Импорт уже идёт: второй раз его не запускаем.
    public var isImporting: Bool { phase == .importing }
    /// Импорт можно отменить: он собирает архив, передаёт байты или ждёт демона.
    public var canCancel: Bool { importJob?.canCancel ?? false }

    /// Признаки места словами: «в хранилище», «в Docker» или оба.
    /// `nil` — образа нет нигде.
    public var presence: LocalizedMessage? {
        ImageStatus.presence(inStore: inStore, inDocker: inDocker)
    }

    /// Те же слова без строки списка: ими пользуются и правила, и интерфейс.
    public static func presence(inStore: Bool, inDocker: Bool) -> LocalizedMessage? {
        switch (inStore, inDocker) {
        case (true, true): return .text("images.presence.both")
        case (true, false): return .text("images.presence.store")
        case (false, true): return .text("images.presence.docker")
        case (false, false): return nil
        }
    }
}

/// Правила «где образ и что с ним делать». Ядро без SwiftUI и без движка —
/// поэтому три случая проверки запускаются тестами на Linux.
public enum ImageImport {
    /// Развилка запуска контейнера.
    ///
    /// Порядок важен: демон — первый источник правды. Если он образ подтвердил,
    /// импортировать нечего, даже когда в хранилище лежит та же ссылка. И
    /// наоборот: непустое хранилище — это уже не повод предлагать скачивание.
    public static func plan(
        reference: String,
        engine: Set<String>,
        stored: Set<String>
    ) -> ImageImportPlan {
        // Сравнение — по канонической ссылке, а не строкой: `codercom/code-server`
        // и `codercom/code-server:latest` — один образ, и второй загрузки быть не
        // должно (`t_322a4e89`).
        let wanted = ImageName.key(reference)
        if engine.contains(where: { ImageName.key($0) == wanted }) { return .present }
        if stored.contains(where: { ImageName.key($0) == wanted }) { return .importFromStore }
        return .download
    }

    /// Имя, под которым образ лежит в хранилище iPhone: то же правило сравнения,
    /// что в ``plan(reference:engine:stored:)``.
    ///
    /// Нужно вызывающему: импорт (`docker load`) ищет архив в индексе по тому
    /// написанию, которое записано при скачивании, а не по канонической ссылке.
    public static func storedSpelling(of reference: String, in stored: [String]) -> String? {
        let wanted = ImageName.key(reference)
        return stored.first { ImageName.key($0) == wanted }
    }

    /// Статус строки списка образов.
    ///
    /// Отказ импорта не перекрывает «есть в демоне»: если образ всё-таки
    /// загрузился, статус честный «загружен», а старая ошибка — история.
    /// Импорт в процессе тоже старше хранилища: иначе строка говорила бы
    /// «в хранилище», пока идёт `docker load`.
    public static func status(
        reference: String,
        engine: Set<String>,
        stored: Set<String>,
        importState: ImageImportState = .idle,
        job: ImageImportJob? = nil,
        layerFill: LayerFillStatus? = nil,
        now: Date = Date()
    ) -> ImageStatus {
        let wanted = ImageName.key(reference)
        return status(
            reference: reference,
            inStore: stored.contains(where: { ImageName.key($0) == wanted }),
            inDocker: engine.contains(where: { ImageName.key($0) == wanted }),
            importState: job?.state ?? importState,
            job: job,
            layerFill: layerFill,
            now: now
        )
    }

    /// То же по признакам места строки списка: они уже посчитаны при сведении
    /// хранилища и движка (`ImageCatalog.merge`), и второй раз гадать по тегам
    /// незачем.
    public static func status(
        reference: String,
        inStore: Bool,
        inDocker: Bool,
        importState: ImageImportState = .idle,
        job: ImageImportJob? = nil,
        layerFill: LayerFillStatus? = nil,
        now: Date = Date()
    ) -> ImageStatus {
        let effective = job?.state ?? importState
        if inDocker {
            // В Docker образ есть — значит, запускать можно сразу; подпись
            // называет место (одно или оба), а не действие.
            return ImageStatus(
                phase: .loaded,
                title: ImageStatus.presence(inStore: inStore, inDocker: true),
                inStore: inStore,
                inDocker: true
            )
        }
        if let layerFill {
            // Быстрая запись слоёв идёт в той же модели, что и импорт:
            // карточка и раздел «Образы» показывают стадию без особого UI.
            return ImageStatus(
                phase: .importing,
                title: layerFill.message,
                inStore: inStore,
                inDocker: false,
                layerFill: layerFill
            )
        }
        switch effective {
        case .failed(let reason):
            return ImageStatus(
                phase: .importFailed,
                // Причина — ответ Docker как есть; переводится только фраза.
                title: LocalizedMessage("images.import.failed", .text(reason)),
                failureReason: reason,
                inStore: inStore,
                inDocker: false
            )
        case .cancelled:
            return ImageStatus(
                phase: .importCancelled,
                title: .text("images.import.cancelled"),
                inStore: inStore,
                inDocker: false
            )
        case .interrupted:
            return ImageStatus(
                phase: .importInterrupted,
                title: .text("images.import.interrupted"),
                inStore: inStore,
                inDocker: false
            )
        case .queued, .buildingArchive, .transferring, .extracting, .importing:
            let title: LocalizedMessage
            if let job {
                title = ImageImport.title(for: job, at: now)
            } else {
                title = .text("status.importing.image")
            }
            return ImageStatus(
                phase: .importing,
                title: title,
                inStore: inStore,
                inDocker: false,
                importJob: job
            )
        case .idle, .loaded:
            // `.loaded` без образа в демоне — рассинхрон (образ удалили из
            // Docker руками). Правду говорит демон: образ снова в хранилище.
            break
        }
        guard inStore else {
            return ImageStatus(phase: .missing, title: nil)
        }
        return ImageStatus(
            phase: .stored,
            title: .text("images.presence.store"),
            inStore: true,
            inDocker: false
        )
    }

    /// Подпись живого импорта: этап, секундомер, а на передаче — ещё и
    /// «X из Y МБ (N %)». Одна функция для списка «Образы» и карточки
    /// контейнера — поэтому показания не расходятся.
    public static func title(for job: ImageImportJob, at now: Date) -> LocalizedMessage {
        let elapsed = Elapsed.message(job.elapsedSeconds(at: now))
        switch job.state {
        case .queued:
            return .text("images.import.queued")
        case .buildingArchive:
            return LocalizedMessage("images.import.building", .message(elapsed))
        case .transferring(let sent, let total):
            guard total > 0 else {
                return LocalizedMessage("images.import.transferring.unknown", .message(elapsed))
            }
            let percent = max(0, min(100, Int((Double(sent) / Double(total) * 100).rounded())))
            return LocalizedMessage(
                "images.import.transferring",
                .text(megabytes(sent)),
                .text(megabytes(total)),
                .number(percent),
                .message(elapsed)
            )
        case .extracting, .importing:
            if let percent = job.daemonPercent {
                return LocalizedMessage(
                    "images.import.extracting.percent",
                    .number(percent),
                    .message(elapsed)
                )
            }
            return LocalizedMessage("images.import.extracting", .message(elapsed))
        case .loaded:
            return .text("images.presence.both")
        case .failed(let reason):
            return LocalizedMessage("images.import.failed", .text(reason))
        case .cancelled:
            return .text("images.import.cancelled")
        case .interrupted:
            return .text("images.import.interrupted")
        case .idle:
            return .text("images.presence.store")
        }
    }

    private static func megabytes(_ bytes: Int64) -> String {
        String(format: "%.1f", Double(max(bytes, 0)) / 1_000_000)
    }

    /// Опрашивать ли `GET /images/json` при таком наборе импортов.
    ///
    /// Пока `docker load` идёт, список образов не спрашиваем: запрос к демону
    /// конкурирует с распаковкой, а ответ «только хранилище» каждые 15 секунд
    /// давал спам «список образов Docker не прочитался» и расхождение статусов.
    public static func shouldPollImages(states: [String: ImageImportState]) -> Bool {
        !states.values.contains { state in
            switch state {
            case .buildingArchive, .transferring, .extracting, .importing:
                return true
            case .idle, .queued, .loaded, .failed, .cancelled, .interrupted:
                return false
            }
        }
    }

    /// Ограничитель журнала «список образов Docker не прочитался»: не чаще
    /// раза в `interval` секунд. Раньше сообщение повторялось на каждом опросе
    /// раз в 15 с, даже после отмены/зависания импорта (`t_cacac10e`).
    public struct ListFetchNoteThrottle: Equatable, Sendable {
        public static let defaultInterval: TimeInterval = 60
        public let interval: TimeInterval
        private var lastAt: Date?

        public init(interval: TimeInterval = ListFetchNoteThrottle.defaultInterval) {
            self.interval = interval
        }

        /// `true` — пора писать в журнал (и запомнить момент).
        public mutating func shouldNote(at now: Date) -> Bool {
            if let lastAt, now.timeIntervalSince(lastAt) < interval { return false }
            lastAt = now
            return true
        }

        /// Список прочитался — следующий отказ скажем сразу.
        public mutating func reset() {
            lastAt = nil
        }
    }

    /// Что импортировать сразу после готовности среды.
    ///
    /// Берём всё, что лежит в хранилище и чего нет в демоне. Отказ прошлой
    /// попытки не повторяем здесь: его повторяет человек кнопкой. Среда
    /// запустилась заново — это новая попытка, и снимать `failed` должен тот,
    /// кто её начал (`AppModel`), а не этот расчёт: правило про очередь не
    /// должно само решать, когда прощать ошибку.
    public static func queuedForEngineStart(
        references: [String],
        engine: Set<String>,
        liveEngine: Set<String>? = nil,
        states: [String: ImageImportState] = [:],
        liveDigests: [String: Set<String>] = [:],
        storedDigests: [String: String] = [:],
        incomplete: Set<String> = [],
        shared: Set<String> = []
    ) -> [String] {
        // Сверка с фактическим списком демона: если он ответил, правда — его
        // список, а не кэш. После восстановления снимка кэш мог не знать об
        // уже загруженном образе, и очередь импортировала его второй раз
        // (`t_cacac10e`). Сверяем по каноническому имени и digest: одинаковое
        // имя с другим digest — не тот образ, а неполный образ доимпортируется.
        let truth = liveEngine ?? engine
        var seen = Set<String>()
        var result: [String] = []
        for reference in references {
            // Ключ — каноническая ссылка: `nginx` и `nginx:latest` в очередь не
            // встают дважды (`t_322a4e89`).
            let key = ImageName.key(reference)
            guard seen.insert(key).inserted else { continue }
            // Образ на ro-диске (Store/oci.iso → /mnt/steadimg) гость
            // подключает сам до старта dockerd — `docker load` для него не нужен.
            if shared.contains(key) { continue }
            let storedDigest = storedDigests.first { ImageName.key($0.key) == key }?.value
            guard !isFullyPresent(
                reference: reference,
                storedDigest: storedDigest,
                engine: truth,
                liveDigests: liveDigests,
                incomplete: incomplete
            ) else { continue }
            switch states[reference] {
            case .importing?, .buildingArchive?, .transferring?, .extracting?, .failed?, .cancelled?:
                continue
            case .idle?, .queued?, .interrupted?, .loaded?, nil:
                result.append(reference)
            }
        }
        return result
    }

    /// Канонические имена образов, которые лежат в OCI-складе `Store/oci`,
    /// доступном гостю с ro-диска (`Store/oci.iso`, virtio-blk). Образ
    /// считается доступным, только если есть `oci-layout`, запись в `index.json`
    /// и все блобы (манифест, конфиг, слои) — иначе гость его не подхватит, и
    /// очередь `docker load` остаётся фолбэком.
    public static func sharedKeys(in layout: ImageLayout) -> Set<String> {
        let manager = FileManager.default
        guard manager.fileExists(atPath: layout.layoutURL.path),
              manager.fileExists(atPath: layout.indexURL.path),
              let descriptors = try? layout.images() else { return [] }
        var keys = Set<String>()
        for descriptor in descriptors {
            guard let reference = descriptor.reference else { continue }
            let digests = layout.reachableDigests(from: descriptor)
            guard !digests.isEmpty,
                  digests.allSatisfy({ layout.hasBlob($0) }) else { continue }
            keys.insert(ImageName.key(reference))
        }
        return keys
    }

    /// Образ полностью есть в Docker: каноническое имя совпало, digest (если
    /// движок его сообщил) совпал, и образ не помечен неполным.
    ///
    /// Неполный образ (`incomplete`, например после отмены импорта) должен
    /// доимпортироваться, поэтому он не считается присутствующим. Если демон
    /// не прислал digest'ов (локально загруженный архив), решает имя.
    public static func isFullyPresent(
        reference: String,
        storedDigest: String? = nil,
        engine: Set<String>,
        liveDigests: [String: Set<String>] = [:],
        incomplete: Set<String> = []
    ) -> Bool {
        let key = ImageName.key(reference)
        if incomplete.contains(where: { ImageName.key($0) == key }) { return false }
        guard engine.contains(where: { ImageName.key($0) == key }) else { return false }
        guard let storedDigest, !storedDigest.isEmpty,
              let daemon = liveDigests[key], !daemon.isEmpty else { return true }
        return daemon.contains(storedDigest)
    }
}
