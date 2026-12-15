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
        let needsImageInstall = TestImageInstaller.needsInstall(
            imagesDisk: paths.imagesDisk,
            archive: templates.testImageArchive
        )

        if reset {
            status.phase = .preparing
            status.detail = "сбрасываю золотой снапшот"
            await report(status)
            let identity = assets.guestIdentity(templates: templates)

            // Если ВМ уже работает, не поднимаем QEMU заново (второй qemu_init
            // на iOS невозможен): останавливаем гостя, подменяем диск данных на
            // месте, делаем system_reset и ждём холодную загрузку в том же
            // процессе. Новый золотой снапшот снимаем сразу после загрузки.
            if let instance = handle.current {
                if stead_qemu_is_alive(instance) != 0 {
                log.info("engine", "сброс: останавливаю гостя для замены диска данных")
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
                try? store.delete()
                log.info("golden", "золотой снапшот удалён")
                do {
                    try assets.resetDataDisk(templates: templates)
                } catch {
                    await resumeAfterFailure()
                    return await failed("сброс диска данных: \(error)")
                }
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

                if needsImageInstall {
                    status.detail = "устанавливаю тестовый образ в ext4-диск"
                    await report(status)
                    if let installError = await installTestImage(
                        instance: instance,
                        paths: paths,
                        templates: templates,
                        log: log
                    ) {
                        log.warn("образы", "тестовый образ не установлен: \(installError)")
                        switch await waitForDocker(
                            instance: instance,
                            port: EngineStatus.defaultDockerPort,
                            timeout: coldTimeout,
                            log: log,
                            console: paths.consoleLog
                        ) {
                        case .failed(let reason): return await failed(reason)
                        case .ready: break
                        }
                    }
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
            log.info("golden", "золотой снапшот удалён")
            do {
                try assets.resetDataDisk(templates: templates)
            } catch {
                return await failed("сброс диска данных: \(error)")
            }
        }

        let identity = assets.guestIdentity(templates: templates)
        var golden = store.isUsable(guestIdentity: identity)
        if golden {
            status.phase = .restoring
            status.detail = "разворачиваю диск данных из снапшота"
            await report(status)
            log.info("golden", "золотой снапшот на месте — восстанавливаю")
            do {
                try SparseImage.unpack(
                    stream: paths.goldenDataStream,
                    map: paths.goldenDataMap,
                    image: paths.dataDisk
                )
            } catch {
                log.warn("golden", "диск данных снапшота не развернулся: \(error) — холодный старт")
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
            if let restoreError = await finishRestore(instance: instance) {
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

        if !golden && needsImageInstall {
            status.phase = .waitingDocker
            status.detail = "устанавливаю тестовый образ в ext4-диск"
            await report(status)
            if let installError = await installTestImage(
                instance: instance,
                paths: paths,
                templates: templates,
                log: log
            ) {
                log.warn("образы", "тестовый образ не установлен: \(installError)")
                switch await waitForDocker(
                    instance: instance,
                    port: EngineStatus.defaultDockerPort,
                    timeout: coldTimeout,
                    log: log,
                    console: paths.consoleLog
                ) {
                case .failed(let reason): return await failed(reason)
                case .ready: break
                }
            }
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

    /// Дождаться окончания загрузки состояния и снять паузу, если гость стоял.
    private static func finishRestore(instance: OpaquePointer) async -> String? {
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

    /// Нативная установка тестового образа: пауза Docker (гость размонтирует
    /// диск образов) → пауза QEMU → сброс кэша диска образов → распаковка слоёв
    /// силами iPhone (lwext4) → снятие паузы → thaw.
    private static func installTestImage(
        instance: OpaquePointer,
        paths: SteadPaths,
        templates: GuestTemplates,
        log: EngineLog
    ) async -> String? {
        guard let archive = templates.testImageArchive else { return nil }
        let started = Date()
        log.info("образы", "установка тестового образа: останавливаю Docker в госте")
        guard GuestControl.send(command: "freeze", timeout: 180) == "ok" else {
            return "гость не подтвердил freeze"
        }
        guard stead_qemu_pause(instance) == 0 else {
            let reason = String(cString: stead_qemu_last_error())
            _ = GuestControl.send(command: "thaw", timeout: 240)
            return "пауза ВМ: \(reason)"
        }
        func rollback(_ reason: String) async -> String? {
            _ = stead_qemu_resume(instance)
            if GuestControl.send(command: "thaw", timeout: 240) != "ok" {
                log.error("образы", "thaw после ошибки не удался")
            }
            return reason
        }
        guard stead_qemu_flush_images_disk(instance) == 0 else {
            let reason = String(cString: stead_qemu_last_error())
            return await rollback("сброс кэша диска образов: \(reason)")
        }
        do {
            _ = try TestImageInstaller.apply(
                imagesDisk: paths.imagesDisk,
                archive: archive,
                log: { log.info("образы", $0) }
            )
        } catch {
            return await rollback("распаковка в ext4: \(error)")
        }
        guard stead_qemu_resume(instance) == 0 else {
            let reason = String(cString: stead_qemu_last_error())
            _ = GuestControl.send(command: "thaw", timeout: 240)
            return "снятие паузы ВМ: \(reason)"
        }
        guard GuestControl.send(command: "thaw", timeout: 240) == "ok" else {
            return "гость не подтвердил thaw"
        }
        switch await waitForDocker(
            instance: instance,
            port: EngineStatus.defaultDockerPort,
            timeout: coldTimeout,
            log: log,
            console: paths.consoleLog
        ) {
        case .failed(let reason):
            return "Docker после thaw: \(reason)"
        case .ready:
            break
        }
        do {
            let oci = try OCIArchive.load(url: archive)
            let visible = DockerProbe.hasImage(port: EngineStatus.defaultDockerPort, reference: oci.reference)
            log.info("образы", visible ? "Docker видит образ \(oci.reference)" : "Docker пока не показывает \(oci.reference) в списке")
        } catch {
            log.warn("образы", "не проверил образ: \(error)")
        }
        let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
        log.info("образы", "установка завершена за \(seconds) с")
        return nil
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

    /// Снять золотой снапшот: пауза → состояние → диск данных → мета → снять паузу.
    static func saveGolden(
        instance: OpaquePointer,
        paths: SteadPaths,
        store: GoldenSnapshotStore,
        identity: String,
        log: EngineLog,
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
            guard paused else { return }
            await progress("снимаю паузу")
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

        await progress("переношу снапшот с меткой")
        let moveStart = Date()
        do {
            try? manager.removeItem(at: paths.goldenDir)
            try manager.moveItem(at: staging, to: paths.goldenDir)
            let meta = GoldenMeta(
                createdAt: Date(),
                guestIdentity: identity,
                vmstateBytes: GuestAssets.fileSize(paths.goldenVMState),
                dataBytes: GuestAssets.fileSize(paths.goldenDataStream)
            )
            try store.writeMeta(meta)
        } catch {
            return await fail(
                stage: "перенос с меткой",
                reason: "перенос: \(error)",
                stageSeconds: elapsed(since: moveStart)
            )
        }
        log.info("golden", "этап перенос с меткой: \(elapsed(since: moveStart)) с, vmstate.bin \(megabytes(paths.goldenVMState)) МБ, data.img.zlib \(megabytes(paths.goldenDataStream)) МБ")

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

    let paths: SteadPaths
    private let templates: GuestTemplates?
    private let assets: GuestAssets
    private let store: GoldenSnapshotStore
    private let log: EngineLog
    private let handle = EngineHandle()
    private var started = false
    private var monitorTask: Task<Void, Never>?
    private var restartAttempts = 0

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

    func resetGolden() {
        launch(reset: true)
    }

    func enterBackground() {
        guard let instance = handle.current else { return }
        let log = log
        Task.detached {
            if stead_qemu_pause(instance) == 0 {
                log.info("engine", "пауза (приложение в фоне)")
            }
        }
    }

    func enterForeground() {
        guard let instance = handle.current else { return }
        let log = log
        Task.detached {
            if stead_qemu_resume(instance) == 0 {
                log.info("engine", "работа продолжена")
            }
        }
    }

    private func launch(reset: Bool, automatic: Bool = false) {
        guard !busy else { return }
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
                guard !self.busy, self.status.phase == .ready else { continue }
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
