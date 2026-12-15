// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Состояние виртуальной машины, как его видит хост.
public enum VMState: String, Equatable, Sendable {
    case running
    case paused
    case stopped
}

/// Шаг примитива «заморозка → запись слоёв в vdb → разморозка».
public enum OfflineLayerFillStage: String, Equatable, Sendable {
    /// Выясняем, запущена ли ВМ.
    case inspect
    /// Гость: создаёт цепочки снапшотов containerd и карту `stead-snapshots.map`.
    case snapshots
    /// Гость: останавливает dockerd/containerd, sync, отмонтирует vdb.
    case freeze
    /// Хост: QMP `stop` — vCPU стоят.
    case pause
    /// Хост: QMP/HMP flush блочного устройства данных.
    case flush
    /// Чтение карты из образа vdb через lwext4 (readOnly).
    case readMap
    /// Сверка карты с OCI-раскладом (diff_id, blob).
    case resolve
    /// Read-only проверка, какие слои уже записаны.
    case preflight
    /// Запись недостающих слоёв в vdb через lwext4.
    case apply
    /// Инвалидация снимков быстрого старта.
    case invalidate
    /// Хост: QMP `cont` — vCPU снова идут.
    case resume
    /// Гость: e2fsck, mount vdb, containerd/dockerd.
    case thaw
}

/// Сбой примитива. Все случаи типизированы стадией: по ним видно, что успело
/// произойти и можно ли продолжать работу.
public enum OfflineLayerFillError: Error, Equatable, Sendable, CustomStringConvertible {
    /// ВМ на паузе (не наша пауза): гость не ответит на control-команды.
    case unsupportedVMState(VMState)
    /// Гостевая control-команда (`snapshots`, `freeze`, `thaw`) не ответила `ok`.
    case controlFailed(stage: OfflineLayerFillStage, command: String, reply: String)
    /// Ошибка хост-шага через QMP/протокол хоста.
    case hostFailed(stage: OfflineLayerFillStage, detail: String)
    /// Карты снапшотов в образе нет (например, ВМ выключена и её ещё не создавали).
    case mapUnavailable(stage: OfflineLayerFillStage, detail: String)
    /// Карта есть, но не разбирается.
    case mapParseFailed(String)
    /// Для запрошенного образа в карте нет ни одной строки.
    case imageMissingInMap(reference: String)
    /// OCI-расклад или его блоб не годятся.
    case ociFailed(String)
    /// Образ vdb не открывается/не монтируется lwext4 или путь слоя не каталог.
    case imageFailed(stage: OfflineLayerFillStage, detail: String)
    /// Ошибка записи конкретного слоя.
    case layerWriteFailed(layerIndex: Int, detail: String)
    /// Не удалось вернуть гостя после ошибки на шаге хоста.
    case rollbackFailed(stage: OfflineLayerFillStage, original: String, rollback: String)

    public var stage: OfflineLayerFillStage? {
        switch self {
        case .unsupportedVMState: return .inspect
        case .controlFailed(let stage, _, _): return stage
        case .hostFailed(let stage, _): return stage
        case .mapUnavailable(let stage, _): return stage
        case .mapParseFailed: return .readMap
        case .imageMissingInMap: return .resolve
        case .ociFailed: return .resolve
        case .imageFailed(let stage, _): return stage
        case .layerWriteFailed: return .apply
        case .rollbackFailed(let stage, _, _): return stage
        }
    }

