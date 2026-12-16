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
