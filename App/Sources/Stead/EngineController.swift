import Foundation
import SwiftUI
import UIKit
import SteadCore
import QEMUKit
import CodecKit
import Ext4Kit
import OCIKit
import DockerAPIKit
import DockerStoreKit

/// Потокобезопасная обёртка над сессией логов: пишет в файл и будит интерфейс.
final class EngineLog: @unchecked Sendable {
    private let session: SessionLog?
    private let lock = NSLock()
    private var onChange: (@Sendable () -> Void)?

    init(session: SessionLog?) {
        self.session = session
    }

    func setOnChange(_ handler: (@Sendable () -> Void)?) {
        lock.lock()
        onChange = handler
        lock.unlock()
    }

    private func changed() {
        lock.lock()
        let handler = onChange
        lock.unlock()
        handler?()
    }

    func info(_ category: String, _ message: String) {
        session?.info(category, message)
        changed()
    }

    func warn(_ category: String, _ message: String) {
        session?.warn(category, message)
        changed()
    }

    func error(_ category: String, _ message: String) {
        session?.error(category, message)
        changed()
    }

    func currentText() -> String {
        session?.text() ?? ""
    }

    var fileURL: URL? { session?.fileURL }
}

/// Текущий экземпляр движка QEMU, доступный из фонового потока.
final class EngineHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var pointer: OpaquePointer?

    var current: OpaquePointer? {
        lock.lock()
        defer { lock.unlock() }
        return pointer
    }

    func set(_ newPointer: OpaquePointer?) {
        lock.lock()
        pointer = newPointer
        lock.unlock()
    }
}

struct EngineRunResult: Sendable {
    var status: EngineStatus
    var readySeconds: Double?
}

enum EngineRunner {
    static let memoryMB = 1024
    static let cpuCount = 2
    static let coldTimeout: TimeInterval = 480
    static let restoreTimeout: TimeInterval = 180

    static func run(
        paths: SteadPaths,
        assets: GuestAssets,
        store: GoldenSnapshotStore,
        templates: GuestTemplates,
        handle: EngineHandle,
        log: EngineLog,
        reset: Bool,
        report: @escaping @Sendable (EngineStatus) async -> Void
    ) async -> EngineRunResult {
        var status = EngineStatus(phase: .preparing, detail: "проверяю файлы гостя")
        await report(status)

        func failed(_ reason: String) async -> EngineRunResult {
            status.fail(reason)
            log.error("engine", "отказ: \(reason)")
            await report(status)
            return EngineRunResult(status: status, readySeconds: nil)
        }

        do {
            try paths.ensureDirectories()
        } catch {
            return await failed("каталоги: \(error)")
        }

        do {
            try assets.prepare(templates: templates)
        } catch {
            return await failed("гость: \(error)")
        }

        if reset {
            status.phase = .preparing
            status.detail = "сбрасываю золотой снапшот"
            await report(status)
            let identity = assets.guestIdentity(templates: templates)

            // Если ВМ уже работает, не поднимаем QEMU заново (второй qemu_init
            // на iOS невозможен): останавливаем гостя, удаляем золотой снапшот,
            // делаем system_reset и ждём холодную загрузку в том же процессе.
            // Диски (data.img и images.img) не стираются: контейнеры, тома и
            // установленные образы сохраняются. Новый снапшот снимаем после
            // загрузки.
            if let instance = handle.current {
                if QEMU.isAlive(instance) {
                log.info("engine", "сброс: перезагружаю гостя без очистки дисков")
                guard QEMU.pause(instance) == 0 else {
                    return await failed("пауза перед сбросом: \(QEMU.lastError)")
                }
                func resumeAfterFailure() async {
                    if QEMU.resume(instance) == 0 {
                        log.info("engine", "сброс прерван, гость продолжает работу")
                    } else {
                        log.error("engine", "не удалось вернуть гостя к работе: \(QEMU.lastError)")
                    }
                }
                guard QEMU.flushDataDisk(instance) == 0 else {
                    let reason = QEMU.lastError
                    await resumeAfterFailure()
                    return await failed("сброс диска данных: \(reason)")
                }
                guard QEMU.flushImagesDisk(instance) == 0 else {
                    let reason = QEMU.lastError
                    await resumeAfterFailure()
                    return await failed("сброс диска образов: \(reason)")
                }
                try? store.delete()
                log.info("golden", "золотой снапшот удалён (диски data.img и images.img сохранены)")
                guard QEMU.reset(instance) == 0 else {
                    let reason = QEMU.lastError
                    await resumeAfterFailure()
                    return await failed("перезагрузка гостя: \(reason)")
                }
                let startedAt = Date()
                guard QEMU.resume(instance) == 0 else {
                    return await failed("гость не продолжил работу после сброса: \(QEMU.lastError)")
                }
                log.info("engine", "гость перезагружен после сброса в текущем процессе")

                status.phase = .booting
                status.detail = "загружаю Alpine после сброса"
                await report(status)
                status.phase = .waitingDocker
                status.detail = "жду ответа Docker API"
                await report(status)
                switch await waitForDocker(
                    instance: instance,
                    port: EngineStatus.defaultDockerPort,
                    timeout: coldTimeout,
                    log: log,
                    console: paths.consoleLog
                ) {
                case .failed(let reason):
                    return await failed(reason)
                case .ready:
                    break
                }

                let elapsed = Date().timeIntervalSince(startedAt)
                let seconds = String(format: "%.1f", elapsed)
                status.phase = .savingGolden
                status.detail = "Docker ответил за \(seconds) с, снимаю снапшот"
                await report(status)
                let base = EngineStatus(
                    phase: .savingGolden,
                    detail: "",
                    dockerPort: status.dockerPort
                )
                _ = await saveGolden(
                    instance: instance,
                    paths: paths,
                    store: store,
                    identity: identity,
                    log: log
                ) { stage in
                    var next = base
                    next.detail = "снимаю снапшот: \(stage)"
                    await report(next)
                }
                status.markReady(.cold)
                status.detail = "сброс: готово за \(seconds) с"
                log.info("engine", "Docker готов за \(seconds) с (после сброса)")
                await report(status)
                return EngineRunResult(status: status, readySeconds: elapsed)
                } else {
                    log.warn("engine", "движок остановлен — поднимаю заново в текущем сеансе")
                    handle.set(nil)
                }
            }

            try? store.delete()
            log.info("golden", "золотой снапшот удалён (диски data.img и images.img сохранены)")
        }

        let identity = assets.guestIdentity(templates: templates)
        var golden = store.isUsable(guestIdentity: identity)
        if golden {
            status.phase = .restoring
            status.detail = "разворачиваю диски из снапшота"
            await report(status)
            if store.isStale {
                log.info("golden", "золотой снапшот на месте (рабочие диски новее) — откатываю память и диски к последней целостной точке")
            } else {
                log.info("golden", "золотой снапшот на месте — восстанавливаю диск данных и образов")
            }
            do {
                try restoreGoldenDisks(paths: paths)
            } catch {
                log.warn("golden", "диски снапшота не развернулись: \(error) — холодный старт")
                golden = false
            }
        }
        if golden {
            QEMU.restore(fromStateFile: paths.goldenVMState.path)
        } else {
            QEMU.clearRestore()
        }

        if let previous = handle.current {
            _ = QEMU.stop(previous)
            handle.set(nil)
        }

        QEMU.setLibraryDirectory(Bundle.main.bundlePath)
        guard QEMU.isAvailable else {
            return await failed("движок QEMU недоступен на этом устройстве")
        }

        if !golden && store.filesPresent {
            log.info("golden", "золотой снапшот не подходит (образ или версия) — холодный старт, новый снимок будет снят после готовности Docker")
        }

        // Консоль гостя читаем только для этой сессии запуска.
        try? FileManager.default.removeItem(at: paths.consoleLog)
        let console = ConsoleTailer(
            url: paths.consoleLog,
            onLine: { line in log.info("linux", line) },
            onError: { reason in log.warn("linux", reason) }
        )
        console.start()
        defer { console.stop() }

        let startedAt = Date()
        guard let instance = QEMU.start(
            QEMU.Configuration(
                kernel: paths.kernel.path,
                initramfs: paths.initramfs.path,
                disk: paths.guestDisk.path,
                dataDisk: paths.dataDisk.path,
                imagesDisk: paths.imagesDisk.path,
                consolePath: paths.consoleLog.path,
                memoryMB: memoryMB,
                cpus: cpuCount,
                dockerPort: Int(EngineStatus.defaultDockerPort)
            )
        ) else {
            let reason = QEMU.lastError
            return await failed("QEMU не стартовал: \(reason)")
        }
        handle.set(instance)
        log.info("engine", golden ? "движок запущен из снапшота" : "движок запущен холодно")

        status.phase = golden ? .restoring : .booting
        status.detail = golden ? "продолжаю с сохранённого состояния" : "загружаю Alpine"
        await report(status)

        if golden {
            if let restoreError = await finishRestore(instance: instance, store: store) {
                return await failed(restoreError)
            }
        }

        status.phase = .waitingDocker
        status.detail = "жду ответа Docker API"
        await report(status)

        let timeout = golden ? restoreTimeout : coldTimeout
        switch await waitForDocker(
            instance: instance,
            port: EngineStatus.defaultDockerPort,
            timeout: timeout,
            log: log,
            console: paths.consoleLog
        ) {
        case .failed(let reason):
            return await failed(reason)
        case .ready:
            break
        }

        let elapsed = Date().timeIntervalSince(startedAt)
        let seconds = String(format: "%.1f", elapsed)

        if !golden {
            status.phase = .savingGolden
            status.detail = "Docker ответил за \(seconds) с, снимаю снапшот"
            await report(status)
            log.info("golden", "Docker ответил за \(seconds) с, снимаю снапшот")
            let base = EngineStatus(
                phase: .savingGolden,
                detail: "",
                dockerPort: status.dockerPort
            )
            _ = await saveGolden(
                instance: instance,
                paths: paths,
                store: store,
                identity: identity,
                log: log
            ) { stage in
                var next = base
                next.detail = "снимаю снапшот: \(stage)"
                await report(next)
            }
        }

        status.markReady(golden ? .golden : .cold)
        status.detail = "готово за \(seconds) с"
        log.info("engine", "Docker готов за \(seconds) с (\(golden ? "снапшот" : "холодный старт"))")
        await report(status)
        return EngineRunResult(status: status, readySeconds: elapsed)
    }

