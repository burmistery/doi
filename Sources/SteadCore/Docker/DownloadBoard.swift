// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Одна загрузка образа. Единственный источник правды о ней.
///
/// Раньше состояние загрузки жило в двух местах: запись в модели и отдельная
/// строка «скачивается» в списке образов. Строку приходилось руками вставлять и
/// руками убирать, и любое обновление списка (или перезапуск интерфейса) могло
/// стереть её, пока загрузка ещё шла: строка пропадала из всех списков, а образ
/// потом появлялся уже скачанным (`t_f9169416`). Теперь запись — одна, в ядре, а
/// все места рисуются из неё: `DownloadBoard.rows(present:)` для списка образов,
/// сама запись для блока прогресса и карточки контейнера.
public struct ImageDownload: Equatable, Sendable, Codable, Identifiable {
    /// Что с загрузкой прямо сейчас.
    public enum State: String, Codable, Sendable {
        /// Идут байты.
        case running
        /// Байты не приходят дольше `DownloadBoard.stallAfter`: «нет данных,
        /// ждём». Загрузка при этом жива — обрывать её рано.
        case stalled
        /// Тишина дольше `DownloadBoard.interruptAfter` или обрыв задачи:
        /// прогресс сохранён, человек может продолжить.
        case interrupted
        /// Отказ с причиной (образ не для arm64, нет места): причина и прогресс
        /// остаются на месте, пока человек не закроет запись.
        case failed
        /// Образ скачан: строка списка уже стала настоящим образом, а запись
        /// ещё несколько секунд говорит «готов» — иначе загрузка молча
        /// превращается в готовый образ и человек не видит конца (`t_7d63356c`).
        case done
    }

    /// Имя образа так, как его просили скачать (`nginx:alpine`). Ключ записи:
    /// вторая запись на тот же образ не создаётся.
    public var reference: String
    /// Название сервиса, который начал загрузку. Пусто — скачали кнопкой.
    public var serviceTitle: String
    /// Сервис, ради которого идёт загрузка. nil — скачали кнопкой: такую
    /// загрузку удаление контейнера не отменяет, она не его.
    public var serviceID: String?
    /// Когда началась эта попытка: по этому времени считается время в блоке.
    public var startedAt: Date
    /// Когда последний раз пришли новости (байты, смена фазы). От неё считается
    /// тишина: «нет данных, ждём» и «прервано».
    public var lastDataAt: Date
    public var state: State
    /// Последний снимок прогресса: байты, слои, фаза. Проценты не убывают.
    public var progress: PullProgress?
    /// Причина отказа или обрыва словами.
    public var message: LocalizedMessage?
    /// Номер попытки, с единицы. Продолжение после обрыва — новая попытка, но
    /// уже скачанное не теряется.
    public var attempt: Int
    /// С какого мгновения скорость держится ниже `TransferTuning.slowSpeedBytesPerSecond`.
    /// `nil` — соединение не считалось медленным. Нужно, чтобы подсказка про
    /// мобильную сеть появлялась через 30 с, а не мигала на каждой паузе.
    public var slowSince: Date?
    /// Когда загрузка закончилась. По нему считается фактическое время и
    /// средняя скорость — «готов за 1 мин 40 с · 3,7 МБ/с» в конце.
    public var finishedAt: Date?

    public var id: String { reference }

    /// Подпись для экрана: короткое согласованное написание
    /// (`codercom/code-server:latest`). Ключ записи при этом канонический —
    /// сравнения и кэш идут по нему (`t_322a4e89`).
    public var display: String { ImageName.display(of: reference) }

    public init(
        reference: String,
        serviceTitle: String = "",
        serviceID: String? = nil,
        startedAt: Date,
        lastDataAt: Date? = nil,
        state: State = .running,
        progress: PullProgress? = nil,
        message: LocalizedMessage? = nil,
        attempt: Int = 1,
        slowSince: Date? = nil,
        finishedAt: Date? = nil
    ) {
        self.reference = reference
        self.serviceTitle = serviceTitle
        self.serviceID = serviceID
        self.startedAt = startedAt
        self.lastDataAt = lastDataAt ?? startedAt
        self.state = state
        self.progress = progress
        self.message = message
        self.attempt = attempt
        self.slowSince = slowSince
        self.finishedAt = finishedAt
    }

    // Имена, которыми загрузку зовёт интерфейс: одно значение — одна правда.

    public var snapshot: PullProgress? { progress }
    public var started: Date { startedAt }
    /// Идёт ли загрузка прямо сейчас (байты идут или ждём их).
    public var isRunning: Bool { state == .running || state == .stalled }
    /// Загрузка остановлена, но её можно продолжить с сохранённого места.
    public var canResume: Bool { state == .interrupted || state == .failed }
    /// Почему загрузка не удалась. nil — отказа не было.
    public var failure: LocalizedMessage? { state == .failed ? message : nil }

