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
            if let instance = handle.current {
                _ = stead_qemu_stop(instance)
                handle.set(nil)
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

        let startedAt = Date()
        guard let instance = stead_qemu_start(
            paths.kernel.path,
            paths.initramfs.path,
            paths.guestDisk.path,
            paths.dataDisk.path,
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

        let elapsed = Date().timeIntervalSince(startedAt)
        let seconds = String(format: "%.1f", elapsed)

        if !golden {
            status.phase = .savingGolden
            status.detail = "Docker ответил за \(seconds) с, снимаю снапшот"
            await report(status)
            if let saveError = saveGolden(instance: instance, paths: paths, store: store, identity: identity, log: log) {
                log.warn("golden", "золотой снапшот не сохранён: \(saveError)")
            } else {
                log.info("golden", "золотой снапшот сохранён")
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
        var resumed = false
        while Date() < deadline {
            if stead_qemu_is_alive(instance) == 0 {
                return "движок завершился при восстановлении"
            }
            let state = guestStatus(instance)
            if state == "paused" {
                if stead_qemu_resume(instance) != 0 {
                    return "не снялась пауза: \(String(cString: stead_qemu_last_error()))"
                }
                resumed = true
            }
            if !state.isEmpty && state != "inmigrate" && state != "paused" {
                return nil
            }
            if resumed && state == "paused" {
                return "гость не вышел из паузы"
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return "восстановление не завершилось за 60 с"
    }

    static func guestStatus(_ instance: OpaquePointer) -> String {
        var buffer = [CChar](repeating: 0, count: 32)
        let code = stead_qemu_guest_status(instance, &buffer, buffer.count)
        guard code == 0 else { return "" }
        return String(cString: buffer)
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

    /// Снять золотой снапшот: пауза → состояние → диск данных → мета → снять паузу.
    static func saveGolden(
        instance: OpaquePointer,
        paths: SteadPaths,
        store: GoldenSnapshotStore,
        identity: String,
        log: EngineLog
    ) -> String? {
        let manager = FileManager.default
        let staging = paths.snapshotsDir.appendingPathComponent("golden.tmp", isDirectory: true)
        try? manager.removeItem(at: staging)
        do {
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            return "каталог: \(error)"
        }

        let vmstate = staging.appendingPathComponent("vmstate.bin")
        let dataStream = staging.appendingPathComponent("data.img.zlib")
        let dataMap = staging.appendingPathComponent("data.img.map.json")

        let paused = stead_qemu_pause(instance) == 0
        if !paused {
            log.warn("golden", "не удалось поставить гостя на паузу: \(String(cString: stead_qemu_last_error()))")
        }

        var saveError: String?
        if stead_qemu_save_state(instance, vmstate.path) != 0 {
            saveError = "состояние: \(String(cString: stead_qemu_last_error()))"
        } else {
            do {
                _ = try SparseImage.pack(image: paths.dataDisk, stream: dataStream, map: dataMap)
            } catch {
                saveError = "диск данных: \(error)"
            }
        }

        if paused {
            _ = stead_qemu_resume(instance)
        }
        if let saveError {
            try? manager.removeItem(at: staging)
            return saveError
        }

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
            try? manager.removeItem(at: staging)
            return "перенос: \(error)"
        }
        return nil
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

    private func launch(reset: Bool) {
        guard !busy else { return }
        guard let templates else {
            status.fail("в сборке нет гостевых файлов")
            return
        }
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
