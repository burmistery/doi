// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Снимок прогресса скачивания образа: байты, слои, фаза.
///
/// Одно значение вместо голой доли — чтобы интерфейс мог показать опору на
/// реальность («скачано 42 из 118 МБ, слоёв 3 из 7»), а не только проценты.
public struct PullProgress: Equatable, Sendable, Codable {
    /// Что сейчас делает демон. Байты есть только на `downloading`.
    public enum Phase: String, Codable, Sendable {
        /// Ни размеров, ни слоёв ещё нет: ждём первый ответ реестра.
        case starting
        /// Идёт скачивание слоёв — есть байты.
        case downloading
        /// Байты скачаны, идёт распаковка слоёв: процентов честных нет.
        case extracting
        /// Все слои скачаны, проверяем, что каждый блоб на месте и по digest.
        case verifying
        /// Всё скачано, демон дописывает образ и считает контрольную сумму.
        case registering
    }

    /// Сколько уже скачано, байты.
    public var downloadedBytes: Int64
    /// Сколько всего качать, байты. Растёт, пока реестр отдаёт новые слои.
    public var totalBytes: Int64
    /// Доля 0…1; в рамках одной попытки **никогда не убывает**.
    public var fraction: Double
    /// Слоёв скачано целиком.
    public var layersDone: Int
    /// Слоёв известно.
    public var layersKnown: Int
    /// Что происходит прямо сейчас.
    public var phase: Phase
    /// Знаменатель вырос после того, как проценты уже показывали: размер
    /// уточнился, и об этом надо сказать, а не молча откатить число назад.
    public var sizeRefined: Bool
    /// Номер попытки скачивания, с единицы. Вторая попытка — это новое
    /// состояние (обрыв связи, перезапуск движка), и показывать её надо словами.
    public var attempt: Int
    /// Скорость по последнему окну, байт в секунду. 0 — оценить нечем.
    /// Нужна, чтобы «осталось ~N с» считалось от реальности, а не от начала.
    public var bytesPerSecond: Double
    /// Сколько ещё секунд при текущей скорости. nil — данных для оценки нет
    /// (первый миг, пауза в сети): тогда интерфейс молчит, а не выдумывает.
    public var secondsRemaining: Int?
    /// Сколько слоёв качается прямо сейчас. Больше одного — загрузка
    /// параллельная, и это видно и в интерфейсе, и в журнале.
    public var activeLayers: Int

    public init(
        downloadedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        fraction: Double = 0,
        layersDone: Int = 0,
        layersKnown: Int = 0,
        phase: Phase = .starting,
        sizeRefined: Bool = false,
        attempt: Int = 1,
        bytesPerSecond: Double = 0,
        secondsRemaining: Int? = nil,
        activeLayers: Int = 0
    ) {
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.fraction = fraction
        self.layersDone = layersDone
        self.layersKnown = layersKnown
        self.phase = phase
        self.sizeRefined = sizeRefined
        self.attempt = attempt
        self.bytesPerSecond = bytesPerSecond
        self.secondsRemaining = secondsRemaining
        self.activeLayers = activeLayers
    }

    /// Старые `downloads.json` писались без скорости и остатка: читаем их как
    /// «оценки нет», а не теряем прогресс целиком из-за двух новых полей.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        downloadedBytes = try container.decode(Int64.self, forKey: .downloadedBytes)
        totalBytes = try container.decode(Int64.self, forKey: .totalBytes)
        fraction = try container.decode(Double.self, forKey: .fraction)
        layersDone = try container.decode(Int.self, forKey: .layersDone)
        layersKnown = try container.decode(Int.self, forKey: .layersKnown)
        phase = try container.decode(Phase.self, forKey: .phase)
        sizeRefined = try container.decode(Bool.self, forKey: .sizeRefined)
        attempt = try container.decode(Int.self, forKey: .attempt)
        bytesPerSecond = try container.decodeIfPresent(Double.self, forKey: .bytesPerSecond) ?? 0
        secondsRemaining = try container.decodeIfPresent(Int.self, forKey: .secondsRemaining)
        activeLayers = try container.decodeIfPresent(Int.self, forKey: .activeLayers) ?? 0
    }

    /// Есть ли за что зацепиться глазами: размеры слоёв уже пришли.
    public var hasBytes: Bool { totalBytes > 0 }

    /// Есть ли честная оценка скорости и остатка.
    public var hasEstimate: Bool { bytesPerSecond > 0 && secondsRemaining != nil }
}