    public var description: String {
        switch self {
        case .unsupportedVMState(let state):
            return "ВМ в состоянии \(state.rawValue): заморозка невозможна"
        case .controlFailed(let stage, let command, let reply):
            return "гость не выполнил \(command) на шаге \(stage.rawValue): \(reply)"
        case .hostFailed(let stage, let detail):
            return "хост-шаг \(stage.rawValue) не удался: \(detail)"
        case .mapUnavailable(let stage, let detail):
            return "карта снапшотов недоступна на шаге \(stage.rawValue): \(detail)"
        case .mapParseFailed(let detail):
            return "карта снапшотов не разбирается: \(detail)"
        case .imageMissingInMap(let reference):
            return "в карте снапшотов нет строк для образа \(reference)"
        case .ociFailed(let detail):
            return "OCI-расклад не годится: \(detail)"
        case .imageFailed(let stage, let detail):
            return "образ vdb не годится на шаге \(stage.rawValue): \(detail)"
        case .layerWriteFailed(let layerIndex, let detail):
            return "слой \(layerIndex) не записан в vdb: \(detail)"
        case .rollbackFailed(let stage, let original, let rollback):
            return "сбой на шаге \(stage.rawValue) (\(original)), вернуть гостя не удалось: \(rollback)"
        }
    }
}

/// Запрос на дозапись OCI-слоёв в образ диска данных.
public struct OfflineLayerFillRequest: Equatable, Sendable {
    /// Путь к образу vdb (`docker-data.img`).
    public var dataDiskPath: String
    /// Каталог OCI-расклада (`oci-layout`, `index.json`, `blobs/sha256`).
    public var ociLayoutPath: String
    /// Образы, слои которых надо дозаписать.
    public var imageReferences: [String]
    /// Путь карты внутри образа vdb. Корень vdb — это `/var/lib/docker` гостя,
    /// поэтому карта лежит в корне образа: `/stead-snapshots.map`.
    public var mapPath: String
    /// Помечать ли снимки быстрого старта недействительными после записи.
    public var invalidateSnapshots: Bool

    public init(
        dataDiskPath: String,
        ociLayoutPath: String,
        imageReferences: [String],
        mapPath: String = "/stead-snapshots.map",
        invalidateSnapshots: Bool = true
    ) {
        self.dataDiskPath = dataDiskPath
        self.ociLayoutPath = ociLayoutPath
        self.imageReferences = imageReferences
        self.mapPath = mapPath
        self.invalidateSnapshots = invalidateSnapshots
    }
}

/// Итог дозаписи.
public struct OfflineLayerFillResult: Equatable, Sendable {
    /// Была ли ВМ запущена (true — цикл freeze/thaw, false — офлайн-правка).
    public var wasRunning: Bool
    /// Номера слоёв, записанных в этот вызов.
    public var appliedLayers: [Int]
    /// Номера слоёв, которые уже были записаны (идемпотентный пропуск).
    public var skippedLayers: [Int]
    /// Предупреждения распаковки слоёв.
    public var warnings: [LayerApplyWarning]
    /// Помечен ли снимок быстрого старта недействительным этим вызовом.
    public var snapshotInvalidated: Bool

    public init(
        wasRunning: Bool,
        appliedLayers: [Int],
        skippedLayers: [Int],
        warnings: [LayerApplyWarning],
        snapshotInvalidated: Bool
    ) {
        self.wasRunning = wasRunning
        self.appliedLayers = appliedLayers
        self.skippedLayers = skippedLayers
        self.warnings = warnings
        self.snapshotInvalidated = snapshotInvalidated
    }
}

/// Хост-возможности, нужные примитиву: состояние ВМ, QMP-пауза/продолжение,
/// сброс кэша блочного устройства и гостевой control-канал (порт 2376).
///
/// В приложении это реализуется поверх `QEMUEngineHost` (QMP) и линейного
/// TCP-клиента к control-каналу; в тестах — фейком.
public protocol OfflineLayerFillHost: Sendable {
    /// `running` / `paused` / `stopped` (движок не запущен).
    func vmState() async throws -> VMState
    /// QMP `stop` с подтверждением `paused`.
    func pause() async throws
    /// QMP `cont` с подтверждением `running`.
    func resume() async throws
    /// Штатный сброс кэша блочного устройства данных (QMP/HMP).
    func flushDataDisk() async throws
    /// Одна команда гостевому control-каналу; возвращает строку ответа
    /// (`ok`, `err <код>`, `log ...`).
    func control(_ command: String) async throws -> String
}

