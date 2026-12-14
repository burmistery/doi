// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Числа загрузки образов в одном месте: их читают и загрузчик, и интерфейс.
///
/// Размер блока записи и число одновременных слоёв раньше жили в голове у
/// каждого по-своему: сеть отдавала куски по 16–64 КБ, и каждый кусок писался
/// отдельным `write` — на 372-мегабайтном `code-server` это тысячи мелких
/// записей вместо трёхсот крупных.
public enum TransferTuning {
    /// Один блок записи на диск: 1 МиБ.
    ///
    /// Сеть всё равно отдаёт куски мельче — их складываем в этот буфер и пишем
    /// одним `write`. Мельче 0,5 МиБ смысла нет: выигрыш уже получен, а память
    /// на четыре слоя тратится зря.
    public static let writeBufferBytes = 1 << 20
    /// Сколько слоёв качать одновременно.
    ///
    /// Четыре — компромисс: три-четыре соединения дают рост на длинном тонком
    /// канале, а больше упирается в предел соединений к одному хосту
    /// (`httpMaximumConnectionsPerHost`) и в процессор телефона.
    public static let maxConcurrentLayers = 4
    /// Скорость, ниже которой соединение считается медленным (1 МБ/с).
    public static let slowSpeedBytesPerSecond: Double = 1_048_576
    /// Сколько такая скорость должна продержаться, чтобы об этом сказать.
    public static let slowSpeedAfter: TimeInterval = 30
}

/// Что качать и в каком порядке.
///
/// Отдельный тип, чтобы правила очереди — «не дважды один слой», «уже
/// скачанное не качаем», «крупные первыми» — были в одном месте и проверялись
/// тестами, а не выводились из порядка `for` в загрузчике.
public struct LayerSchedule: Equatable, Sendable {
    /// Сколько слоёв одновременно.
    public var concurrency: Int

    public static let standard = LayerSchedule(concurrency: TransferTuning.maxConcurrentLayers)

    public init(concurrency: Int = TransferTuning.maxConcurrentLayers) {
        self.concurrency = max(1, concurrency)
    }

    /// Очередь загрузки: без повторов digest, без уже лежащих блобов.
    ///
    /// Повторы бывают не только из-за ошибки реестра: один и тот же слой
    /// встречается в нескольких образах, и если бы качали «как в манифесте», то
    /// при склейке двух манифестов слой поехал бы дважды. Крупные — первыми:
    /// хвост из одного большого слоя в конце растягивает загрузку, а начатый
    /// раньше он качается параллельно с мелкими.
    public func queued(_ layers: [OCIDescriptor], present: (String) -> Bool) -> [OCIDescriptor] {
        var seen = Set<String>()
        var queue: [OCIDescriptor] = []
        for layer in layers {
            guard seen.insert(layer.digest).inserted else { continue }
            guard !present(layer.digest) else { continue }
            queue.append(layer)
        }
        return queue.sorted { $0.size > $1.size }
    }
}

/// Счётчик скачанного по всем слоям сразу: сумма, слоёв готово, активных.
///
/// Общий на всю загрузку, поэтому сумма не зависит от того, в каком порядке
/// слои заканчиваются. Заодно помнит пик одновременных слоёв: по нему видно,
/// что параллельность действительно работает, а не «мы её включили».
public final class DownloadCounter: @unchecked Sendable {
    /// Снимок счётчика: всё, что нужно прогрессу и журналу.
    public struct Snapshot: Equatable, Sendable {
        public var bytes: Int64
        public var layersDone: Int
        public var active: Int
        public var peakActive: Int

        public init(bytes: Int64 = 0, layersDone: Int = 0, active: Int = 0, peakActive: Int = 0) {
            self.bytes = bytes
            self.layersDone = layersDone
            self.active = active
            self.peakActive = peakActive
        }
    }

    private let lock = NSLock()
    private var bytes: Int64
    private var layersDone: Int
    private var active = 0
    private var peakActive = 0

    public init(bytes: Int64 = 0, layersDone: Int = 0) {
        self.bytes = bytes
        self.layersDone = layersDone
    }

    /// Слой начался: активных стало больше.
    public func begin() {
        lock.lock()
        defer { lock.unlock() }
        active += 1
        peakActive = max(peakActive, active)
    }

    /// Пришли байты (по любому слою).
    public func add(_ delta: Int64) {
        guard delta != 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        bytes += delta
    }

    /// Слой закончен: активных стало меньше, готовых — больше.
    public func finishLayer() {
        lock.lock()
        defer { lock.unlock() }
        active = max(0, active - 1)
        layersDone += 1
    }

    public var snapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(bytes: bytes, layersDone: layersDone, active: active, peakActive: peakActive)
    }
}

/// Параллельная загрузка слоёв: столько одновременно, сколько разрешено.
///
/// Окно скользящее: как только один слой закончился, сразу стартует следующий
/// из очереди — ждать «всей пачки» нельзя, иначе хвост из одного слоя качается
/// в одиночестве, и выигрыша от параллельности нет.
///
/// Ошибка любого слоя отменяет остальные: недокачанные блобы и так удаляются, а
/// продолжать качать образ, который не соберётся, — трата трафика.
public enum LayerDownloader {
    /// `fetch` качает один слой и сообщает прибавку байтов через `onBytes`.
    /// Возвращает, сколько байт записано (для сверки с манифестом).
    public static func run(
        _ layers: [OCIDescriptor],
        concurrency: Int = TransferTuning.maxConcurrentLayers,
        counter: DownloadCounter,
        onProgress: @escaping @Sendable (DownloadCounter.Snapshot) -> Void,
        fetch: @escaping @Sendable (OCIDescriptor, @escaping @Sendable (Int64) -> Void) async throws -> Int64
    ) async throws {
        guard !layers.isEmpty else { return }
        let limit = max(1, concurrency)
        try await withThrowingTaskGroup(of: Int64.self) { group in
            var pending = ArraySlice(layers)

            func launch(_ layer: OCIDescriptor) {
                counter.begin()
                onProgress(counter.snapshot)
                group.addTask {
                    try await fetch(layer) { delta in
                        counter.add(delta)
                        onProgress(counter.snapshot)
                    }
                }
            }

            var running = 0
            while running < limit, let layer = pending.popFirst() {
                launch(layer)
                running += 1
            }
            do {
                while try await group.next() != nil {
                    counter.finishLayer()
                    onProgress(counter.snapshot)
                    running -= 1
                    if let layer = pending.popFirst() {
                        launch(layer)
                        running += 1
                    }
                }
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }
}