/// Считает прогресс скачивания образа из потока Docker.
///
/// `POST /images/create` отвечает NDJSON-строками вида
/// `{"status":"Downloading","progressDetail":{"current":1024,"total":4096},"id":"layer"}`.
/// Складываем `current` и `total` по слоям: сумма даёт «сколько всего скачано»
/// и «сколько всего качать», а не прогресс одного слоя.
///
/// Две ловушки, из-за которых проценты скачут назад (`t_8b298614`):
/// 1. **Растущий знаменатель.** Пока реестр отдаёт манифест, слои находятся
///    постепенно: `total` прибавляется, а `current` — ещё нет. Честная дробь
///    падает (80 → 60 → 2). Поэтому показываемая доля берётся по максимуму
///    (`highWater`) и не убывает, а рост знаменателя отмечается как
///    «размер уточняется».
/// 2. **Повтор слоя.** Демон может начать слой заново (смена соединения) и
///    прислать `current` меньше прежнего. По слою храним максимум, поэтому
///    общая сумма не уменьшается.
final class PullProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    /// Максимум скачанного по каждому слою: повтор слоя не откатывает сумму.
    private var downloaded: [String: Int64] = [:]
    /// Максимум известного размера по слою.
    private var expected: [String: Int64] = [:]
    /// Последний статус слоя: по нему видно фазу (скачивание/распаковка).
    private var status: [String: String] = [:]

    /// Показываемая доля — только вверх.
    private var highWater: Double = 0
    /// Проценты уже показывали, а знаменатель после этого вырос.
    private var denominatorGrew = false
    /// Сколько байт было в знаменателе на прошлом событии.
    private var lastTotal: Int64 = 0
    /// Текущая попытка: перезапуск движка — это новое состояние, не откат.
    private let attempt: Int

    init(attempt: Int = 1) {
        self.attempt = attempt
    }

    /// Текущий снимок прогресса. `nil` — ещё не было ни одного события.
    var snapshot: PullProgress? {
        lock.lock()
        defer { lock.unlock() }
        return makeSnapshot()
    }

    func consume(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer = buffer[buffer.index(after: newline)...]
            handle(line: Data(line))
        }
    }

    private func handle(line: Data) {
        guard !line.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        else { return }
        let key = (object["id"] as? String) ?? "all"
        if let progress = object["progressDetail"] as? [String: Any] {
            if let value = Self.int64(progress["current"]) {
                downloaded[key] = max(downloaded[key] ?? 0, value)
            }
            if let value = Self.int64(progress["total"]), value > 0 {
                expected[key] = max(expected[key] ?? 0, value)
            }
        }
        if let value = object["status"] as? String {
            status[key] = value
        }
    }

    private func makeSnapshot() -> PullProgress? {
        guard !downloaded.isEmpty || !expected.isEmpty || !status.isEmpty else { return nil }

        // Слой, о котором демон сказал «готов», скачан целиком — даже если
        // последнего `current` не прислал (а он часто не присылает: за ним идёт
        // `Pull complete` без `progressDetail`). Без этого сумма «скачано X из
        // Y» застревала на 96 % при 27 из 28 МБ, хотя качать было уже нечего.
        let bytes = downloaded.map { key, value in
            guard isLayerDone(key) else { return value }
            return max(value, expected[key] ?? value)
        }.reduce(0, +)
        let total = expected.values.reduce(0, +)
        // Байты важнее статуса: пока идут байты, это скачивание, и процент
        // пересчитывается. Когда байт нет — показываем фазу и слои.
        var fraction = highWater
        if total > 0 {
            fraction = max(fraction, min(Double(bytes) / Double(total), 0.99))
        } else if bytes == 0 {
            fraction = highWater
        }
        // Рост знаменателя после показанного числа — «размер уточняется».
        if total > lastTotal, lastTotal > 0, highWater > 0 {
            denominatorGrew = true
        }
        lastTotal = total
        highWater = fraction

        let done = status.filter { $0.key != "all" && Self.isDone($0.value) }.count
        let known = Set(downloaded.keys).union(expected.keys)
            .union(status.keys.filter { $0 != "all" })
        return PullProgress(
            downloadedBytes: bytes,
            totalBytes: total,
            fraction: fraction,
            layersDone: done,
            layersKnown: known.count,
            phase: phase(bytes: bytes, total: total),
            sizeRefined: denominatorGrew,
            attempt: attempt
        )
    }

    /// Слой, про который демон сказал, что он уже на месте.
    private func isLayerDone(_ key: String) -> Bool {
        guard let value = status[key] else { return false }
        return Self.isDone(value)
    }

    private func phase(bytes: Int64, total: Int64) -> PullProgress.Phase {
        let active = status.values
        if active.contains(where: { Self.isTransferring($0) }) {
            return bytes > 0 ? .downloading : .starting
        }
        if active.contains("Extracting") {
            return .extracting
        }
        if total > 0, bytes >= total { return .registering }
        return bytes > 0 ? .downloading : .starting
    }

    /// Слой закончен: качать и распаковывать больше нечего.
    private static func isDone(_ status: String) -> Bool {
        status == "Pull complete"
            || status == "Already exists"
            || status == "Layer already exists"
    }

    /// По слою идут байты прямо сейчас.
    private static func isTransferring(_ status: String) -> Bool {
        status == "Downloading"
            || status == "Verifying Checksum"
            || status == "Download complete"
            || status == "Pulling fs layer"
            || status == "Waiting"
            || status == "Retrying in 5 seconds"
            || status == "Retrying in 10 seconds"
    }

    private static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        return nil
    }
}