/// Когерентность кэша диска данных (vdb).
///
/// В шиме QEMU диск данных подключён как
/// `if=virtio,format=raw,cache=writeback,snapshot=off,id=data`. Режим
/// `writeback` означает запись в page cache хоста (своего пользовательского
/// кэша у QEMU для raw-файла нет), но в полёте могут оставаться AIO-запросы.
/// Безопасная последовательность для правок файла vdb с хоста:
/// 1. гость: `freeze` делает `sync` и `umount` — все данные и FLUSH ушли в
///    QEMU и подтверждены;
/// 2. хост: QMP `stop` с подтверждённым `paused` — vCPU не порождают новых
///    запросов;
/// 3. хост: HMP `qemu-io "data" "flush"` через `human-monitor-command` —
///    блок-слой QEMU дописывает и сбрасывает всё, что ещё держал;
/// 4. только после этого lwext4 пишет в файл vdb; QEMU стоит и файл не держит
///    грязным, поэтому после `cont` гость увидит ровно то, что записал хост.
public enum DataDiskCacheCoherence {
    /// id диска данных в `-drive` шима (`App/Sources/QEMUShim/shim.c`).
    public static let dataDiskID = "data"
    /// Режим кэша диска данных в шиме.
    public static let cacheMode = "writeback"
    /// HMP-команда сброса кэша именно диска данных.
    public static let flushHMPCommand = "qemu-io \"\(dataDiskID)\" \"flush\""

    /// Готова ли машина к правке файла vdb с хоста.
    public static func hostWriteSafe(state: VMState, guestFrozen: Bool, flushed: Bool) -> Bool {
        state == .paused && guestFrozen && flushed
    }