    /// Кто начал скачивание: словами, а не служебным «вручную».
    ///
    /// Имя сервиса — данные человека и подставляется как есть.
    public var sourceLabel: LocalizedMessage {
        serviceTitle.isEmpty
            ? .text("download.on.request")
            : LocalizedMessage("download.for.service", .text(serviceTitle))
    }

    /// Принимает снимок прогресса.
    ///
    /// Проценты и байты никогда не убывают: снимок хранится по максимуму. Рост
    /// знаменателя (нашли новые слои) число не откатывает — он отмечается как
    /// «размер уточняется». Продолжение после обрыва — та же шкала: уже
    /// показанное не должно исчезнуть, иначе человек решит, что качает заново.
    public mutating func apply(_ next: PullProgress, at date: Date = Date.distantPast) {
        var merged = next
        merged.attempt = attempt
        guard let current = progress else {
            progress = merged
            updateSpeed(state: next, at: date)
            return
        }
        merged.fraction = max(current.fraction, next.fraction)
        merged.downloadedBytes = max(current.downloadedBytes, next.downloadedBytes)
        merged.totalBytes = max(current.totalBytes, next.totalBytes)
        merged.layersDone = max(current.layersDone, next.layersDone)
        merged.layersKnown = max(current.layersKnown, next.layersKnown)
        merged.sizeRefined = current.sizeRefined || next.sizeRefined
        // Скорость и остаток — не «накопленное», а «текущее»: оценка живёт
        // последним отсчётом. Проценты по-прежнему только вверх.
        merged.bytesPerSecond = next.bytesPerSecond
        merged.secondsRemaining = next.secondsRemaining
        merged.activeLayers = next.activeLayers
        progress = merged
        updateSpeed(state: next, at: date)
    }

    /// Отмечает, с какого мгновения скорость медленная и когда — снова быстрая.
    ///
    /// Порог и выдержка — из `TransferTuning`: подсказка «возможно, мобильная
    /// сеть» должна появляться на устойчиво низкой скорости, а не на паузе
    /// между двумя кусками.
    private mutating func updateSpeed(state: PullProgress, at date: Date) {
        guard state.phase == .downloading, state.bytesPerSecond > 0 else { return }
        if state.bytesPerSecond < TransferTuning.slowSpeedBytesPerSecond {
            if slowSince == nil { slowSince = date }
        } else {
            slowSince = nil
        }
    }

    /// Сколько секунд скорость уже низкая. nil — не низкая (или не меряли).
    public func slowFor(at date: Date) -> TimeInterval? {
        guard let slowSince else { return nil }
        return max(0, date.timeIntervalSince(slowSince))
    }

    /// Фактическое время загрузки: от старта попытки до готовности.
    public func elapsed(at date: Date = Date()) -> TimeInterval {
        max(0, (finishedAt ?? date).timeIntervalSince(startedAt))
    }

    /// Средняя скорость за всю загрузку: объём, делённый на фактическое время.
    /// 0 — считать нечего (времени нет или объём неизвестен).
    public func averageBytesPerSecond(at date: Date = Date()) -> Double {
        guard let snapshot = progress, snapshot.totalBytes > 0 else { return 0 }
        let seconds = elapsed(at: date)
        guard seconds > 0 else { return 0 }
        return Double(snapshot.totalBytes) / seconds
    }
}

/// Все загрузки образов: одна модель на всё приложение.
///
/// Значимый тип с явными операциями: старт, снимок прогресса, тишина, обрыв,
/// отказ, готово. Время приходит снаружи — поэтому тишину и таймаут можно
/// проверить в тестах, не дожидаясь настоящих секунд.
public struct DownloadBoard: Equatable, Sendable, Codable {
    /// Сколько тишины в байтах считается «нет данных, ждём».
    public static let stallAfter: TimeInterval = 10
    /// Сколько тишины терпим до честного «прервано, продолжить».
    public static let interruptAfter: TimeInterval = 60
    /// Префикс id строки в списке образов: по нему видно, что образ ещё качается.
    public static let rowPrefix = "downloading-"

    public private(set) var records: [ImageDownload]

    public init(records: [ImageDownload] = []) {
        self.records = records
    }

    public var isEmpty: Bool { records.isEmpty }
    /// Загрузки, которые идут прямо сейчас (включая «нет данных, ждём»).
    public var active: [ImageDownload] { records.filter(\.isRunning) }

