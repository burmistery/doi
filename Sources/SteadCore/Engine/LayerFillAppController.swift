// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что приложение Stead делает вокруг быстрой записи слоёв.
///
/// Логика вынесена из `AppModel` в ядро, чтобы её можно было проверить
/// фейками на Linux: выбор образов, запуск потока, повторная сверка
/// видимости в Docker. Старого пути через `docker load` нет: при отказе образ
/// остаётся в хранилище iPhone и может быть записан повторно.
public struct LayerFillAppSettings: Sendable {
    /// Хост заморозки (`QEMUEngineHost` в приложении, фейк в тестах).
    public var fillHost: (any OfflineLayerFillHost)?
    /// Путь к образу диска данных (`docker-data.img`).
    public var dataDiskPath: String?
    /// Каталог OCI-расклада (`Store/oci`).
    public var ociLayoutPath: String?
    /// Файл журнала уже записанных слоёв (`Store/layer-fill.json`).
    public var ledgerURL: URL?
    /// Отпечаток набора образов на телефоне.
    public var stamp: String?
    /// Пауза склейки батча (несколько новых образов — одна заморозка).
    public var coalesceDelay: Duration
    /// Сколько ждать, пока образ появится в Docker после записи слоёв.
    public var visibilityTimeout: Duration
    /// Шаг опроса видимости образа в Docker.
    public var visibilityPoll: Duration

    public init(
        fillHost: (any OfflineLayerFillHost)? = nil,
        dataDiskPath: String? = nil,
        ociLayoutPath: String? = nil,
        ledgerURL: URL? = nil,
        stamp: String? = nil,
        coalesceDelay: Duration = .milliseconds(300),
        visibilityTimeout: Duration = .seconds(120),
        visibilityPoll: Duration = .seconds(2)
    ) {
        self.fillHost = fillHost
        self.dataDiskPath = dataDiskPath
        self.ociLayoutPath = ociLayoutPath
        self.ledgerURL = ledgerURL
        self.stamp = stamp
        self.coalesceDelay = coalesceDelay
        self.visibilityTimeout = visibilityTimeout
        self.visibilityPoll = visibilityPoll
    }
}

/// Итог быстрой записи слоёв для приложения.
public enum LayerFillAppResult: Equatable, Sendable {
    /// Запись не нужна: журнал уже покрывает этот набор образов, и образы
    /// подтверждены в Docker.
    case skipped
    /// Слои записаны, образ (образы) подтверждены в Docker.
    case filled(LayerFillBatchOutcome)
    /// Быстрая запись не удалась или образ не появился в Docker. Старого пути
    /// нет: образ остаётся в хранилище iPhone, человек видит ошибку и может
    /// повторить запись.
    case failed(reason: String, references: [String], notVisible: [String])
    /// Запись отменена до старта батча.
    case cancelled(references: [String])
}

/// Коробка для итога, приходящего из фонового выполнения потока.
private final class LayerFillOutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: LayerFillBatchOutcome?

    func set(_ outcome: LayerFillBatchOutcome) {
        lock.withLock { value = outcome }
    }

    func get() -> LayerFillBatchOutcome? {
        lock.withLock { value }
    }
}

/// Исполнитель быстрой записи слоёв на стороне приложения.
///
/// Всё, что зависит от UI (`servicePhases`, `importThenStart`), остаётся в
/// `AppModel`; здесь — выбор образов, поток, журнал и сверка видимости.
public final class LayerFillAppController: @unchecked Sendable {
    public typealias ProgressHandler = @Sendable (_ references: [String], _ status: LayerFillStatus?) -> Void
    public typealias VisibilityProbe = @Sendable () async throws -> Set<String>
    public typealias Logger = @Sendable (_ message: String) -> Void

    public let settings: LayerFillAppSettings
    private let probe: VisibilityProbe
    private let progress: ProgressHandler?
    private let log: Logger?

    private let lock = NSLock()
    private var flow: OfflineLayerFillFlow?
    private var cancelledReferences: Set<String> = []

    public init(
        settings: LayerFillAppSettings,
        probe: @escaping VisibilityProbe = { [] },
        progress: ProgressHandler? = nil,
        log: Logger? = nil
    ) {
        self.settings = settings
        self.probe = probe
        self.progress = progress
        self.log = log
    }