    /// JSON-команда QMP для штатного сброса кэша данных.
    /// Использует тот же `human-monitor-command`, что и hostfwd в шиме.
    public static func flushQMPMessage() -> String {
        let payload: [String: Any] = [
            "execute": "human-monitor-command",
            "arguments": ["command-line": flushHMPCommand]
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Примитив «заморозка → запись OCI-слоёв в vdb → разморозка».
///
/// Повторяет подтверждённый на живом QEMU сценарий: control `snapshots` →
/// control `freeze` → QMP `stop` → flush диска данных → чтение карты и запись
/// недостающих слоёв через lwext4 → QMP `cont` → control `thaw`. При любой
/// ошибке после заморозки гость возвращается (`resume` + `thaw`); если не
/// удалась сама заморозка, гостя не трогаем.
///
/// Если ВМ выключена, карта читается из vdb напрямую (lwext4 readOnly), без
/// заморозки; отсутствие карты — честная ошибка «нужен запуск ВМ».
public struct OfflineLayerFill: Sendable {
    public let host: any OfflineLayerFillHost
    public let snapshots: SnapshotLibrary?

    public init(host: any OfflineLayerFillHost, snapshots: SnapshotLibrary? = nil) {
        self.host = host
        self.snapshots = snapshots
    }

    public func run(
        _ request: OfflineLayerFillRequest,
        progress: (@Sendable (OfflineLayerFillStage) -> Void)? = nil,
        layerProgress: (@Sendable (_ current: Int, _ total: Int) -> Void)? = nil
    ) async throws -> OfflineLayerFillResult {
        progress?(.inspect)
        let state: VMState
        do {
            state = try await host.vmState()
        } catch {
            throw OfflineLayerFillError.hostFailed(stage: .inspect, detail: "\(error)")
        }

        switch state {
        case .paused:
            throw OfflineLayerFillError.unsupportedVMState(.paused)
        case .stopped:
            return try await fillOffline(request, progress: progress, layerProgress: layerProgress)
        case .running:
            return try await fillLive(request, progress: progress, layerProgress: layerProgress)
        }
    }

    // MARK: - Запущенная ВМ

    private func fillLive(
        _ request: OfflineLayerFillRequest,
        progress: (@Sendable (OfflineLayerFillStage) -> Void)?,
        layerProgress: (@Sendable (_ current: Int, _ total: Int) -> Void)?
    ) async throws -> OfflineLayerFillResult {
        progress?(.snapshots)
        _ = try await sendControl("snapshots", stage: .snapshots)

        progress?(.freeze)
        _ = try await sendControl("freeze", stage: .freeze)

        // С этого момента гость заморожен: при любой ошибке обязаны вернуть
        // его (cont + thaw), иначе dockerd останется лежать.
        var needsRollback = true
        do {
            progress?(.pause)
            do {
                try await host.pause()
            } catch {
                throw OfflineLayerFillError.hostFailed(stage: .pause, detail: "\(error)")
            }

            progress?(.flush)
            do {
                try await host.flushDataDisk()
            } catch {
                throw OfflineLayerFillError.hostFailed(stage: .flush, detail: "\(error)")
            }

            let result = try await writeLayers(
                request,
                state: .running,
                progress: progress,
                layerProgress: layerProgress
            )

            progress?(.resume)
            do {
                try await host.resume()
            } catch {
                throw OfflineLayerFillError.hostFailed(stage: .resume, detail: "\(error)")
            }
            needsRollback = false

            progress?(.thaw)
            _ = try await sendControl("thaw", stage: .thaw)

            return result
        } catch let error as OfflineLayerFillError {
            if needsRollback {
                try await rollback(after: error)
            }
            throw error
        } catch {
            let wrapped = OfflineLayerFillError.hostFailed(stage: .apply, detail: "\(error)")
            if needsRollback {
                try await rollback(after: wrapped)
            }
            throw wrapped
        }
    }

    // MARK: - Выключенная ВМ

    private func fillOffline(
        _ request: OfflineLayerFillRequest,
        progress: (@Sendable (OfflineLayerFillStage) -> Void)?,
        layerProgress: (@Sendable (_ current: Int, _ total: Int) -> Void)?
    ) async throws -> OfflineLayerFillResult {
        try await writeLayers(request, state: .stopped, progress: progress, layerProgress: layerProgress)
    }

    // MARK: - Карта, OCI и запись

    private struct LayerJob {
        let row: SnapshotMapRow
        let blobURL: URL
    }

    private struct Preflight {
        let alreadyApplied: Bool
        let entriesCount: Int
    }

    /// Общая часть для запущенной и выключенной ВМ: читает карту, проверяет
    /// OCI, пишет недостающие слои и гасит снимки.
    private func writeLayers(
        _ request: OfflineLayerFillRequest,
        state: VMState,
        progress: (@Sendable (OfflineLayerFillStage) -> Void)?,
        layerProgress: (@Sendable (_ current: Int, _ total: Int) -> Void)?
    ) async throws -> OfflineLayerFillResult {
        let wasRunning = state == .running

        // 1. Карта из образа vdb (readOnly, lwext4).
        progress?(.readMap)
        let mapText = try readMapText(request, stage: .readMap)
        let map: SnapshotMap
        do {
            map = try SnapshotMap.parse(mapText)
        } catch {
            throw OfflineLayerFillError.mapParseFailed("\(error)")
        }

        // 2. Сверка запрошенных образов с картой и OCI-раскладом.
        progress?(.resolve)
        let jobs = try resolveJobs(request, map: map)

        // 3. Preflight только на чтение: что уже записано.
        progress?(.preflight)
        let preflight = try preflightJobs(request, jobs: jobs)
        var skipped: [Int] = []
        var pending: [(job: LayerJob, fsPath: String)] = []
        for (job, state) in zip(jobs, preflight) {
            if state.alreadyApplied {
                skipped.append(job.row.layerIndex)
            } else {
                pending.append((job, normalizedVolumePath(job.row.fsPath)))
            }
        }

        var applied: [Int] = []
        var warnings: [LayerApplyWarning] = []

        // 4. Запись недостающих слоёв.
        if !pending.isEmpty {
            progress?(.apply)
            let volume: Ext4Volume
            do {
                volume = try Ext4Volume(path: request.dataDiskPath, readOnly: false)
            } catch {
                throw OfflineLayerFillError.imageFailed(stage: .apply, detail: "\(error)")
            }
            do {
                for (index, item) in pending.enumerated() {
                    layerProgress?(index + 1, pending.count)
                    let writer = Ext4LayerWriter(volume: volume, root: item.fsPath)
                    let report = try writer.apply(
                        layerAt: item.job.blobURL,
                        compression: .auto,
                        whiteoutMode: .native
                    )
                    applied.append(item.job.row.layerIndex)
                    warnings.append(contentsOf: report.warnings)
                }
                try volume.unmount()
            } catch {
                try? volume.unmount()
                if let layerIndex = applied.count < pending.count
                    ? pending[applied.count].job.row.layerIndex
                    : nil {
                    throw OfflineLayerFillError.layerWriteFailed(
                        layerIndex: layerIndex,
                        detail: "\(error)"
                    )
                }
                throw OfflineLayerFillError.imageFailed(stage: .apply, detail: "\(error)")
            }
        }

        // 5. Изменили vdb — снимок быстрого старта устарел (старый RAM containerd).
        var invalidated = false
        if !applied.isEmpty {
            progress?(.invalidate)
            if request.invalidateSnapshots, let snapshots {
                invalidated = snapshots.invalidateForDataDiskChange(
                    reason: "vdb изменён: записаны слои \(applied.map(String.init).joined(separator: ","))"
                )
            }
        }

        return OfflineLayerFillResult(
            wasRunning: wasRunning,
            appliedLayers: applied,
            skippedLayers: skipped,
            warnings: warnings,
            snapshotInvalidated: invalidated
        )
    }

    private func readMapText(_ request: OfflineLayerFillRequest, stage: OfflineLayerFillStage) throws -> String {
        do {
            try Ext4ImageCheck.validate(path: request.dataDiskPath)
        } catch {
            throw OfflineLayerFillError.imageFailed(stage: stage, detail: "\(error)")
        }
        let path = normalizedVolumePath(request.mapPath)
        let volume: Ext4Volume
        do {
            volume = try Ext4Volume(path: request.dataDiskPath, readOnly: true)
        } catch {
            throw OfflineLayerFillError.imageFailed(stage: stage, detail: "\(error)")
        }
        defer { try? volume.unmount() }

        guard volume.exists(path) else {
            throw OfflineLayerFillError.mapUnavailable(
                stage: stage,
                detail: "в образе нет \(path); нужен запуск ВМ, чтобы гость создал карту"
            )
        }
        do {
            let data = try volume.readFile(path)
            return String(decoding: data, as: UTF8.self)
        } catch {
            throw OfflineLayerFillError.imageFailed(stage: stage, detail: "\(error)")
        }
    }

    private func resolveJobs(
        _ request: OfflineLayerFillRequest,
        map: SnapshotMap
    ) throws -> [LayerJob] {
        var seenRefs = Set<String>()
        var jobs: [LayerJob] = []
        for rawRef in request.imageReferences {
            let canonical = ImageName.parse(rawRef)?.canonical
                ?? rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
            if !seenRefs.insert(canonical).inserted { continue }

            let rows = map.rows(forReference: rawRef)
            guard !rows.isEmpty else {
                throw OfflineLayerFillError.imageMissingInMap(reference: canonical)
            }
            let layers: [ResolvedOCILayer]
            do {
                layers = try OCILayerResolver.resolve(
                    layoutRoot: request.ociLayoutPath,
                    reference: canonical
                )
            } catch {
                throw OfflineLayerFillError.ociFailed("\(error)")
            }

            for row in rows {
                guard row.fsPath != "-",
                      !row.fsPath.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw OfflineLayerFillError.ociFailed(
                        "у слоя \(row.layerIndex) образа \(canonical) нет fs_path (снапшот не закоммичен)"
                    )
                }
                guard row.layerIndex < layers.count else {
                    throw OfflineLayerFillError.ociFailed(
                        "в образе \(canonical) только \(layers.count) слоёв, а в карте layer_index=\(row.layerIndex)"
                    )
                }
                let layer = layers[row.layerIndex]
                guard layer.diffID == row.diffID else {
                    throw OfflineLayerFillError.ociFailed(
                        "diff_id слоя \(row.layerIndex) не совпадает: в карте \(row.diffID), в OCI \(layer.diffID)"
                    )
                }
                let blobURL: URL
                do {
                    blobURL = try OCILayerResolver.blobURL(
                        layoutRoot: request.ociLayoutPath,
                        digest: layer.blobDigest
                    )
                } catch {
                    throw OfflineLayerFillError.ociFailed("\(error)")
                }
                jobs.append(LayerJob(row: row, blobURL: blobURL))
            }
        }
        return jobs
    }

    private func preflightJobs(
        _ request: OfflineLayerFillRequest,
        jobs: [LayerJob]
    ) throws -> [Preflight] {
        guard !jobs.isEmpty else { return [] }
        let probe: Ext4Volume
        do {
            probe = try Ext4Volume(path: request.dataDiskPath, readOnly: true)
        } catch {
            throw OfflineLayerFillError.imageFailed(stage: .preflight, detail: "\(error)")
        }
        defer { try? probe.unmount() }

        var result: [Preflight] = []
        for job in jobs {
            let fsPath = normalizedVolumePath(job.row.fsPath)
            let exists = probe.exists(fsPath)
            var count = 0
            if exists {
                guard probe.isDirectory(fsPath) else {
                    throw OfflineLayerFillError.imageFailed(
                        stage: .preflight,
                        detail: "\(fsPath) слоя \(job.row.layerIndex) существует, но это не каталог"
                    )
                }
                do {
                    count = try probe.listDirectory(fsPath).count
                } catch {
                    throw OfflineLayerFillError.imageFailed(stage: .preflight, detail: "\(error)")
                }
            }
            result.append(Preflight(alreadyApplied: count > 0, entriesCount: count))
        }
        return result
    }

    // MARK: - Возврат гостя

    /// Пытается вернуть гостя: `resume` (cont) и `thaw`. Если не удалось —
    /// бросает `rollbackFailed` с обеими причинами.
    private func rollback(after original: OfflineLayerFillError) async throws {
        var failures: [String] = []
        do {
            try await host.resume()
        } catch {
            failures.append("cont: \(error)")
        }
        do {
            let reply = try await host.control("thaw")
            if reply.trimmingCharacters(in: .whitespacesAndNewlines) != "ok" {
                failures.append("thaw: \(reply)")
            }
        } catch {
            failures.append("thaw: \(error)")
        }
        if !failures.isEmpty {
            throw OfflineLayerFillError.rollbackFailed(
                stage: original.stage ?? .inspect,
                original: original.description,
                rollback: failures.joined(separator: "; ")
            )
        }
    }

    // MARK: - Control

    private func sendControl(_ command: String, stage: OfflineLayerFillStage) async throws -> String {
        let reply: String
        do {
            reply = try await host.control(command)
        } catch {
            throw OfflineLayerFillError.controlFailed(
                stage: stage,
                command: command,
                reply: "\(error)"
            )
        }
        let line = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line == "ok" else {
            throw OfflineLayerFillError.controlFailed(stage: stage, command: command, reply: line)
        }
        return line
    }

    private func normalizedVolumePath(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.hasSuffix("/") && path.count > 1 {
            path.removeLast()
        }
        return path.hasPrefix("/") ? path : "/" + path
    }
}