    /// Запись по имени образа. Сравнение — по канонической ссылке: `nginx` и
    /// `nginx:latest` — один образ, второй записи на него не бывает
    /// (`t_322a4e89`).
    public func record(_ reference: String) -> ImageDownload? {
        let key = ImageName.key(reference)
        return records.first { ImageName.key($0.reference) == key }
    }

    // MARK: - Ход загрузки

    /// Начинает загрузку. `nil` — такая загрузка уже идёт: второй записи на то
    /// же имя образа не будет (дедупликация).
    @discardableResult
    public mutating func start(
        reference: String,
        serviceTitle: String = "",
        serviceID: String? = nil,
        at date: Date
    ) -> ImageDownload? {
        // Ключ записи — короткое согласованное написание (`nginx:alpine`): одно
        // на образ, поэтому `nginx` и `nginx:latest` — одна загрузка, а не две.
        // Все сравнения при этом идут по канонической ссылке (`t_322a4e89`).
        let reference = ImageName.display(of: reference)
        if let existing = record(reference), existing.isRunning { return nil }
        let attempt = (record(reference)?.attempt ?? 0) + 1
        let fresh = ImageDownload(
            reference: reference,
            serviceTitle: serviceTitle,
            serviceID: serviceID,
            startedAt: date,
            attempt: attempt
        )
        replace(fresh)
        return fresh
    }

    /// Продолжает прерванную (или неудавшуюся) загрузку.
    ///
    /// Прогресс остаётся: уже скачанные слои лежат в хранилище, а показанные
    /// байты и проценты — точка, с которой продолжаем. Новая попытка, а не
    /// новая запись: второй строки того же образа не появляется.
    /// Скачанный образ (`done`) загрузкой не считается — начинается заново.
    @discardableResult
    public mutating func resume(_ reference: String, at date: Date) -> ImageDownload? {
        guard var existing = record(reference), existing.canResume else { return nil }
        existing.attempt += 1
        existing.state = .running
        existing.message = nil
        existing.startedAt = date
        existing.lastDataAt = date
        existing.progress?.attempt = existing.attempt
        // Прошлая скорость к новой попытке не относится: до первых байтов
        // остаток неизвестен, и придумывать его нельзя.
        existing.progress?.bytesPerSecond = 0
        existing.progress?.secondsRemaining = nil
        existing.progress?.activeLayers = 0
        // Медленная сеть прошлой попытки к новой не относится, и «готово» тоже.
        existing.slowSince = nil
        existing.finishedAt = nil
        replace(existing)
        return existing
    }

    /// Принимает снимок прогресса: байты пришли — загрузка жива.
    public mutating func apply(_ progress: PullProgress, to reference: String, at date: Date) {
        guard var existing = record(reference) else { return }
        existing.apply(progress, at: date)
        existing.lastDataAt = date
        if existing.state != .failed, existing.state != .done { existing.state = .running }
        replace(existing)
    }

    /// Отмечает, что загрузка жива, хотя байтов не было: приложение вернулось из
    /// фона. Пока оно спало, «тишина» была не про сеть, и объявлять её обрывом
    /// сразу после возврата — пугать зря. Отсчёт начинается заново, состояние не
    /// подменяется: байты придут — оно станет `running`, не придут — через
    /// минуту честное «прервано».
    public mutating func touch(_ reference: String, at date: Date) {
        guard var existing = record(reference) else { return }
        existing.lastDataAt = date
        replace(existing)
    }

    /// Раз в секунду: тишина в байтах. Возвращает записи, которые пора считать
    /// прерванными (их задачи вызывающий отменяет сам).
    /// Десять секунд тишины — «нет данных, ждём», загрузку не трогаем. Минута
    /// тишины — «прервано»: прогресс сохранён, человек продолжит кнопкой.
    @discardableResult
    public mutating func tick(
        now: Date,
        stallAfter: TimeInterval = DownloadBoard.stallAfter,
        interruptAfter: TimeInterval = DownloadBoard.interruptAfter
    ) -> [ImageDownload] {
        var interrupted: [ImageDownload] = []
        for index in records.indices {
            var record = records[index]
            guard record.isRunning else { continue }
            let silence = now.timeIntervalSince(record.lastDataAt)
            if silence >= interruptAfter {
                record.state = .interrupted
                // Причина называет этап: «застряло на проверке целостности»
                // человеку говорит больше, чем «нет данных».
                record.message = LocalizedMessage(
                    "download.interrupted.stall",
                    .message(DownloadStatus.stallText(record, silence: silence))
                )
                records[index] = record
                interrupted.append(record)
            } else if silence >= stallAfter, record.state != .stalled {
                record.state = .stalled
                records[index] = record
            }
        }
        return interrupted
    }

    // MARK: - Итоги