    /// Развернуть оба диска из снапшота во временные файлы и подменить ими
    /// рабочие диски только после успешной распаковки обоих. Иначе сбой на
    /// втором диске оставлял машину с полузаписанными дисками.
    private static func restoreGoldenDisks(paths: SteadPaths) throws {
        let manager = FileManager.default
        let dataTmp = paths.dataDisk.appendingPathExtension("restore")
        let imagesTmp = paths.imagesDisk.appendingPathExtension("restore")
        try? manager.removeItem(at: dataTmp)
        try? manager.removeItem(at: imagesTmp)
        do {
            try SparseImage.unpack(
                stream: paths.goldenDataStream,
                map: paths.goldenDataMap,
                image: dataTmp
            )
            try SparseImage.unpack(
                stream: paths.goldenImagesStream,
                map: paths.goldenImagesMap,
                image: imagesTmp
            )
            try replaceDisk(with: dataTmp, target: paths.dataDisk)
            try replaceDisk(with: imagesTmp, target: paths.imagesDisk)
        } catch {
            try? manager.removeItem(at: dataTmp)
            try? manager.removeItem(at: imagesTmp)
            throw error
        }
    }

    private static func replaceDisk(with temporary: URL, target: URL) throws {
        let manager = FileManager.default
        let old = target.appendingPathExtension("old")
        try? manager.removeItem(at: old)
        if manager.fileExists(atPath: target.path) {
            try manager.moveItem(at: target, to: old)
        }
        do {
            try manager.moveItem(at: temporary, to: target)
            try? manager.removeItem(at: old)
        } catch {
            try? manager.moveItem(at: old, to: target)
            throw error
        }
    }

