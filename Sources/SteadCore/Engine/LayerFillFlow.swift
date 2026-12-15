// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Стадия быстрой записи слоёв, как её видит человек.
///
/// Это не новая модель статусов: подписи отсюда ложатся в те же
/// `ImageStatus`/`servicePhases`, что и `docker load`.
public enum LayerFillStatus: Equatable, Sendable {
    /// Гость создаёт цепочки снапшотов и карту (`snapshots`).
    case preparingSnapshots
    /// Гость замораживает диск данных, VCPU стоят, кэш сброшен.
    case stoppingEngine
    /// iPhone пишет слой `current` из `total`.
    case writingLayer(current: Int, total: Int)
    /// VCPU идут, гость размораживает диск данных (`cont` + `thaw`).
    case returningEngine

    /// Подпись для существующей модели статусов.
    public var message: LocalizedMessage {
        switch self {
        case .preparingSnapshots:
            return .text("status.layers.snapshots")
        case .stoppingEngine:
            return .text("status.layers.stopping")
        case .writingLayer(let current, let total):
            return LocalizedMessage("status.layers.writing", .number(current), .number(total))
        case .returningEngine:
            return .text("status.layers.returning")
        }
    }

    /// Стадия примитива → стадия для человека. `nil` — шаги без своей подписи
    /// (у `apply` подпись приходит с номером слоя, `invalidate` — служебный).
    public static func status(for stage: OfflineLayerFillStage) -> LayerFillStatus? {
        switch stage {
        case .inspect, .snapshots:
            return .preparingSnapshots
        case .freeze, .pause, .flush, .readMap, .resolve, .preflight:
            return .stoppingEngine
        case .apply, .invalidate:
            return nil
        case .resume, .thaw:
            return .returningEngine
        }
    }
}

/// Итог одного батча быстрой записи.
public struct LayerFillBatchOutcome: Equatable, Sendable {
    /// Образы, которые были в этом запросе.
    public let references: [String]
    /// Итог примитива при успехе.
    public let result: OfflineLayerFillResult?
    /// Причина отказа при неудаче (уже с русским описанием стадии).
    public let failure: OfflineLayerFillError?

    public init(
        references: [String],
        result: OfflineLayerFillResult? = nil,
        failure: OfflineLayerFillError? = nil
    ) {
        self.references = references
        self.result = result
        self.failure = failure
    }

    public var succeeded: Bool { failure == nil }
}

/// Последовательный исполнитель быстрой записи слоёв с батчевым сбором.
///
/// Зачем отдельный тип: примитив `OfflineLayerFill` умеет один запрос, а
/// приложению нужно (а) склеить несколько новых образов в одну заморозку,
/// (б) не запускать две заморозки одновременно, (в) отдать прогресс в
/// существующую модель статусов и (г) честно вернуть отказ, чтобы вызывающий
/// откатился на прежний путь (`docker load` / гость распакует сам).
///
/// Очередь не блокирует вызывающего: `submit` только добавляет образы и
/// запускает разбор. Пока батч пишется, новые образы копятся в следующем —
/// каждая заморозка соответствует своему набору.
public final class OfflineLayerFillFlow: @unchecked Sendable {
    public typealias ProgressHandler = @Sendable (_ references: [String], _ status: LayerFillStatus) -> Void
    public typealias CompletionHandler = @Sendable (_ outcome: LayerFillBatchOutcome) -> Void

    private let fill: OfflineLayerFill
    private let dataDiskPath: String
    private let ociLayoutPath: String
    private let mapPath: String
    private let invalidateSnapshots: Bool
    private let coalesceDelay: Duration
    private let progress: ProgressHandler?
    private let completion: CompletionHandler