    /// Образ скачан: запись уходит, обычная строка списка остаётся за списком.
    public mutating func finish(_ reference: String) {
        let key = ImageName.key(reference)
        records.removeAll { ImageName.key($0.reference) == key }
    }

    /// Образ скачан, но запись пока остаётся — со статусом «готов».
    ///
    /// Строку списка такая запись не рисует (`rows` её пропускает): настоящий
    /// образ уже в списке, и вторая строка была бы дублем. Через несколько
    /// секунд вызывающий её убирает (`finish`).
    public mutating func complete(_ reference: String, at date: Date) {
        guard var existing = record(reference) else { return }
        existing.state = .done
        existing.lastDataAt = date
        existing.finishedAt = date
        existing.message = nil
        existing.slowSince = nil
        replace(existing)
    }

    /// Отказ с причиной: запись остаётся, чтобы причина была видна.
    public mutating func fail(_ reference: String, message: LocalizedMessage, at date: Date) {
        guard var existing = record(reference) else { return }
        existing.state = .failed
        existing.message = message
        existing.lastDataAt = date
        replace(existing)
    }

    /// Обрыв: прогресс сохранён, загрузку можно продолжить.
    public mutating func interrupt(_ reference: String, message: LocalizedMessage, at date: Date) {
        guard var existing = record(reference) else { return }
        existing.state = .interrupted
        existing.message = message
        existing.lastDataAt = date
        replace(existing)
    }

    /// Отмена человеком: записи больше нет, строки в списке тоже.
    public mutating func cancel(_ reference: String) {
        let key = ImageName.key(reference)
        records.removeAll { ImageName.key($0.reference) == key }
    }

    /// Человек закрыл сообщение об отказе или об обрыве.
    public mutating func dismiss(_ reference: String) {
        let key = ImageName.key(reference)
        records.removeAll { ImageName.key($0.reference) == key }
    }

    /// После перезапуска приложения задач загрузки нет: всё, что шло, стало
    /// «прервано» с сохранённым прогрессом. Пустоты не бывает — строка и кнопка
    /// «Продолжить» на месте. Записи «готов» убираются: образ уже в списке, а
    /// «готов» из прошлого запуска — сообщение ни о чём.
    public mutating func restoreAfterRelaunch() {
        records.removeAll { $0.state == .done }
        for index in records.indices where records[index].isRunning {
            records[index].state = .interrupted
            records[index].message = .text("download.interrupted.relaunch")
        }
    }

    // MARK: - Строки списка

    /// Строки «скачивается» для списка образов.
    ///
    /// Список приходит от движка и из хранилища iPhone — про идущую загрузку не
    /// знает ни тот, ни другой. Поэтому строки считаются из записей: пока запись
    /// есть, строка есть; переключение вкладок и обновление списка её не сотрут.
    /// Образ, который уже виден в списке (свершившийся факт важнее), второй
    /// строкой не дублируется.
    public func rows(present known: [ImageSummary] = []) -> [ImageSummary] {
        // Строка «качается» не дублирует образ, который уже в списке под другим
        // написанием: сравнение по канонической ссылке (`t_322a4e89`).
        let present = Set(known.flatMap(\.repoTags).map(ImageName.key))
        return records
            .filter { $0.state != .failed && $0.state != .done }
            .filter { !present.contains(ImageName.key($0.reference)) }
            .sorted { $0.startedAt < $1.startedAt }
            .map {
                ImageSummary(
                    id: Self.rowID($0.reference),
                    repoTags: [$0.reference],
                    sizeBytes: 0,
                    // Строка идущей загрузки — не образ ни в хранилище, ни в
                    // Docker: признаков у неё нет, иначе карточка обещала бы
                    // «в Docker» до того, как образ там оказался.
                    inStore: false,
                    inDocker: false
                )
            }
    }

    public static func rowID(_ reference: String) -> String { rowPrefix + reference }

    /// Имя образа по id строки списка. nil — строка не про загрузку.
    public static func reference(fromRow id: String) -> String? {
        guard id.hasPrefix(rowPrefix) else { return nil }
        let reference = String(id.dropFirst(rowPrefix.count))
        return reference.isEmpty ? nil : reference
    }

    // MARK: - Диск

    /// Файл переживает перезапуск интерфейса: версия, чтобы будущий формат не
    /// читался как мусор.
    private struct Document: Codable {
        var version: Int
        var records: [ImageDownload]
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(Document(version: 1, records: records))
    }

    public init(decoding data: Data) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(Document.self, from: data)
        self.init(records: document.records)
    }

    private mutating func replace(_ record: ImageDownload) {
        let key = ImageName.key(record.reference)
        if let index = records.firstIndex(where: { ImageName.key($0.reference) == key }) {
            records[index] = record
        } else {
            records.append(record)
        }
    }
}