    /// Дождаться окончания загрузки состояния и снять паузу, если гость стоял.
    private static func finishRestore(instance: OpaquePointer, store: GoldenSnapshotStore) async -> String? {
        let deadline = Date().addingTimeInterval(60)
        var resumeAttempted = false
        while Date() < deadline {
            if !QEMU.isAlive(instance) {
                return "движок завершился при восстановлении"
            }
            let state = guestStatus(instance)
            switch RestoreResume.next(state: state, resumeAttempted: resumeAttempted) {
            case .pending:
                break
            case .resume:
                store.markStale()
                if QEMU.resume(instance) != 0 {
                    return "не снялась пауза: \(QEMU.lastError)"
                }
                resumeAttempted = true
                // Сразу перечитываем состояние, а не проверяем старое «paused».
                continue
            case .done:
                return nil
            case .failed(let reason):
                return reason
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return "восстановление не завершилось за 60 с"
    }

    static func guestStatus(_ instance: OpaquePointer) -> String {
        QEMU.guestStatus(instance) ?? ""
    }

    enum WaitOutcome {
        case ready
        case failed(String)
    }

    static func waitForDocker(
        instance: OpaquePointer,
        port: UInt16,
        timeout: TimeInterval,
        log: EngineLog,
        console: URL
    ) async -> WaitOutcome {
        let started = Date()
        var nextReport: TimeInterval = 5
        while Date().timeIntervalSince(started) < timeout {
            if !QEMU.isAlive(instance) {
                let tail = consoleTail(console)
                if !tail.isEmpty { log.error("console", "хвост консоли: \(tail)") }
                return .failed("движок завершился, не дождавшись Docker")
            }
            if DockerProbe.ping(port: port, timeout: 1.0) {
                return .ready
            }
            let elapsed = Date().timeIntervalSince(started)
            if elapsed >= nextReport {
                log.info("engine", "жду Docker: \(Int(elapsed)) с, гость: \(guestStatus(instance))")
                nextReport += 5
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let tail = consoleTail(console)
        if !tail.isEmpty { log.error("console", "хвост консоли: \(tail)") }
        return .failed("Docker не ответил за \(Int(timeout)) с")
    }

    /// Снять золотой снапшот: пауза → состояние → диск данных → диск образов →
    /// мета → снять паузу. При `leavePaused` (уход в фон) пауза остаётся.
    static func saveGolden(
        instance: OpaquePointer,
        paths: SteadPaths,
        store: GoldenSnapshotStore,
        identity: String,
        log: EngineLog,
        leavePaused: Bool = false,
        progress: @escaping @Sendable (String) async -> Void
    ) async -> String? {
        let totalStart = Date()
        let manager = FileManager.default
        let staging = paths.snapshotsDir.appendingPathComponent("golden.tmp", isDirectory: true)
        try? manager.removeItem(at: staging)
        do {
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            let stageSeconds = elapsed(since: totalStart)
            log.error("golden", "этап подготовка каталога: отказ за \(stageSeconds) с: \(error)")
            return "каталог: \(error)"
        }

        let vmstate = staging.appendingPathComponent("vmstate.bin")
        let dataStream = staging.appendingPathComponent("data.img.zlib")
        let dataMap = staging.appendingPathComponent("data.img.map.json")
        let imagesStream = staging.appendingPathComponent("images.img.zlib")
        let imagesMap = staging.appendingPathComponent("images.img.map.json")

        await progress("ставлю гостя на паузу")
        let pauseStart = Date()
        let paused = QEMU.pause(instance) == 0
        let pauseSeconds = elapsed(since: pauseStart)
        if paused {
            log.info("golden", "этап пауза: \(pauseSeconds) с")
        } else {
            log.warn("golden", "этап пауза: отказ за \(pauseSeconds) с: \(QEMU.lastError)")
        }

        func resumeGuest() async {
            guard paused, !leavePaused else { return }
            await progress("снимаю паузу")
            // Пометку ставим до `cont`: гость сразу начнёт писать на диски,
            // и старый снапшот не должен оказаться «свежее» этих записей.
            store.markStale()
            let resumeStart = Date()
            let resumed = QEMU.resume(instance) == 0
            let resumeSeconds = elapsed(since: resumeStart)
            if resumed {
                log.info("golden", "этап возобновление: \(resumeSeconds) с")
            } else {
                log.warn("golden", "этап возобновление: отказ за \(resumeSeconds) с: \(QEMU.lastError)")
            }
        }

        func fail(stage: String, reason: String, stageSeconds: String) async -> String? {
            await resumeGuest()
            log.error("golden", "этап \(stage): отказ за \(stageSeconds) с: \(reason) (всего \(elapsed(since: totalStart)) с)")
            try? manager.removeItem(at: staging)
            return reason
        }

        await progress("сохраняю состояние")
        let stateStart = Date()
        log.info("golden", "этап сохранение состояния: начали")
        if QEMU.saveState(instance, to: vmstate.path) != 0 {
            let reason = QEMU.lastError
            return await fail(
                stage: "сохранение состояния",
                reason: "состояние: \(reason)",
                stageSeconds: elapsed(since: stateStart)
            )
        }
        log.info("golden", "этап сохранение состояния: \(elapsed(since: stateStart)) с, vmstate.bin \(megabytes(vmstate)) МБ")

        await progress("упаковываю диск данных")
        let packStart = Date()
        log.info("golden", "этап упаковка диска данных: начали")
        do {
            _ = try SparseImage.pack(image: paths.dataDisk, stream: dataStream, map: dataMap)
        } catch {
            return await fail(
                stage: "упаковка диска данных",
                reason: "диск данных: \(error)",
                stageSeconds: elapsed(since: packStart)
            )
        }
        log.info("golden", "этап упаковка диска данных: \(elapsed(since: packStart)) с, data.img.zlib \(megabytes(dataStream)) МБ")

        await progress("упаковываю диск образов")
        let imagesStart = Date()
        log.info("golden", "этап упаковка диска образов: начали")
        do {
            _ = try SparseImage.pack(image: paths.imagesDisk, stream: imagesStream, map: imagesMap)
        } catch {
            return await fail(
                stage: "упаковка диска образов",
                reason: "диск образов: \(error)",
                stageSeconds: elapsed(since: imagesStart)
            )
        }
        log.info("golden", "этап упаковка диска образов: \(elapsed(since: imagesStart)) с, images.img.zlib \(megabytes(imagesStream)) МБ")

        await progress("переношу снапшот с меткой")
        let moveStart = Date()
        do {
            let previous = paths.snapshotsDir.appendingPathComponent("golden.prev", isDirectory: true)
            try? manager.removeItem(at: previous)
            if manager.fileExists(atPath: paths.goldenDir.path) {
                try manager.moveItem(at: paths.goldenDir, to: previous)
            }
            do {
                try manager.moveItem(at: staging, to: paths.goldenDir)
                let meta = GoldenMeta(
                    createdAt: Date(),
                    guestIdentity: identity,
                    vmstateBytes: GuestAssets.fileSize(paths.goldenVMState),
                    dataBytes: GuestAssets.fileSize(paths.goldenDataStream),
                    imagesBytes: GuestAssets.fileSize(paths.goldenImagesStream)
                )
                try store.writeMeta(meta)
                try? manager.removeItem(at: previous)
            } catch {
                // Не оставляем машину без прошлого снапшота, если новый не дописан.
                try? manager.removeItem(at: paths.goldenDir)
                if manager.fileExists(atPath: previous.path) {
                    try? manager.moveItem(at: previous, to: paths.goldenDir)
                }
                throw error
            }
        } catch {
            return await fail(
                stage: "перенос с меткой",
                reason: "перенос: \(error)",
                stageSeconds: elapsed(since: moveStart)
            )
        }
        log.info("golden", "этап перенос с меткой: \(elapsed(since: moveStart)) с, vmstate.bin \(megabytes(paths.goldenVMState)) МБ, data.img.zlib \(megabytes(paths.goldenDataStream)) МБ, images.img.zlib \(megabytes(paths.goldenImagesStream)) МБ")

        await resumeGuest()
        log.info("golden", "золотой снапшот снят за \(elapsed(since: totalStart)) с")
        return nil
    }

    private static func elapsed(since start: Date) -> String {
        String(format: "%.1f", Date().timeIntervalSince(start))
    }

    private static func megabytes(_ url: URL) -> String {
        let bytes = Double(GuestAssets.fileSize(url))
        return String(format: "%.1f", bytes / Double(1 << 20))
    }

    static func consoleTail(_ url: URL, maxLines: Int = 10) -> String {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return "" }
        let text = String(decoding: data.suffix(4096), as: UTF8.self)
        let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
        return lines.suffix(maxLines).map(String.init).joined(separator: " | ")
    }
}

@MainActor
final class EngineController: ObservableObject {
    @Published var status = EngineStatus()
    @Published var logText = ""
    @Published var sessions: [SessionSummary] = []
    @Published var viewedSession: URL?
    @Published var viewedText = ""
    @Published var copied = false
    @Published var busy = false
    @Published var readySeconds: Double?

    /// Живой ответ `docker image list` (Docker API `/images/json`).
    @Published var dockerImages: [DockerImage] = []
    @Published var dockerImagesKnown = false
    @Published var dockerContainers: [DockerContainer] = []
    @Published var dockerContainersKnown = false
    /// Образы, скачанные на iPhone в OCI-хранилище (доступны без Docker).
    @Published var localImages: [StoredImage] = []
    /// Контейнеры, созданные в приложении (доступны без Docker).
    @Published var localContainers: [LocalContainer] = []
    /// ВМ заморожена кнопкой: Docker на паузе, образы и контейнеры можно
    /// готовить на iPhone.
    @Published var vmFrozen = false
    /// Идёт импорт/создание отложенных контейнеров в Docker.
    @Published var dockerSyncing = false
    /// Операция с Docker API: скачивание образа, создание/удаление контейнера.
    @Published var operationBusy = false
    @Published var operationStage = ""
    @Published var operationError: String?
    @Published var pullProgress: DockerPullProgress?
    /// Идёт подготовка сброса: остановка контейнеров и Docker в госте.
    @Published var preparingReset = false

    let paths: SteadPaths
    private let templates: GuestTemplates?
    private let assets: GuestAssets
    private let store: GoldenSnapshotStore
    private let localStore: LocalStore
    private let log: EngineLog
    private let handle = EngineHandle()
    private var started = false
    private var monitorTask: Task<Void, Never>?
    private var restartAttempts = 0
    private var snapshotTask: Task<Void, Never>?
    /// Порты, которые приложение уже пробросило с телефона в гостя через QEMU.
    private var forwardedPorts: Set<Int> = []
    /// Контейнеры, работавшие до сброса среды: их нужно запустить после загрузки.
    private var pendingRestartContainers: [String] = []
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    init() {
        let manager = FileManager.default
        let support = (try? manager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let root = support.appendingPathComponent("Stead", isDirectory: true)
        paths = SteadPaths(root: root)
        templates = GuestTemplates.inBundle(.main)

        var session = try? SessionLog(directory: paths.logsDir)
        if session == nil {
            let fallback = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("SteadLogs", isDirectory: true)
            session = try? SessionLog(directory: fallback)
        }
        let log = EngineLog(session: session)
        self.log = log
        let assets = GuestAssets(paths: paths) { message in
            log.info("guest", message)
        }
        self.assets = assets
        store = GoldenSnapshotStore(paths: paths)
        localStore = LocalStore(root: paths.storeDir)

        log.info("app", "Stead запущен")
        do {
            try localStore.prepare()
        } catch {
            log.warn("store", "хранилище iPhone не подготовилось: \(error)")
        }
        if templates == nil {
            log.error("app", "в бандле нет гостевых файлов (vmlinuz/guest.img.zlib)")
        }
        log.setOnChange { [weak self] in
            Task { @MainActor in self?.refreshLog() }
        }
        sessions = SessionLog.sessions(in: paths.logsDir)
        loadLocalState()
        refreshLog()
    }

    func startOnAppear() {
        guard !started else { return }
        started = true
        launch(reset: false)
    }

    private var dockerClient: DockerClient {
        DockerClient(transport: LoopbackDockerTransport(port: EngineStatus.defaultDockerPort))
    }

    var canOperate: Bool {
        !busy && !operationBusy && !preparingReset && !vmFrozen && status.isReady && handle.current != nil
    }

    /// Скачивание образов и создание контейнеров не требуют Docker: работают и
    /// при замороженной ВМ, и во время загрузки движка.
    var canLocalOperate: Bool {
        !operationBusy && !preparingReset
    }

    var imageRows: [ImageRow] {
        CatalogMerge.images(stored: localImages, docker: dockerImages, dockerKnown: dockerImagesKnown)
    }

    var containerRows: [ContainerRow] {
        CatalogMerge.containers(local: localContainers, docker: dockerContainers, dockerKnown: dockerContainersKnown)
    }

    var vmToggleTitle: String {
        vmFrozen || !status.isReady ? "Включить ВМ" : "Выключить ВМ (заморозить)"
    }

    var canToggleVM: Bool {
        guard !busy, !operationBusy, !preparingReset else { return false }
        if vmFrozen { return handle.current != nil }
        if status.isReady { return handle.current != nil }
        return true
    }

    private func loadLocalState() {
        do {
            localImages = try localStore.images()
        } catch {
            log.warn("store", "образы на iPhone не прочитались: \(error)")
        }
        do {
            localContainers = try localStore.containers()
        } catch {
            log.warn("store", "контейнеры на iPhone не прочитались: \(error)")
        }
    }

    /// Кнопка «Выключить ВМ (заморозить)» / «Включить ВМ». Заморозка — пауза
    /// VCPU после `sync` гостя: Docker и контейнеры замирают, диски не рвутся,
    /// а приложение продолжает качать образы и создавать контейнеры на iPhone.
    func toggleVM() {
        if vmFrozen {
            unfreezeVM()
            return
        }
        guard !busy, !operationBusy, !preparingReset else { return }
        guard status.isReady, let instance = handle.current, QEMU.isAlive(instance) else {
            launch(reset: false)
            return
        }
        operationBusy = true
        operationError = nil
        operationStage = "замораживаю ВМ"
        let log = self.log
        Task.detached(priority: .userInitiated) { [weak self] in
            let code = QEMU.pause(instance)
            let reason = code == 0 ? "" : QEMU.lastError
            await MainActor.run {
                guard let self else { return }
                self.operationBusy = false
                self.operationStage = ""
                if code == 0 {
                    self.vmFrozen = true
                    log.info("engine", "ВМ заморожена: Docker выключен, образы и контейнеры можно готовить на iPhone")
                } else {
                    self.operationError = "не удалось заморозить ВМ: \(reason)"
                    log.error("engine", "заморозка ВМ не удалась: \(reason)")
                }
                self.refreshLog()
            }
        }
    }

    private func unfreezeVM() {
        guard vmFrozen, let instance = handle.current else { return }
        operationBusy = true
        operationError = nil
        operationStage = "включаю ВМ"
        let log = self.log
        let store = self.store
        Task.detached(priority: .userInitiated) { [weak self] in
            // Пока ВМ стояла, гость не писал на диски, но после запуска сразу
            // начнёт: старый золотой снапшот не должен перетереть работу.
            store.markStale()
            let code = QEMU.resume(instance)
            let reason = code == 0 ? "" : QEMU.lastError
            await MainActor.run {
                guard let self else { return }
                self.operationBusy = false
                self.operationStage = ""
                if code == 0 {
                    self.vmFrozen = false
                    log.info("engine", "ВМ включена после заморозки")
                    self.refreshLog()
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 700_000_000)
                        await MainActor.run {
                            guard let self, !self.vmFrozen, !self.operationBusy else { return }
                            self.refreshDocker(reason: "после включения ВМ")
                            self.syncWithDocker(reason: "после включения ВМ")
                        }
                    }
                } else {
                    self.operationError = "не удалось включить ВМ: \(reason)"
                    log.error("engine", "включение ВМ не удалось: \(reason)")
                    self.refreshLog()
                }
            }
        }
    }

    /// Сброс состояния движка. Перед перезагрузкой гостя контейнеры и Docker
    /// останавливаются штатно (`quiesce`), чтобы system_reset не рвал их
    /// запись на диск; после загрузки работавшие контейнеры запускаются снова.
    func resetGolden() {
        guard !busy, !operationBusy, !preparingReset else { return }
        guard !vmFrozen else {
            operationError = "ВМ заморожена — сначала нажмите «Включить ВМ»"
            return
        }
        guard status.isReady, let instance = handle.current, QEMU.isAlive(instance) else {
            launch(reset: true)
            return
        }
        preparingReset = true
        operationStage = "останавливаю контейнеры и Docker"
        let log = self.log
        let client = dockerClient
        Task.detached(priority: .userInitiated) { [weak self] in
            let running = (try? await client.listContainers(all: false))?.map(\.id) ?? []
            log.info("engine", "сброс: останавливаю контейнеры и Docker в госте (quiesce), работают: \(running.count)")
            let reply = GuestControl.send(command: "quiesce", timeout: 300)
            await MainActor.run {
                guard let self else { return }
                self.preparingReset = false
                self.operationStage = ""
                if reply != "ok" {
                    self.log.warn("engine", "сброс: гость не подтвердил quiesce (ответ: \(reply ?? "нет ответа")) — продолжаю перезагрузку")
                }
                self.pendingRestartContainers = running
                self.launch(reset: true)
            }
        }
    }

    /// Перечитать образы и контейнеры у живого Docker API.
    func refreshDocker(reason: String = "текущий список") {
        guard status.isReady, !vmFrozen, handle.current != nil else { return }
        let client = dockerClient
        Task.detached(priority: .utility) { [weak self] in
            let images = try? await client.listImages()
            let containers = try? await client.listContainers(all: true)
            await MainActor.run {
                self?.applyDockerImages(images, reason: reason)
                self?.applyDockerContainers(containers, reason: reason)
            }
        }
    }

    private func applyDockerImages(_ images: [DockerImage]?, reason: String) {
        guard let images else {
            dockerImagesKnown = false
            log.warn("образы", "docker image list (\(reason)): Docker API не ответил")
            return
        }
        dockerImages = images
        dockerImagesKnown = true
        let names = images.isEmpty
            ? "пусто"
            : images.map { "\($0.displayName) \($0.id.prefix(19)) \($0.sizeBytes / (1 << 20)) МБ" }.joined(separator: "; ")
        log.info("образы", "docker image list (\(reason)): \(names)")
        refreshLog()
    }

    private func applyDockerContainers(_ containers: [DockerContainer]?, reason: String) {
        guard let containers else {
            dockerContainersKnown = false
            log.warn("контейнеры", "docker container list (\(reason)): Docker API не ответил")
            return
        }
        dockerContainers = containers
        dockerContainersKnown = true
        let names = containers.isEmpty
            ? "пусто"
            : containers.map { "\($0.displayName) (\($0.state), образ \($0.image))" }.joined(separator: "; ")
        log.info("контейнеры", "docker container list (\(reason)): \(names)")
        refreshLog()
        syncHostForwards(for: containers)
    }

    /// Проброс портов опубликованных контейнеров с телефона в гостя. После
    /// холодной загрузки и восстановления снапшота таблица hostfwd у QEMU
    /// пустая (кроме служебных портов Docker API), поэтому её нужно собрать
    /// заново по живому списку контейнеров.
    private func syncHostForwards(for containers: [DockerContainer]) {
        guard let instance = handle.current, QEMU.isAlive(instance) else { return }
        let reserved: Set<Int> = [
            Int(EngineStatus.defaultDockerPort),
            Int(EngineStatus.defaultDockerPort) + 1,
            Int(EngineStatus.defaultDockerPort) + 2,
        ]
        var wanted: Set<Int> = []
        for container in containers {
            for port in container.publicPorts where !reserved.contains(port) {
                wanted.insert(port)
            }
        }
        for port in wanted.subtracting(forwardedPorts).sorted() {
            let rule = "tcp:0.0.0.0:\(port)-:\(port)"
            if QEMU.addForward(instance, rule: rule) == 0 {
                forwardedPorts.insert(port)
                log.info("порты", "проброс порта \(port) с телефона в гостя добавлен")
            } else {
                log.warn("порты", "проброс порта \(port) не добавлен: \(QEMU.lastError)")
            }
        }
        let stale = forwardedPorts.subtracting(wanted)
        for port in stale.sorted() {
            let rule = "tcp:0.0.0.0:\(port)"
            if QEMU.removeForward(instance, rule: rule) == 0 {
                log.info("порты", "проброс порта \(port) снят")
            }
            forwardedPorts.remove(port)
        }
    }

    /// Скачать образ напрямую из реестра в OCI-хранилище на iPhone: это не
    /// требует Docker и работает при замороженной ВМ, а слои качаются
    /// параллельно (несколько соединений) с проверкой sha256 каждого блоба.
    func downloadImage(reference rawReference: String) {
        guard canLocalOperate else { return }
        let reference = rawReference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reference.isEmpty else {
            operationError = "введите имя образа, например nginx:alpine"
            return
        }
        operationBusy = true
        operationError = nil
        pullProgress = DockerPullProgress(statusText: "получаю манифест (OCI, без Docker)")
        operationStage = "скачиваю \(reference)"
        let layout = localStore.layout
        let log = self.log
        log.info("образы", "скачивание образа напрямую из реестра (OCI, без Docker): \(reference)")
        Task.detached(priority: .userInitiated) { [weak self] in
            let client = RegistryClient(
                transport: URLSessionRegistryTransport(),
                availableBytes: { Self.availableDiskBytes() }
            )
            do {
                let stored = try await client.pull(reference: reference, into: layout) { progress in
                    let mapped = Self.mapPullProgress(progress)
                    Task { @MainActor in
                        self?.pullProgress = mapped
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    self.loadLocalState()
                    let size = ByteCountFormatter.string(fromByteCount: stored.sizeBytes, countStyle: .file)
                    log.info("образы", "образ скачан на iPhone: \(stored.reference) · \(size) · \(stored.digest)")
                    self.operationBusy = false
                    self.operationStage = ""
                    self.pullProgress = DockerPullProgress(
                        downloadedBytes: stored.sizeBytes,
                        totalBytes: stored.sizeBytes,
                        fraction: 1,
                        statusText: "скачано на iPhone (OCI)"
                    )
                    self.refreshLog()
                    if self.status.isReady, !self.vmFrozen, self.handle.current != nil {
                        self.syncWithDocker(reason: "после скачивания образа")
                    }
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    let message = String(describing: error)
                    self.operationBusy = false
                    self.operationStage = ""
                    self.pullProgress = nil
                    self.operationError = message
                    log.error("образы", "скачивание \(reference) не удалось: \(message)")
                }
            }
        }
    }

    private nonisolated static func availableDiskBytes() -> Int64? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private nonisolated static func mapPullProgress(_ progress: PullProgress) -> DockerPullProgress {
        let phase: String
        switch progress.phase {
        case .starting: phase = "получаю манифест"
        case .downloading: phase = "скачиваю слои"
        case .extracting: phase = "распаковываю"
        case .verifying: phase = "проверяю sha256"
        case .registering: phase = "сохраняю образ"
        }
        var parts = ["\(phase) (OCI, без Docker)"]
        if progress.activeLayers > 1 {
            parts.append("параллельно слоёв: \(progress.activeLayers)")
        }
        if progress.bytesPerSecond > 0 {
            parts.append(String(format: "%.1f МБ/с", progress.bytesPerSecond / 1_048_576))
        }
        if let remaining = progress.secondsRemaining {
            parts.append("осталось ~\(remaining) с")
        }
        return DockerPullProgress(
            downloadedBytes: progress.downloadedBytes,
            totalBytes: progress.totalBytes,
            fraction: progress.fraction,
            layersDone: progress.layersDone,
            layersKnown: progress.layersKnown,
            statusText: parts.joined(separator: " · ")
        )
    }

    func clearOperationError() {
        operationError = nil
    }

    /// Создать и сразу запустить контейнер из локального образа с пробросом
    /// порта на телефон (порт телефона = порт, опубликованный Docker в госте).
    func createAndRunContainer(
        image rawImage: String,
        name rawName: String,
        containerPort rawContainerPort: String,
        hostPort rawHostPort: String,
        command rawCommand: String
    ) {
        guard canLocalOperate else { return }
        let image = rawImage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !image.isEmpty else {
            operationError = "укажите образ, из которого создать контейнер"
            return
        }
        let containerPort = Int(rawContainerPort.trimmingCharacters(in: .whitespacesAndNewlines))
        let hostPort = Int(rawHostPort.trimmingCharacters(in: .whitespacesAndNewlines))
        if rawContainerPort.trimmingCharacters(in: .whitespaces).isEmpty
            != rawHostPort.trimmingCharacters(in: .whitespaces).isEmpty {
            operationError = "для проброса порта укажите оба порта: контейнера и телефона"
            return
        }
        if let containerPort, containerPort < 1 || containerPort > 65535 {
            operationError = "порт контейнера должен быть от 1 до 65535"
            return
        }
        if let hostPort {
            if hostPort < 1024 || hostPort > 65535 {
                operationError = "порт телефона должен быть от 1024 до 65535"
                return
            }
            let reserved: Set<Int> = [
                Int(EngineStatus.defaultDockerPort),
                Int(EngineStatus.defaultDockerPort) + 1,
                Int(EngineStatus.defaultDockerPort) + 2,
            ]
            if reserved.contains(hostPort) {
                operationError = "порт \(hostPort) занят служебными портами Docker (2375–2377)"
                return
            }
        }
        if containerPort == nil && hostPort != nil {
            operationError = "для проброса порта укажите оба порта"
            return
        }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = name.isEmpty
            ? "stead-\(String(UUID().uuidString.prefix(6)).lowercased())"
            : name
        let commandText = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = commandText.isEmpty ? [] : commandText.split(separator: " ").map(String.init)
        let container = LocalContainer(
            name: displayName,
            imageReference: image,
            command: command,
            containerPort: containerPort,
            hostPort: hostPort,
            state: .pending
        )
        do {
            var list = try localStore.containers()
            list.append(container)
            try localStore.saveContainers(list)
            localContainers = list
        } catch {
            let message = String(describing: error)
            operationError = message
            log.error("контейнеры", "контейнер \(displayName) не сохранился на iPhone: \(message)")
            return
        }
        operationError = nil
        log.info(
            "контейнеры",
            "контейнер создан на iPhone: \(displayName), образ \(image), командa \(command.joined(separator: " ").isEmpty ? "по умолчанию" : command.joined(separator: " ")), порт \(containerPort.map(String.init) ?? "—")→\(hostPort.map(String.init) ?? "—")"
        )
        refreshLog()
        if status.isReady, !vmFrozen, handle.current != nil {
            syncWithDocker(reason: "после создания контейнера")
        } else {
            log.info("контейнеры", "Docker выключен — контейнер \(displayName) ждёт включения ВМ")
        }
    }

    /// Удалить образ: из хранилища iPhone и/или из Docker. Если Docker
    /// выключен, удаление из Docker ставится в очередь и выполняется при
    /// включении ВМ.
    func deleteImageRow(_ row: ImageRow) {
        guard !operationBusy, !preparingReset else { return }
        operationError = nil
        let name = row.reference
        let dockerReady = status.isReady && !vmFrozen && handle.current != nil
        if row.inStore,
           let containers = try? localStore.containers(),
           containers.contains(where: { ImageName.same($0.imageReference, row.reference) }) {
            let message = LocalStoreError.imageInUse(row.reference).description
            operationError = message
            log.error("образы", "удаление \(name) не удалось: \(message)")
            return
        }
        if dockerReady {
            operationBusy = true
            operationStage = "удаляю образ \(name)"
            let client = dockerClient
            let log = self.log
            let store = localStore
            let hadLocal = row.inStore
            let knownDockerID = row.dockerID
            log.info("образы", "удаляю образ (iPhone и Docker): \(name)")
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    // Если список Docker устарел или образа не было в нём,
                    // всё равно проверяем Docker по имени: удаление должно
                    // убрать образ из обоих мест.
                    var dockerID = knownDockerID
                    if dockerID == nil {
                        dockerID = try await client.findImage(reference: name)?.id
                    }
                    if let dockerID {
                        try await client.removeImage(id: dockerID)
                    }
                    if hadLocal { try? store.removeImage(reference: name) }
                    await MainActor.run {
                        guard let self else { return }
                        self.loadLocalState()
                        self.operationBusy = false
                        self.operationStage = ""
                        self.log.info("образы", "образ удалён: \(name)")
                        self.refreshLog()
                        self.refreshDocker(reason: "после удаления образа")
                        self.syncWithDocker(reason: "после удаления образа", forceSnapshot: true)
                    }
                } catch {
                    await MainActor.run {
                        guard let self else { return }
                        let message = String(describing: error)
                        self.operationBusy = false
                        self.operationStage = ""
                        self.operationError = message
                        self.log.error("образы", "удаление \(name) не удалось: \(message)")
                    }
                }
            }
            return
        }
        if row.inStore {
            do {
                try localStore.removeImage(reference: row.reference)
                log.info("образы", "образ удалён с iPhone: \(name)")
            } catch {
                let message = String(describing: error)
                operationError = message
                log.error("образы", "удаление \(name) не удалось: \(message)")
                return
            }
        }
        // Docker выключен: даже если в последнем списке образа не было,
        // ставим ссылку в очередь — при включении Docker проверим и уберём,
        // если он там есть. Лишняя запись безвредна: sync её просто снимет.
        enqueuePendingDelete(imageReference: row.reference)
        if let dockerID = row.dockerID {
            dockerImages.removeAll { $0.id == dockerID }
        }
        dockerImages.removeAll { image in
            image.references.contains { ImageName.same($0, row.reference) }
        }
        log.info("образы", "Docker выключен — удаление образа \(name) из Docker отложено")
        loadLocalState()
        refreshLog()
    }

    /// Удалить контейнер: локальную запись и/или контейнер Docker. Без Docker
    /// запись убирается сразу, а удаление в Docker ждёт включения ВМ.
    func deleteContainerRow(_ row: ContainerRow) {
        guard !operationBusy, !preparingReset else { return }
        operationError = nil
        let displayName = row.displayName
        if let localID = row.localID {
            do {
                var list = try localStore.containers()
                list.removeAll { $0.id == localID }
                try localStore.saveContainers(list)
                localContainers = list
            } catch {
                let message = String(describing: error)
                operationError = message
                log.error("контейнеры", "контейнер \(displayName) не удалился с iPhone: \(message)")
                return
            }
        }
        guard let dockerID = row.dockerID else {
            log.info("контейнеры", "контейнер удалён с iPhone: \(displayName)")
            refreshLog()
            return
        }
        let dockerReady = status.isReady && !vmFrozen && handle.current != nil
        if !dockerReady {
            enqueuePendingDelete(containerID: dockerID)
            localContainers.removeAll { $0.dockerID == dockerID }
            dockerContainers.removeAll { $0.id == dockerID }
            log.info("контейнеры", "Docker выключен — удаление контейнера \(displayName) отложено")
            refreshLog()
            return
        }
        operationBusy = true
        operationStage = "удаляю контейнер \(displayName)"
        let client = dockerClient
        let log = self.log
        log.info("контейнеры", "удаляю контейнер \(displayName)")
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await client.removeContainer(id: dockerID, force: true)
                await MainActor.run {
                    guard let self else { return }
                    self.loadLocalState()
                    self.operationBusy = false
                    self.operationStage = ""
                    self.log.info("контейнеры", "контейнер удалён: \(displayName)")
                    self.refreshLog()
                    self.refreshDocker(reason: "после удаления контейнера")
                    self.syncWithDocker(reason: "после удаления контейнера", forceSnapshot: true)
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    let message = String(describing: error)
                    self.operationBusy = false
                    self.operationStage = ""
                    self.operationError = message
                    self.log.error("контейнеры", "удаление \(displayName) не удалось: \(message)")
                }
            }
        }
    }

    private func enqueuePendingDelete(containerID: String? = nil, imageReference: String? = nil) {
        var pending = (try? localStore.pendingDeletes()) ?? PendingDeletes()
        if let containerID, !pending.containerIDs.contains(containerID) {
            pending.containerIDs.append(containerID)
        }
        if let imageReference,
           !pending.imageReferences.contains(where: { ImageName.same($0, imageReference) }) {
            pending.imageReferences.append(imageReference)
        }
        do {
            try localStore.savePendingDeletes(pending)
        } catch {
            log.warn("store", "очередь удалений не сохранилась: \(error)")
        }
    }

    /// Выполнить отложенные удаления и создать в Docker контейнеры, созданные
    /// на iPhone при выключенном Docker. Образы, которых ещё нет в Docker,
    /// готовятся на диске образов iPhone и монтируются через снапшоты
    /// containerd (без `POST /images/load`).
    func syncWithDocker(reason: String, forceSnapshot: Bool = false) {
        guard !operationBusy, !preparingReset, !dockerSyncing, !vmFrozen,
              status.isReady, handle.current != nil else { return }
        operationBusy = true
        dockerSyncing = true
        operationError = nil
        operationStage = "готовлю контейнеры в Docker"
        let client = dockerClient
        let store = localStore
        let log = self.log
        let handleRef = handle
        let paths = self.paths
        let goldenStore = self.store
        let assets = self.assets
        let templates = self.templates
        log.info("docker", "синхронизация с Docker (\(reason))")
        Task.detached(priority: .userInitiated) { [weak self] in
            var changed = false
            var pending = (try? store.pendingDeletes()) ?? PendingDeletes()
            if !pending.isEmpty {
                var remainingContainers: [String] = []
                for id in pending.containerIDs {
                    do {
                        try await client.removeContainer(id: id, force: true)
                        changed = true
                        log.info("контейнеры", "отложенное удаление выполнено: \(id.prefix(12))")
                    } catch let error as DockerClientError {
                        if case .unexpectedStatus(let code, _) = error, code == 404 {
                            log.info("контейнеры", "отложенное удаление \(id.prefix(12)): в Docker уже нет")
                        } else {
                            remainingContainers.append(id)
                            log.warn("контейнеры", "отложенное удаление \(id.prefix(12)) не удалось: \(error)")
                        }
                    } catch {
                        remainingContainers.append(id)
                        log.warn("контейнеры", "отложенное удаление \(id.prefix(12)) не удалось: \(error)")
                    }
                }
                pending.containerIDs = remainingContainers
                if !pending.imageReferences.isEmpty,
                   let images = try? await client.listImages() {
                    var remainingImages: [String] = []
                    for reference in pending.imageReferences {
                        let matches = images.filter { image in
                            image.references.contains { ImageName.same($0, reference) }
                        }
                        if matches.isEmpty {
                            log.info("образы", "отложенное удаление \(reference): в Docker уже нет")
                            continue
                        }
                        var failed = false
                        for image in matches {
                            do {
                                try await client.removeImage(id: image.id)
                                changed = true
                            } catch {
                                failed = true
                                log.warn("образы", "отложенное удаление \(reference) не удалось: \(error)")
                            }
                        }
                        if failed { remainingImages.append(reference) } else {
                            log.info("образы", "отложенное удаление образа выполнено: \(reference)")
                        }
                    }
                    pending.imageReferences = remainingImages
                }
                try? store.savePendingDeletes(pending)
            }

            // Записи iPhone — источник правды для контейнеров, созданных в
            // приложении. После восстановления снимка старше этих записей
            // (или потери контейнера Docker) запись возвращается в pending,
            // чтобы контейнер был создан и запущен заново.
            if let dockerContainers = try? await client.listContainers(all: true) {
                let ids = Set(dockerContainers.map(\.id))
                if let reconciled = try? store.reconcileContainers(withDockerIDs: ids),
                   reconciled.changed {
                    log.info("контейнеры", "записи iPhone разошлись с Docker — недостающие контейнеры создаю заново")
                    changed = true
                }
            }

            do {
                let installed = try await Self.prepareImagesForDocker(
                    client: client,
                    store: store,
                    goldenStore: goldenStore,
                    paths: paths,
                    handleRef: handleRef,
                    log: log
                )
                if installed { changed = true }
            } catch {
                log.error("образы", "подготовка образов на диске iPhone не удалась: \(error)")
            }

            let containers = (try? store.containers()) ?? []
            for var container in containers where container.isPending {
                do {
                    try await Self.ensureImageInDocker(
                        reference: container.imageReference,
                        client: client,
                        store: store,
                        log: log
                    )
                    let request = Self.dockerCreateRequest(for: container)
                    let id: String
                    if let existing = container.dockerID {
                        id = existing
                    } else {
                        id = try await client.createContainer(
                            name: container.name.isEmpty ? nil : container.name,
                            request: request
                        )
                        container.dockerID = id
                    }
                    try await client.startContainer(id: id)
                    if let hostPort = container.hostPort, let instance = handleRef.current {
                        let rule = "tcp:0.0.0.0:\(hostPort)-:\(hostPort)"
                        if QEMU.addForward(instance, rule: rule) == 0 {
                            await MainActor.run { [weak self] in _ = self?.forwardedPorts.insert(hostPort) }
                            log.info("порты", "проброс порта \(hostPort) с телефона в гостя добавлен")
                        } else {
                            log.warn("порты", "проброс порта \(hostPort) не добавлен: \(QEMU.lastError)")
                        }
                    }
                    container.state = .running
                    container.error = nil
                    try Self.updateContainer(container, in: store)
                    changed = true
                    log.info("контейнеры", "контейнер \(container.displayName) создан и запущен в Docker: \(id.prefix(12))")
                } catch {
                    container.state = .failed
                    container.error = String(describing: error)
                    try? Self.updateContainer(container, in: store)
                    log.error("контейнеры", "контейнер \(container.displayName) не создан в Docker: \(container.error ?? "")")
                }
                await MainActor.run { [weak self] in self?.loadLocalState() }
            }

            // Изменилось состояние Docker (образы, контейнеры, удаления) —
            // сразу фиксируем новую целостную точку: принудительное закрытие
            // приложения не даст снять снимок в фоне, а следующий запуск
            // должен подняться из снапшота, а не с нуля.
            if (changed || forceSnapshot), let instance = handleRef.current, QEMU.isAlive(instance) {
                let identity = templates.map { assets.guestIdentity(templates: $0) } ?? ""
                let savedAt = Date()
                log.info("golden", "снимаю снимок после синхронизации с Docker (\(reason))")
                let error = await EngineRunner.saveGolden(
                    instance: instance,
                    paths: paths,
                    store: goldenStore,
                    identity: identity,
                    log: log,
                    progress: { _ in }
                )
                if let error {
                    log.warn("golden", "снимок после синхронизации не снят: \(error)")
                } else {
                    let seconds = String(format: "%.1f", Date().timeIntervalSince(savedAt))
                    log.info("golden", "снимок после синхронизации готов за \(seconds) с")
                }
            }

            await MainActor.run {
                guard let self else { return }
                self.operationBusy = false
                self.dockerSyncing = false
                self.operationStage = ""
                self.loadLocalState()
                self.refreshLog()
                self.refreshDocker(reason: reason)
            }
        }
    }

    private nonisolated static func updateContainer(_ container: LocalContainer, in store: LocalStore) throws {
        var list = try store.containers()
        if let index = list.firstIndex(where: { $0.id == container.id }) {
            list[index] = container
        } else {
            list.append(container)
        }
        try store.saveContainers(list)
    }

    private nonisolated static func dockerCreateRequest(for container: LocalContainer) -> DockerCreateContainerRequest {
        var request = DockerCreateContainerRequest(
            image: container.imageReference,
            cmd: container.command.isEmpty ? nil : container.command,
            hostConfig: .init(restartPolicy: .init(name: "unless-stopped"))
        )
        if let containerPort = container.containerPort, let hostPort = container.hostPort {
            let key = "\(containerPort)/tcp"
            request.exposedPorts = [key: [:]]
            request.hostConfig?.portBindings = [
                key: [.init(hostIP: "0.0.0.0", hostPort: String(hostPort))]
            ]
        } else if let containerPort = container.containerPort {
            request.exposedPorts = ["\(containerPort)/tcp": [:]]
        }
        return request
    }

    /// Убедиться, что образ есть в Docker. Все образы из хранилища iPhone
    /// заранее раскладываются на диск образов и регистрируются в containerd
    /// (`prepareImagesForDocker`), поэтому здесь только проверка: если образа
    /// в Docker всё ещё нет — это ошибка подготовки, а не повод гонять
    /// медленный `POST /images/load`.
    private nonisolated static func ensureImageInDocker(
        reference: String,
        client: DockerClient,
        store: LocalStore,
        log: EngineLog
    ) async throws {
        if try await client.findImage(reference: reference) != nil { return }
        guard let stored = try store.storedReference(matching: reference) else {
            throw LocalStoreError.io("образа «\(reference)» нет ни в хранилище iPhone, ни в Docker — скачайте его")
        }
        throw LocalStoreError.io("образ \(stored) не подготовлен на диске iPhone для Docker")
    }

    /// Подготовить все образы из OCI-хранилища iPhone к работе в Docker без
    /// импорта через Docker API. Протокол: гость останавливает dockerd и
    /// размонтирует vdc → хост кладёт расклад в /steady-oci → гость
    /// регистрирует манифесты без распаковки и создаёт пустые снапшоты →
    /// хост пишет слои через lwext4 → гость поднимает Docker. Docker сразу
    /// видит готовые образы, слои не распаковываются dockerd'ом.
    private nonisolated static func prepareImagesForDocker(
        client: DockerClient,
        store: LocalStore,
        goldenStore: GoldenSnapshotStore,
        paths: SteadPaths,
        handleRef: EngineHandle,
        log: EngineLog
    ) async throws -> Bool {
        let stored = try store.images()
        guard !stored.isEmpty else { return false }
        let dockerImages = try await client.listImages()
        let missing = stored.filter { image in
            !dockerImages.contains { dockerImage in
                dockerImage.references.contains { ImageName.same($0, image.reference) }
            }
        }
        guard !missing.isEmpty else { return false }
        guard let instance = handleRef.current, QEMU.isAlive(instance) else {
            throw LocalStoreError.io("движок не запущен — образы не подготовить")
        }
        let started = Date()
        let names = missing.map { ImageName.display(of: $0.reference) }.joined(separator: ", ")
        log.info("образы", "готовлю образы на диске iPhone: нет в Docker \(missing.count) (\(names))")
        guard GuestControl.send(command: "freeze", timeout: 180) == "ok" else {
            throw LocalStoreError.io("гость не остановил Docker и не отмонтировал диск образов")
        }
        var guestFrozen = true
        var paused = false
        do {
            guard QEMU.pause(instance) == 0 else {
                throw LocalStoreError.io("не удалось поставить ВМ на паузу: \(QEMU.lastError)")
            }
            paused = true
            let layoutChanged = try TestImageInstaller.ensureLayout(
                imagesDisk: paths.imagesDisk,
                layout: store.layout,
                log: { message in log.info("образы", message) }
            )
            log.info("образы", layoutChanged ? "расклад OCI на диске образов обновлён" : "расклад OCI на диске образов уже актуален")
            // Диск образов изменился после снятия золотого снапшота — старый
            // снапшот больше не соответствует состоянию диска.
            goldenStore.markStale()
            guard QEMU.resume(instance) == 0 else {
                throw LocalStoreError.io("не удалось снять паузу ВМ: \(QEMU.lastError)")
            }
            paused = false
            log.info("образы", "регистрирую образы в containerd без распаковки")
            guard GuestControl.send(command: "stage", timeout: 1800) == "ok" else {
                throw LocalStoreError.io("гость не зарегистрировал образы в containerd")
            }
            guard QEMU.pause(instance) == 0 else {
                throw LocalStoreError.io("не удалось поставить ВМ на паузу перед записью слоёв: \(QEMU.lastError)")
            }
            paused = true
            let installed = try TestImageInstaller.installPending(
                imagesDisk: paths.imagesDisk,
                layout: store.layout,
                log: { message in log.info("образы", message) }
            )
            log.info("образы", "слои записаны на диск iPhone: новых образов \(installed.count)")
            goldenStore.markStale()
            guard QEMU.resume(instance) == 0 else {
                throw LocalStoreError.io("не удалось снять паузу ВМ: \(QEMU.lastError)")
            }
            paused = false
            log.info("образы", "включаю Docker в госте")
            guard GuestControl.send(command: "thaw", timeout: 1800) == "ok" else {
                throw LocalStoreError.io("гость не поднял Docker после записи образов")
            }
            guestFrozen = false
            switch await EngineRunner.waitForDocker(
                instance: instance,
                port: EngineStatus.defaultDockerPort,
                timeout: 180,
                log: log,
                console: paths.consoleLog
            ) {
            case .failed(let reason):
                throw LocalStoreError.io("Docker не ответил после подготовки образов: \(reason)")
            case .ready:
                break
            }
            let elapsed = String(format: "%.1f", Date().timeIntervalSince(started))
            log.info("образы", "образы готовы в Docker через диск iPhone за \(elapsed) с")
            return true
        } catch {
            if paused {
                _ = QEMU.resume(instance)
            }
            if guestFrozen {
                _ = GuestControl.send(command: "thaw", timeout: 1800)
                _ = await EngineRunner.waitForDocker(
                    instance: instance,
                    port: EngineStatus.defaultDockerPort,
                    timeout: 180,
                    log: log,
                    console: paths.consoleLog
                )
            }
            throw error
        }
    }

    /// После сброса вернуть к жизни контейнеры, работавшие до перезагрузки.
    private func restartPendingContainers() {
        guard !pendingRestartContainers.isEmpty else { return }
        let ids = pendingRestartContainers
        pendingRestartContainers = []
        let client = dockerClient
        let log = self.log
        Task.detached(priority: .utility) { [weak self] in
            for id in ids {
                do {
                    try await client.startContainer(id: id)
                    log.info("контейнеры", "после сброса запущен контейнер \(id.prefix(12))")
                } catch {
                    log.warn("контейнеры", "после сброса контейнер \(id.prefix(12)) не запустился: \(error)")
                }
            }
            await MainActor.run {
                self?.refreshDocker(reason: "после сброса")
            }
        }
    }

    /// Уход приложения в фон: снять согласованный снимок всей машины (память
    /// QEMU + data.img + images.img) и оставить гостя на паузе. Контейнеры при
    /// этом не останавливаются: пауза VCPU и sync перед сохранением дают
    /// целостный снимок, а при возврате приложение продолжит с того же места.
    func enterBackground() {
        guard !vmFrozen, !busy, !preparingReset, handle.current != nil else { return }
        guard !operationBusy else {
            // Долгая операция (скачивание образа) не должна пересечься со
            // снятием состояния; просто ставим гостя на паузу.
            if let instance = handle.current {
                Task.detached { _ = QEMU.pause(instance) }
            }
            return
        }
        if let existing = snapshotTask {
            _ = existing
            return
        }
        let instance = handle.current
        let paths = self.paths
        let store = self.store
        let assets = self.assets
        let templates = self.templates
        let log = self.log
        let support = paths.root
        _ = support
        let background = UIApplication.shared
        backgroundTaskID = background.beginBackgroundTask(withName: "stead-snapshot") { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.log.warn("golden", "фоновое время закончилось до конца снапшота")
                if self.backgroundTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
                    self.backgroundTaskID = .invalid
                }
            }
        }
        let task = Task.detached(priority: .utility) { [weak self] in
            let start = Date()
            log.info("golden", "приложение уходит в фон — сохраняю состояние Docker")
            guard let instance else { return }
            let identity = templates.map { assets.guestIdentity(templates: $0) } ?? ""
            let error = await EngineRunner.saveGolden(
                instance: instance,
                paths: paths,
                store: store,
                identity: identity,
                log: log,
                leavePaused: true,
                progress: { _ in }
            )
            if let error {
                log.warn("golden", "снапшот при уходе в фон не снят: \(error)")
                _ = QEMU.pause(instance)
            } else {
                let seconds = String(format: "%.1f", Date().timeIntervalSince(start))
                log.info("golden", "состояние сохранено при уходе в фон за \(seconds) с; контейнеры продолжат работу после возврата")
            }
            await MainActor.run {
                guard let self else { return }
                self.snapshotTask = nil
                if self.backgroundTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
                    self.backgroundTaskID = .invalid
                }
            }
        }
        snapshotTask = task
    }

    func enterForeground() {
        guard !vmFrozen else { return }
        guard handle.current != nil else { return }
        let pending = snapshotTask
        snapshotTask = nil
        guard let instance = handle.current else { return }
        let log = self.log
        let store = GoldenSnapshotStore(paths: self.paths)
        Task.detached {
            if let pending {
                _ = await pending.value
            }
            store.markStale()
            if QEMU.resume(instance) == 0 {
                log.info("engine", "работа продолжена после фона")
            }
        }
        // После возврата на экран перечитываем списки: состояние Docker API
        // могло измениться, пока приложение было на паузе.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            await MainActor.run {
                self?.refreshDocker(reason: "после возврата на экран")
            }
        }
    }

    private func launch(reset: Bool, automatic: Bool = false) {
        guard !busy, !operationBusy, !preparingReset else { return }
        guard let templates else {
            status.fail("в сборке нет гостевых файлов")
            return
        }
        if !automatic {
            restartAttempts = 0
        }
        monitorTask?.cancel()
        monitorTask = nil
        busy = true
        readySeconds = nil
        dockerImages = []
        dockerImagesKnown = false
        dockerContainers = []
        dockerContainersKnown = false
        operationError = nil
        operationStage = ""
        pullProgress = nil
        forwardedPorts = []
        vmFrozen = false
        let log = self.log
        log.info("app", reset ? "сброс золотого снапшота" : "запуск движка")

        let paths = self.paths
        let assets = self.assets
        let store = self.store
        let handle = self.handle
        Task.detached(priority: .userInitiated) { [weak self] in
            let report: @Sendable (EngineStatus) async -> Void = { status in
                await MainActor.run { self?.status = status }
            }
            let result = await EngineRunner.run(
                paths: paths,
                assets: assets,
                store: store,
                templates: templates,
                handle: handle,
                log: log,
                reset: reset,
                report: report
            )
            await MainActor.run {
                guard let self else { return }
                self.busy = false
                self.status = result.status
                self.readySeconds = result.readySeconds
                self.refreshLog()
                if self.status.phase == .ready {
                    self.restartAttempts = 0
                    self.startMonitor()
                    self.refreshDocker(reason: "после запуска")
                    self.restartPendingContainers()
                    self.syncWithDocker(reason: "после запуска")
                } else if result.readySeconds == nil,
                          self.status.detail.contains("движок завершился"),
                          self.restartAttempts < 3 {
                    self.restartAttempts += 1
                    self.log.warn(
                        "engine",
                        "движок завершился при запуске — перезапускаю (\(self.restartAttempts) из 3)"
                    )
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        await MainActor.run {
                            self?.launch(reset: false, automatic: true)
                        }
                    }
                }
            }
        }
    }

    /// Следит за живым движком: если QEMU завершился сам (краш гостя или
    /// движка), поднимает его заново в этом же сеансе, а не оставляет
    /// приложение с мёртвым Docker до перезапуска.
    private func startMonitor() {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard !self.busy, !self.operationBusy, !self.preparingReset, !self.vmFrozen, self.status.phase == .ready else { continue }
                guard let instance = self.handle.current else { continue }
                if !QEMU.isAlive(instance) {
                    self.restartAttempts += 1
                    if self.restartAttempts > 3 {
                        self.log.error("engine", "движок не поднялся после трёх перезапусков — нужен сброс")
                        self.status.fail("движок не поднялся после трёх перезапусков — нажмите «Сбросить»")
                        self.handle.set(nil)
                        return
                    }
                    self.log.warn(
                        "engine",
                        "движок неожиданно завершился — перезапускаю (\(self.restartAttempts) из 3)"
                    )
                    self.handle.set(nil)
                    self.launch(reset: false, automatic: true)
                    return
                }
            }
        }
    }

    // MARK: - Логи

    private func refreshLog() {
        let text = log.currentText()
        logText = text
        if viewedSession == nil {
            viewedText = text
        }
        sessions = SessionLog.sessions(in: paths.logsDir)
    }

    var viewedTitle: String {
        guard let url = viewedSession else { return "Текущий запуск" }
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM HH:mm:ss"
        if let started = SessionLog.sessions(in: paths.logsDir).first(where: { $0.url == url })?.startedAt {
            return formatter.string(from: started)
        }
        return url.lastPathComponent
    }

    func viewSession(_ url: URL?) {
        viewedSession = url
        if let url {
            viewedText = SessionLog.readText(at: url)
        } else {
            viewedText = logText
        }
    }

    func copyViewed() {
        UIPasteboard.general.string = viewedText
        copied = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await MainActor.run { self?.copied = false }
        }
    }
}