    /// Образы из хранилища телефона, которых ещё нет в Docker и которые не
    /// удаляются. Именно они кандидаты на быструю запись: при выключенной ВМ
    /// образ, добавленный в хранилище, попадёт сюда при следующем старте.
    public static func referencesToFill(
        stored: [String],
        engine: Set<String>,
        deleting: Set<String> = [],
        pendingDeletions: Set<String> = []
    ) -> [String] {
        let engineKeys = Set(engine.map(ImageName.key))
        let pendingKeys = Set((deleting.union(pendingDeletions)).map(ImageName.key))
        var seen = Set<String>()
        var result: [String] = []
        for reference in stored {
            let key = ImageName.key(reference)
            guard seen.insert(key).inserted else { continue }
            if engineKeys.contains(key) { continue }
            if pendingKeys.contains(key) { continue }
            if deleting.contains(reference) || deleting.contains("tag:\(reference)") { continue }
            result.append(reference)
        }
        return result
    }

    /// Отменить ещё не начатый батч с этим образом.
    @discardableResult
    public func cancelPending(_ reference: String) -> Bool {
        let key = ImageName.key(reference)
        lock.withLock { cancelledReferences.insert(key) }
        let active = lock.withLock { flow }
        return active?.cancelPending(reference) ?? false
    }

    public func run(references: [String]) async -> LayerFillAppResult {
        guard !references.isEmpty else { return .skipped }
        guard let host = settings.fillHost,
              let dataDisk = settings.dataDiskPath,
              let ociLayout = settings.ociLayoutPath,
              let ledgerURL = settings.ledgerURL,
              let stamp = settings.stamp else {
            log?("journal.layers.failed: reason=unavailable")
            return .failed(reason: "unavailable", references: references, notVisible: [])
        }
        let ledger = LayerFillLedger.load(from: ledgerURL)
        guard LayerFillLedger.needsFill(ledger: ledger, stamp: stamp, references: references) else {
            // Журнал уже покрывает набор, но правду о присутствии говорит
            // Docker: образ мог исчезнуть из движка. Без подтверждения
            // видимости повторять запись нельзя, а старого пути нет.
            let missing = await missingVisibility(references)
            if !missing.isEmpty {
                for reference in missing {
                    log?("journal.layers.image.not.visible: \(reference)")
                }
                return .failed(reason: "not-visible", references: missing, notVisible: missing)
            }
            return .skipped
        }
        log?("journal.layers.schedule: \(references.joined(separator: ", "))")
        let box = LayerFillOutcomeBox()
        let flow = OfflineLayerFillFlow(
            fill: OfflineLayerFill(host: host),
            dataDiskPath: dataDisk,
            ociLayoutPath: ociLayout,
            coalesceDelay: settings.coalesceDelay,
            progress: { [progress] references, status in
                progress?(references, status)
            },
            completion: { outcome in box.set(outcome) }
        )
        lock.withLock { self.flow = flow }
        flow.submit(contentsOf: references)
        await flow.waitUntilIdle()
        lock.withLock { self.flow = nil }
        progress?(references, nil)
        let cancelled = lock.withLock {
            let keys = Set(references.map(ImageName.key))
            let hit = keys.intersection(cancelledReferences)
            cancelledReferences.subtract(keys)
            return !hit.isEmpty
        }
        if cancelled { return .cancelled(references: references) }
        guard let outcome = box.get() else {
            log?("journal.layers.failed: reason=no-outcome")
            return .failed(reason: "no-outcome", references: references, notVisible: [])
        }
        if let failure = outcome.failure {
            log?("journal.layers.failed: stage=failed \(failure)")
            return .failed(reason: "stage-failed", references: outcome.references, notVisible: [])
        }
        let result = outcome.result
        let missing = await missingVisibility(references)
        if !missing.isEmpty {
            for reference in missing {
                log?("journal.layers.image.not.visible: \(reference)")
            }
            return .failed(reason: "not-visible", references: missing, notVisible: missing)
        }
        do {
            try LayerFillLedger(stamp: stamp, references: references).save(to: ledgerURL)
            log?("journal.layers.filled: \(references.joined(separator: ", ")) applied=\(result?.appliedLayers.count ?? 0) skipped=\(result?.skippedLayers.count ?? 0)")
        } catch {
            log?("journal.layers.ledger.failed: \(error)")
        }
        return .filled(outcome)
    }

    /// Ждём, пока все образы появятся в Docker. Пустой список — все видны.
    private func missingVisibility(_ references: [String]) async -> [String] {
        func missing(in visible: Set<String>) -> [String] {
            let keys = Set(visible.map(ImageName.key))
            return references.filter { !keys.contains(ImageName.key($0)) }
        }
        if settings.visibilityTimeout <= .zero {
            let visible = (try? await probe()) ?? []
            return missing(in: visible)
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: settings.visibilityTimeout)
        while true {
            let visible = (try? await probe()) ?? []
            let left = missing(in: visible)
            if left.isEmpty { return [] }
            if clock.now >= deadline { return left }
            try? await Task.sleep(for: settings.visibilityPoll)
        }
    }
}