    private let lock = NSLock()
    private var pending: [String] = []
    private var pendingKeys: Set<String> = []
    private var running = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        fill: OfflineLayerFill,
        dataDiskPath: String,
        ociLayoutPath: String,
        mapPath: String = "/stead-snapshots.map",
        invalidateSnapshots: Bool = true,
        coalesceDelay: Duration = .milliseconds(300),
        progress: ProgressHandler? = nil,
        completion: @escaping CompletionHandler
    ) {
        self.fill = fill
        self.dataDiskPath = dataDiskPath
        self.ociLayoutPath = ociLayoutPath
        self.mapPath = mapPath
        self.invalidateSnapshots = invalidateSnapshots
        self.coalesceDelay = coalesceDelay
        self.progress = progress
        self.completion = completion
    }

    /// Добавляет образ в очередь. Повтор того же образа до начала батча не
    /// создаёт второй строки.
    public func submit(_ reference: String) {
        submit(contentsOf: [reference])
    }

    /// Добавляет несколько образов в очередь одним батчем.
    public func submit(contentsOf references: [String]) {
        lock.lock()
        for reference in references where !reference.isEmpty {
            let key = ImageName.key(reference)
            guard pendingKeys.insert(key).inserted else { continue }
            pending.append(reference)
        }
        let start = !pending.isEmpty && !running
        if start { running = true }
        lock.unlock()
        if start {
            Task { [weak self] in
                await self?.drain()
            }
        }
    }

    /// Убирает образ из ещё не начатого батча (например, образ удалили, пока
    /// он ждал заморозку). Уже идущий батч не отменяется: его ошибка честно
    /// завершится и уйдёт вызывающему.
    @discardableResult
    public func cancelPending(_ reference: String) -> Bool {
        let key = ImageName.key(reference)
        lock.lock()
        defer { lock.unlock() }
        let before = pending.count
        pending.removeAll { ImageName.key($0) == key }
        pendingKeys.remove(key)
        return pending.count != before
    }

    /// Ждёт, пока очередь опустеет: нужно тестам и остановке движка.
    public func waitUntilIdle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if !running && pending.isEmpty {
                lock.unlock()
                continuation.resume()
            } else {
                idleWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    private func drain() async {
        if coalesceDelay > .zero {
            try? await Task.sleep(for: coalesceDelay)
        }
        while true {
            var waiters: [CheckedContinuation<Void, Never>] = []
            let batch: [String]? = lock.withLock {
                if pending.isEmpty {
                    running = false
                    waiters = idleWaiters
                    idleWaiters.removeAll()
                    return nil
                }
                let next = pending
                pending.removeAll()
                pendingKeys.removeAll()
                return next
            }
            guard let batch else {
                for waiter in waiters { waiter.resume() }
                return
            }

            let request = OfflineLayerFillRequest(
                dataDiskPath: dataDiskPath,
                ociLayoutPath: ociLayoutPath,
                imageReferences: batch,
                mapPath: mapPath,
                invalidateSnapshots: invalidateSnapshots
            )
            do {
                let result = try await fill.run(
                    request,
                    progress: { [progress] stage in
                        guard let status = LayerFillStatus.status(for: stage) else { return }
                        progress?(batch, status)
                    },
                    layerProgress: { [progress] current, total in
                        progress?(batch, .writingLayer(current: current, total: total))
                    }
                )
                completion(LayerFillBatchOutcome(references: batch, result: result))
            } catch let error as OfflineLayerFillError {
                completion(LayerFillBatchOutcome(references: batch, failure: error))
            } catch {
                completion(LayerFillBatchOutcome(
                    references: batch,
                    failure: .hostFailed(stage: .apply, detail: "\(error)")
                ))
            }
        }
    }
}

/// Что уже записано в vdb быстрой записью: отпечаток набора образов и
/// образы, которые были в запросе.
///
/// Нужен, чтобы не замораживать ВМ на каждом холодном старте, когда новых
/// образов нет. Отпечаток — тот же штамп `oci.iso`, что входит в отпечаток
/// снимка: изменение набора или даже содержимого того же тега его меняет.
public struct LayerFillLedger: Codable, Equatable, Sendable {
    public var stamp: String
    public var references: [String]

    public init(stamp: String, references: [String]) {
        self.stamp = stamp
        self.references = references
    }

    /// Пора ли запускать быструю запись.
    ///
    /// - новый образ (которого нет в журнале) → да;
    /// - тот же набор, но изменился отпечаток (подменили образ с тем же тегом) → да;
    /// - только удаление (набор стал подмножеством, отпечаток изменился) → нет:
    ///   удаление не требует записи слоёв;
    /// - ничего не изменилось → нет.
    public static func needsFill(
        ledger: LayerFillLedger?,
        stamp: String,
        references: [String]
    ) -> Bool {
        let now = Set(references.map(ImageName.key))
        guard !now.isEmpty else { return false }
        guard let ledger else { return true }
        let was = Set(ledger.references.map(ImageName.key))
        if !now.subtracting(was).isEmpty { return true }
        if stamp != ledger.stamp && now == was { return true }
        return false
    }

    /// Читает журнал; битый или отсутствующий файл — `nil` (тогда считаем,
    /// что быстрая запись ещё не выполнялась).
    public static func load(from url: URL) -> LayerFillLedger? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LayerFillLedger.self, from: data)
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(self)
        try data.write(to: url, options: .atomic)
    }
}
