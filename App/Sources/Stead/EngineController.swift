import Foundation
import SwiftUI
import UIKit
import SteadCore
import QEMUShim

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
                if stead_qemu_is_alive(instance) != 0 {
                log.info("engine", "сброс: перезагружаю гостя без очистки дисков")
                guard stead_qemu_pause(instance) == 0 else {
                    return await failed("пауза перед сбросом: \(String(cString: stead_qemu_last_error()))")
                }
                func resumeAfterFailure() async {
                    if stead_qemu_resume(instance) == 0 {
                        log.info("engine", "сброс прерван, гость продолжает работу")
                    } else {
                        log.error("engine", "не удалось вернуть гостя к работе: \(String(cString: stead_qemu_last_error()))")
                    }
                }
                guard stead_qemu_flush_data_disk(instance) == 0 else {
                    let reason = String(cString: stead_qemu_last_error())
                    await resumeAfterFailure()
                    return await failed("сброс диска данных: \(reason)")
                }
                guard stead_qemu_flush_images_disk(instance) == 0 else {
                    let reason = String(cString: stead_qemu_last_error())
                    await resumeAfterFailure()
                    return await failed("сброс диска образов: \(reason)")
                }
                try? store.delete()
                log.info("golden", "золотой снапшот удалён (диски data.img и images.img сохранены)")
                guard stead_qemu_reset(instance) == 0 else {
                    let reason = String(cString: stead_qemu_last_error())
                    await resumeAfterFailure()
                    return await failed("перезагрузка гостя: \(reason)")
                }
                let startedAt = Date()
                guard stead_qemu_resume(instance) == 0 else {
                    return await failed("гость не продолжил работу после сброса: \(String(cString: stead_qemu_last_error()))")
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
            log.info("golden", "золотой снапшот на месте — восстанавливаю диск данных и образов")
            do {
                try restoreGoldenDisks(paths: paths)
            } catch {
                log.warn("golden", "диски снапшота не развернулись: \(error) — холодный старт")
                golden = false
            }
        }
        if golden {
            stead_qemu_set_restore_source(paths.goldenVMState.path)
        } else {
            stead_qemu_clear_restore_source()
        }

        if let previous = handle.current {
            _ = stead_qemu_stop(previous)
            handle.set(nil)
        }

        stead_qemu_set_library_dir(Bundle.main.bundlePath)
        guard stead_qemu_is_available() != 0 else {
            return await failed("движок QEMU недоступен на этом устройстве")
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
        guard let instance = stead_qemu_start(
            paths.kernel.path,
            paths.initramfs.path,
            paths.guestDisk.path,
            paths.dataDisk.path,
            paths.imagesDisk.path,
            paths.consoleLog.path,
            Int32(memoryMB),
            Int32(cpuCount),
            Int32(EngineStatus.defaultDockerPort)
        ) else {
            let reason = String(cString: stead_qemu_last_error())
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
            if stead_qemu_is_alive(instance) == 0 {
                return "движок завершился при восстановлении"
            }
            let state = guestStatus(instance)
            switch RestoreResume.next(state: state, resumeAttempted: resumeAttempted) {
            case .pending:
                break
            case .resume:
                store.markStale()
                if stead_qemu_resume(instance) != 0 {
                    return "не снялась пауза: \(String(cString: stead_qemu_last_error()))"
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
        var buffer = [CChar](repeating: 0, count: 32)
        let code = stead_qemu_guest_status(instance, &buffer, buffer.count)
        guard code == 0 else { return "" }
        let end = buffer.firstIndex(of: 0) ?? buffer.count
        return String(decoding: buffer[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    enum WaitOutcome {
        case ready
        case failed(String)
    }

    private static func waitForDocker(
        instance: OpaquePointer,
        port: UInt16,
        timeout: TimeInterval,
        log: EngineLog,
        console: URL
    ) async -> WaitOutcome {
        let started = Date()
        var nextReport: TimeInterval = 5
        while Date().timeIntervalSince(started) < timeout {
            if stead_qemu_is_alive(instance) == 0 {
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
        let paused = stead_qemu_pause(instance) == 0
        let pauseSeconds = elapsed(since: pauseStart)
        if paused {
            log.info("golden", "этап пауза: \(pauseSeconds) с")
        } else {
            log.warn("golden", "этап пауза: отказ за \(pauseSeconds) с: \(String(cString: stead_qemu_last_error()))")
        }

        func resumeGuest() async {
            guard paused, !leavePaused else { return }
            await progress("снимаю паузу")
            // Пометку ставим до `cont`: гость сразу начнёт писать на диски,
            // и старый снапшот не должен оказаться «свежее» этих записей.
            store.markStale()
            let resumeStart = Date()
            let resumed = stead_qemu_resume(instance) == 0
            let resumeSeconds = elapsed(since: resumeStart)
            if resumed {
                log.info("golden", "этап возобновление: \(resumeSeconds) с")
            } else {
                log.warn("golden", "этап возобновление: отказ за \(resumeSeconds) с: \(String(cString: stead_qemu_last_error()))")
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
        if stead_qemu_save_state(instance, vmstate.path) != 0 {
            let reason = String(cString: stead_qemu_last_error())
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

        log.info("app", "Stead запущен")
        if templates == nil {
            log.error("app", "в бандле нет гостевых файлов (vmlinuz/guest.img.zlib)")
        }
        log.setOnChange { [weak self] in
            Task { @MainActor in self?.refreshLog() }
        }
        sessions = SessionLog.sessions(in: paths.logsDir)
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
        !busy && !operationBusy && !preparingReset && status.isReady && handle.current != nil
    }

    /// Сброс состояния движка. Перед перезагрузкой гостя контейнеры и Docker
    /// останавливаются штатно (`quiesce`), чтобы system_reset не рвал их
    /// запись на диск; после загрузки работавшие контейнеры запускаются снова.
    func resetGolden() {
        guard !busy, !operationBusy, !preparingReset else { return }
        guard status.isReady, let instance = handle.current, stead_qemu_is_alive(instance) != 0 else {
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
        guard status.isReady, handle.current != nil else { return }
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
        guard let instance = handle.current, stead_qemu_is_alive(instance) != 0 else { return }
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
            if stead_qemu_add_hostfwd(instance, rule) == 0 {
                forwardedPorts.insert(port)
                log.info("порты", "проброс порта \(port) с телефона в гостя добавлен")
            } else {
                log.warn("порты", "проброс порта \(port) не добавлен: \(String(cString: stead_qemu_last_error()))")
            }
        }
        let stale = forwardedPorts.subtracting(wanted)
        for port in stale.sorted() {
            let rule = "tcp:0.0.0.0:\(port)"
            if stead_qemu_remove_hostfwd(instance, rule) == 0 {
                log.info("порты", "проброс порта \(port) снят")
            }
            forwardedPorts.remove(port)
        }
    }

    /// Скачать образ из реестра через Docker API (образ сразу попадает в
    /// containerd на диске образов; отдельного tar на телефоне не остаётся).
    func downloadImage(reference rawReference: String) {
        guard canOperate else { return }
        let reference = rawReference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reference.isEmpty else {
            operationError = "введите имя образа, например nginx:alpine"
            return
        }
        operationBusy = true
        operationError = nil
        pullProgress = DockerPullProgress(statusText: "подключаюсь к Docker")
        operationStage = "скачиваю \(reference)"
        let client = dockerClient
        let log = self.log
        log.info("образы", "скачивание образа: \(reference)")
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await client.pullImage(reference: reference, platform: "linux/arm64") { progress in
                    Task { @MainActor in
                        self?.pullProgress = progress
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    self.log.info("образы", "образ скачан: \(reference)")
                    self.operationBusy = false
                    self.operationStage = ""
                    self.pullProgress = DockerPullProgress(fraction: 1, statusText: "скачано")
                    self.refreshDocker(reason: "после скачивания")
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    let message = String(describing: error)
                    self.operationBusy = false
                    self.operationStage = ""
                    self.pullProgress = nil
                    self.operationError = message
                    self.log.error("образы", "скачивание \(reference) не удалось: \(message)")
                }
            }
        }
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
        guard canOperate else { return }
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
        let commandText = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = commandText.isEmpty ? nil : commandText.split(separator: " ").map(String.init)

        var request = DockerCreateContainerRequest(
            image: image,
            cmd: command,
            hostConfig: .init(restartPolicy: .init(name: "unless-stopped"))
        )
        if let containerPort, let hostPort {
            let key = "\(containerPort)/tcp"
            request.exposedPorts = [key: [:]]
            request.hostConfig?.portBindings = [
                key: [.init(hostIP: "0.0.0.0", hostPort: String(hostPort))]
            ]
        } else if let containerPort {
            request.exposedPorts = ["\(containerPort)/tcp": [:]]
        }

        operationBusy = true
        operationError = nil
        operationStage = "создаю контейнер \(name.isEmpty ? image : name)"
        let client = dockerClient
        let log = self.log
        let instance = handle.current
        log.info("контейнеры", "создаю контейнер: образ \(image), имя \(name.isEmpty ? "(авто)" : name), командa \(command?.joined(separator: " ") ?? "по умолчанию"), порт \(containerPort.map(String.init) ?? "—")→\(hostPort.map(String.init) ?? "—")")
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let id = try await client.createContainer(
                    name: name.isEmpty ? nil : name,
                    request: request
                )
                try await client.startContainer(id: id)
                if let hostPort {
                    if let instance {
                        let rule = "tcp:0.0.0.0:\(hostPort)-:\(hostPort)"
                        if stead_qemu_add_hostfwd(instance, rule) == 0 {
                            await MainActor.run { _ = self?.forwardedPorts.insert(hostPort) }
                            log.info("порты", "проброс порта \(hostPort) с телефона в гостя добавлен")
                        } else {
                            log.warn("порты", "проброс порта \(hostPort) не добавлен: \(String(cString: stead_qemu_last_error()))")
                        }
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    self.log.info("контейнеры", "контейнер создан и запущен: \(id.prefix(12))")
                    self.operationBusy = false
                    self.operationStage = ""
                    self.refreshDocker(reason: "после создания контейнера")
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    let message = String(describing: error)
                    self.operationBusy = false
                    self.operationStage = ""
                    self.operationError = message
                    self.log.error("контейнеры", "создание контейнера не удалось: \(message)")
                }
            }
        }
    }

    func deleteImage(id: String, displayName: String) {
        guard canOperate else { return }
        operationBusy = true
        operationError = nil
        operationStage = "удаляю образ \(displayName)"
        let client = dockerClient
        let log = self.log
        log.info("образы", "удаляю образ \(displayName)")
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await client.removeImage(id: id)
                await MainActor.run {
                    guard let self else { return }
                    self.log.info("образы", "образ удалён: \(displayName)")
                    self.operationBusy = false
                    self.operationStage = ""
                    self.refreshDocker(reason: "после удаления образа")
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    let message = String(describing: error)
                    self.operationBusy = false
                    self.operationStage = ""
                    self.operationError = message
                    self.log.error("образы", "удаление \(displayName) не удалось: \(message)")
                }
            }
        }
    }

    func deleteContainer(id: String, displayName: String) {
        guard canOperate else { return }
        operationBusy = true
        operationError = nil
        operationStage = "удаляю контейнер \(displayName)"
        let client = dockerClient
        let log = self.log
        log.info("контейнеры", "удаляю контейнер \(displayName)")
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await client.removeContainer(id: id, force: true)
                await MainActor.run {
                    guard let self else { return }
                    self.log.info("контейнеры", "контейнер удалён: \(displayName)")
                    self.operationBusy = false
                    self.operationStage = ""
                    self.refreshDocker(reason: "после удаления контейнера")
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
        guard !busy, !preparingReset, handle.current != nil else { return }
        guard !operationBusy else {
            // Долгая операция (скачивание образа) не должна пересечься со
            // снятием состояния; просто ставим гостя на паузу.
            if let instance = handle.current {
                Task.detached { _ = stead_qemu_pause(instance) }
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
                _ = stead_qemu_pause(instance)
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
            if stead_qemu_resume(instance) == 0 {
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
                guard !self.busy, !self.operationBusy, !self.preparingReset, self.status.phase == .ready else { continue }
                guard let instance = self.handle.current else { continue }
                if stead_qemu_is_alive(instance) == 0 {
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
