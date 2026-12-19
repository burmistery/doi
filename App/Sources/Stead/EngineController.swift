import Foundation
import Darwin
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

    func debug(_ category: String, _ message: String) {
        session?.debug(category, message)
        changed()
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
    private var console: ConsoleTailer?
    private var qemuLog: ConsoleTailer?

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

    /// Читатель консоли гостя живёт, пока живёт ВМ: логи изнутри гостя
    /// продолжают идти в сессию и после готовности Docker.
    func setConsole(_ newConsole: ConsoleTailer?) {
        lock.lock()
        let old = console
        console = newConsole
        lock.unlock()
        old?.stop()
    }

    /// Читатель `qemu.log`: ошибки QEMU (в том числе перед `exit()`) должны
    /// попадать в журнал сеанса, а не оставаться в файле на диске.
    func setQEMULog(_ tailer: ConsoleTailer?) {
        lock.lock()
        let old = qemuLog
        qemuLog = tailer
        lock.unlock()
        old?.stop()
    }

    func stopConsole() {
        setConsole(nil)
        setQEMULog(nil)
    }
}

struct EngineRunResult: Sendable {
    var status: EngineStatus
    var readySeconds: Double?
}

/// Токен отмены скачивания образа: потокобезопасно отделяет результат старой
/// задачи от нового запуска и не даёт отменённой загрузке трогать UI.
final class ImageDownloadToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

enum EngineRunner {
    /// 1536 МБ, а не 2048: на iPhone 16 Pro при 2048 МБ + контейнере с /dev/shm 1 ГБ
    /// приложение убил jetsam (лимит на процесс ≈ 3,3 ГБ, включая TCI-буферы QEMU).
    /// Производительность Doom упирается в интерпретатор TCI, а не в RAM.
    static let memoryMB = SteadConfig.VM.memoryMB
    static let cpuCount = SteadConfig.VM.cpus
    static let coldTimeout: TimeInterval = SteadConfig.VM.coldTimeout
    static let restoreTimeout: TimeInterval = SteadConfig.VM.restoreTimeout

    /// Шум UIKit в qemu.log: не предупреждение и не строка журнала.
    nonisolated static func qemuLogLineIsNoise(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.contains("_uinavigationparallaxtransition")
            || lower.contains("interruptibleanimatorfortransition")
    }

    /// QEMUKit пишет в qemu.log и штатные вехи запуска/остановки движка, и
    /// ошибки. Вехи не должны выглядеть предупреждениями в журнале сеанса.
    nonisolated static func qemuLogLineIsWarning(_ line: String) -> Bool {
        if qemuLogLineIsNoise(line) { return false }
        let lower = line.lowercased()
        if lower.contains("движок qemu инициализирован") || lower.contains("главный цикл qemu завершён") {
            return false
        }
        return true
    }

    static func run(
        paths: SteadPaths,
        assets: GuestAssets,
        store: GoldenSnapshotStore,
        templates: GuestTemplates,
        layout: ImageLayout,
        handle: EngineHandle,
        log: EngineLog,
        clock: ActiveTimeClock,
        monitorSocketPath: String?,
        plan: ResourcePlan,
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

        let identity = assets.guestIdentity(templates: templates)

        // Второй `qemu_init` в том же процессе QEMU не переживает (на iOS
        // образ библиотеки из памяти не выгружается), поэтому не запускаем
        // новый движок поверх живого/завершившегося в этом процессе.
        if let previous = handle.current {
            let alive = QEMU.isAlive(previous)
            handle.set(nil)
            handle.stopConsole()
            if alive {
                return await failed("движок QEMU ещё работает — выключите и включите ВМ")
            }
            _ = QEMU.stop(previous)
            return await failed("движок QEMU завершился в этом процессе — перезапустите приложение")
        }

        // Все изменения образов — только силами iPhone прямо в images.img,
        // пока ВМ выключена. Гость не запускается ради подготовки. На первом
        // запуске (без golden) images.img не трогаем: его цель — только снять
        // ранний golden, а образы готовятся при включении ВМ.
        let golden = store.isUsable(guestIdentity: identity, memoryMB: plan.memoryMB, cpus: plan.cpus)
        if golden {
            status.phase = .preparing
            status.detail = "готовлю образы на диске iPhone"
            await report(status)
            log.info("образы", "готовлю containerd на images.img (ВМ выключена, гость не запускается)")
            log.debug("memory", "память до подготовки образов: \(EngineController.footprintMB()) МБ")
            let syncStart = Date()
            let pendingRemovals = (try? LocalStore(root: paths.storeDir).pendingDeletes())?.imageReferences ?? []
            do {
                let report = try ContainerdStore.sync(
                    imagesDisk: paths.imagesDisk,
                    layout: layout,
                    removing: pendingRemovals,
                    log: { message in log.info("образы", message) }
                )
                log.info(
                    "образы",
                    "containerd на диске iPhone готов: образов \(report.images), новых слоёв \(report.addedLayers), удалено образов \(report.removedImages.count)"
                )
                log.debug("memory", "память после подготовки образов: \(EngineController.footprintMB()) МБ (за \(elapsed(since: syncStart)) с)")
            } catch {
                return await failed("подготовка образов на images.img: \(error)")
            }

            status.phase = .restoring
            status.detail = "восстанавливаю золотой снапшот"
            await report(status)
            log.info("golden", "золотой снапшот на месте — восстанавливаю раннее состояние ВМ (диски остаются рабочими)")
        } else {
            // Первый запуск: только холодная загрузка до раннего шлагбаума и
            // съёмка golden. Рабочие диски не монтируются, образы на images.img
            // не трогаем, containerd и контейнеры не запускаются — гость не
            // получает `go`. Подготовка образов и Docker будут при включении ВМ.
            log.info("golden", "золотого снапшота нет — холодная загрузка; снимаю ранний снапшот до монтирования дисков, без запуска Docker и контейнеров")
        }
        if golden {
            QEMU.restore(fromStateFile: paths.goldenVMState.path)
        } else {
            QEMU.clearRestore()
        }

        // Рабочий qcow2-диск состояния: для восстановления в том же процессе
        // это копия golden (clonefile на APFS), для холодной загрузки — пустой
        // qcow2, куда QMP snapshot-save положит ранний снимок.
        do {
            try StateDisk.prepare(
                work: paths.stateWork,
                golden: golden ? paths.goldenState : nil
            )
        } catch {
            return await failed("\(error)")
        }

        QEMU.setLibraryDirectory(Bundle.main.bundlePath)
        guard QEMU.isAvailable else {
            return await failed("движок QEMU недоступен на этом устройстве")
        }

        if !golden && store.filesPresent {
            log.info("golden", "золотой снапшот не подходит (другой образ или старая версия) — холодная загрузка, ранний снапшот будет снят заново")
        }

        // Консоль гостя читаем всё время, пока живёт ВМ: логи изнутри гостя
        // не обрываются после готовности Docker.
        try? FileManager.default.removeItem(at: paths.consoleLog)
        let console = ConsoleTailer(
            url: paths.consoleLog,
            onLine: { line in log.info("linux", line) },
            onError: { reason in log.warn("linux", reason) }
        )
        console.start()
        handle.setConsole(console)

        let qemuLog = ConsoleTailer(
            url: paths.qemuLog,
            pollInterval: 0.25,
            onLine: { line in
                if EngineRunner.qemuLogLineIsNoise(line) { return }
                if EngineRunner.qemuLogLineIsWarning(line) {
                    log.warn("qemu", line)
                } else {
                    log.info("qemu", line)
                }
            },
            onError: { reason in log.warn("qemu", "чтение qemu.log: \(reason)") }
        )
        qemuLog.start()
        handle.setQEMULog(qemuLog)

        let startedAt = Date()
        if let qmpSocket = monitorSocketPath {
            log.info("engine", "QMP: Unix-сокет в tmp (\(qmpSocket.utf8.count) байт) — переживает паузу приложения")
        } else {
            log.warn("engine", "QMP: путь сокета не влезает в sun_path — остаётся TCP loopback")
        }
        guard let instance = QEMU.start(
            QEMU.Configuration(
                kernel: paths.kernel.path,
                initramfs: paths.initramfs.path,
                disk: paths.guestDisk.path,
                dataDisk: paths.dataDisk.path,
                imagesDisk: paths.imagesDisk.path,
                stateDisk: paths.stateWork.path,
                stateNode: SteadConfig.VM.stateNode,
                consolePath: paths.consoleLog.path,
                memoryMB: plan.memoryMB,
                cpus: plan.cpus,
                servicePort: Int(EngineStatus.defaultDockerPort),
                controlPort: Int(SteadConfig.Ports.hostControl),
                monitorPort: Int(SteadConfig.Ports.hostMonitor),
                guestServicePort: Int(SteadConfig.Ports.guestDocker),
                guestControlPort: Int(SteadConfig.Ports.guestControl),
                tbSizeMB: SteadConfig.VM.tbSizeMB,
                monitorSocketPath: monitorSocketPath
            )
        ) else {
            let reason = QEMU.lastError
            handle.setConsole(nil)
            return await failed("QEMU не стартовал: \(reason)")
        }
        handle.set(instance)
        log.info("engine", golden ? "движок запущен из снапшота" : "движок запущен холодно")

        status.phase = golden ? .restoring : .booting
        status.detail = golden ? "продолжаю с сохранённого состояния" : "загружаю гостя"
        await report(status)

        if golden {
            if let restoreError = await finishRestore(instance: instance, clock: clock) {
                return await failed(restoreError)
            }
        }

        // Ранний шлагбаум гостя: сервис `stead-control` до монтирования
        // рабочих дисков и запуска Docker. На холодной загрузке здесь снимаем
        // золотой снапшот (только память QEMU, диски в него не входят).
        status.detail = golden ? "ждю раннюю точку загрузки" : "загружаю гостя до раннего шлагбаума"
        await report(status)
        switch await waitForEarlyHandoff(
            instance: instance,
            timeout: coldTimeout,
            log: log,
            console: paths.consoleLog,
            clock: clock
        ) {
        case .failed(let reason):
            return await failed(reason)
        case .ready:
            break
        }

        if !golden {
            status.phase = .savingGolden
            status.detail = "снимаю ранний золотой снапшот"
            await report(status)
            let base = EngineStatus(
                phase: .savingGolden,
                detail: "",
                dockerPort: status.dockerPort
            )
            if let error = await captureEarlyGolden(
                instance: instance,
                paths: paths,
                store: store,
                identity: identity,
                log: log,
                plan: plan,
                progress: { stage in
                    var next = base
                    next.detail = "снимаю золотой снапшот: \(stage)"
                    await report(next)
                }
            ) {
                return await failed(error)
            }
        }

        if !golden {
            // Первый запуск: golden уже снят на раннем шлагбауме. Гостю НЕ
            // шлём `go` — рабочие диски не монтируются, containerd, Docker и
            // контейнеры не запускаются. Просто замораживаем ВМ на паузе до
            // нажатия «Включить ВМ» (там будет и подготовка образов).
            let elapsed = clock.activeElapsed(since: startedAt)
            let seconds = String(format: "%.1f", elapsed)
            log.info("engine", "первый запуск завершён за \(seconds) с; выключаю ВМ до нажатия «Включить ВМ»")
            if let error = await freezeEarlyGuest(instance: instance, log: log) {
                return await failed(error)
            }
            status.phase = .idle
            status.source = nil
            status.detail = "золотой снапшот готов; ВМ выключена — нажмите «Включить ВМ»"
            await report(status)
            log.info("engine", "золотой снапшот снят, ВМ выключена; диски не монтировались, контейнеры не запускались")
            return EngineRunResult(status: status, readySeconds: elapsed)
        }

        log.info("engine", "отправляю гостю go: продолжаю загрузку дисков и Docker")
        if let goError = await sendGo(instance: instance, log: log, clock: clock) {
            return await failed(goError)
        }

        status.phase = .waitingDocker
        status.detail = "жду ответа Docker API"
        await report(status)

        switch await waitForDocker(
            instance: instance,
            port: EngineStatus.defaultDockerPort,
            timeout: restoreTimeout,
            log: log,
            console: paths.consoleLog,
            clock: clock
        ) {
        case .failed(let reason):
            return await failed(reason)
        case .ready:
            break
        }

        let elapsed = clock.activeElapsed(since: startedAt)
        let seconds = String(format: "%.1f", elapsed)

        status.markReady(.golden)
        status.detail = "готово за \(seconds) с"
        log.info("engine", "Docker готов за \(seconds) с (снапшот)")
        await report(status)
        return EngineRunResult(status: status, readySeconds: elapsed)
    }

    /// Дождаться раннего шлагбаума гостя (`stead-control` на TCP 2376).
    private static func waitForEarlyHandoff(
        instance: OpaquePointer,
        timeout: TimeInterval,
        log: EngineLog,
        console: URL,
        clock: ActiveTimeClock
    ) async -> WaitOutcome {
        let started = Date()
        var nextReport: TimeInterval = 5
        while clock.activeElapsed(since: started) < timeout {
            if !QEMU.isAlive(instance) {
                let tail = consoleTail(console)
                if !tail.isEmpty { log.error("console", "хвост консоли: \(tail)") }
                return .failed("движок завершился, не дождавшись раннего шлагбаума гостя")
            }
            if GuestControl.send(command: "ping", timeout: 2) == "ready" {
                return .ready
            }
            let elapsed = clock.activeElapsed(since: started)
            if elapsed >= nextReport {
                log.info("engine", "жду ранний шлагбаум гостя: \(Int(elapsed)) с, гость: \(guestStatus(instance))")
                nextReport += 5
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        let tail = consoleTail(console)
        if !tail.isEmpty { log.error("console", "хвост консоли: \(tail)") }
        return .failed("гость не дошёл до раннего шлагбаума за \(Int(timeout)) с")
    }

    /// Отправить `go` раннему шлагбауму с повторами.
    private static func sendGo(instance: OpaquePointer, log: EngineLog, clock: ActiveTimeClock) async -> String? {
        let started = Date()
        while clock.activeElapsed(since: started) < 45 {
            if !QEMU.isAlive(instance) { return "движок завершился до send go" }
            if GuestControl.send(command: "go", timeout: 5) == "ok" {
                log.info("engine", "гость получил go")
                return nil
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return "гость не подтвердил команду go"
    }

    /// Снять ранний золотой снапшот: только состояние QEMU (память/CPU), без
    /// рабочих дисков. До монтирования data.img и images.img гость ещё не
    /// трогал их, поэтому снапшот не зависит от их содержимого.
    static func captureEarlyGolden(
        instance: OpaquePointer,
        paths: SteadPaths,
        store: GoldenSnapshotStore,
        identity: String,
        log: EngineLog,
        plan: ResourcePlan,
        progress: @escaping @Sendable (String) async -> Void
    ) async -> String? {
        let totalStart = Date()
        let manager = FileManager.default
        let staging = paths.snapshotsDir.appendingPathComponent("golden.tmp", isDirectory: true)
        try? manager.removeItem(at: staging)
        do {
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            return "каталог снапшота: \(error)"
        }
        let vmstate = staging.appendingPathComponent("vmstate.bin")

        await progress("ставлю гостя на паузу")
        let pauseStart = Date()
        log.debug("qmp", "pause (съёмка golden)")
        guard QEMU.pause(instance) == 0 else {
            try? manager.removeItem(at: staging)
            return "пауза: \(QEMU.lastError)"
        }
        log.info("golden", "этап пауза: \(elapsed(since: pauseStart)) с")

        // Копию того же раннего состояния пишем во внутренний снимок qcow2
        // ДО `migrate` в файл: после завершения migrate блок-слой QEMU уже не
        // принимает snapshot-save. Рабочие raw-диски в снимок не входят.
        await progress("сохраняю снимок QEMU в qcow2")
        let snapshotStart = Date()
        log.debug("qmp", "snapshot-save tag=golden")
        if QEMU.snapshotSave(instance, tag: "golden") != 0 {
            let reason = QEMU.lastError
            _ = QEMU.resume(instance)
            try? manager.removeItem(at: staging)
            return "снимок QEMU: \(reason)"
        }
        let stateFile = staging.appendingPathComponent("state.qcow2")
        do {
            try StateDisk.copy(from: paths.stateWork, to: stateFile)
        } catch {
            _ = QEMU.resume(instance)
            try? manager.removeItem(at: staging)
            return "\(error)"
        }
        guard StateDisk.hasValidHeader(stateFile) else {
            _ = QEMU.resume(instance)
            try? manager.removeItem(at: staging)
            return "qcow2-снимок QEMU повреждён"
        }
        log.info(
            "golden",
            "этап снимок состояния в qcow2: \(elapsed(since: snapshotStart)) с, state.qcow2 \(megabytes(stateFile)) МБ"
        )

        await progress("сохраняю состояние QEMU")
        let stateStart = Date()
        log.debug("qmp", "migrate to file vmstate.bin")
        if QEMU.saveState(instance, to: vmstate.path) != 0 {
            let reason = QEMU.lastError
            _ = QEMU.resume(instance)
            try? manager.removeItem(at: staging)
            return "состояние: \(reason)"
        }
        log.info("golden", "этап сохранение состояния: \(elapsed(since: stateStart)) с, vmstate.bin \(megabytes(vmstate)) МБ")

        let vmstateBytes = GuestAssets.fileSize(vmstate)
        guard vmstateBytes > 0, GoldenSnapshotStore.stateFileHasMagic(vmstate) else {
            _ = QEMU.resume(instance)
            try? manager.removeItem(at: staging)
            return "файл состояния QEMU не похож на QEVM"
        }
        let meta = GoldenMeta(
            createdAt: Date(),
            guestIdentity: identity,
            vmstateBytes: vmstateBytes,
            memoryMB: plan.memoryMB,
            cpus: plan.cpus
        )
        do {
            try store.writeMeta(meta, to: staging)
            let previous = paths.snapshotsDir.appendingPathComponent("golden.prev", isDirectory: true)
            try? manager.removeItem(at: previous)
            if manager.fileExists(atPath: paths.goldenDir.path) {
                try manager.moveItem(at: paths.goldenDir, to: previous)
            }
            do {
                try manager.moveItem(at: staging, to: paths.goldenDir)
                try? manager.removeItem(at: previous)
            } catch {
                try? manager.removeItem(at: paths.goldenDir)
                if manager.fileExists(atPath: previous.path) {
                    try? manager.moveItem(at: previous, to: paths.goldenDir)
                }
                throw error
            }
        } catch {
            _ = QEMU.resume(instance)
            try? manager.removeItem(at: staging)
            return "запись снапшота: \(error)"
        }

        await progress("снимаю паузу")
        log.debug("qmp", "cont после съёмки golden")
        guard QEMU.resume(instance) == 0 else {
            return "возобновление: \(QEMU.lastError)"
        }
        log.info("golden", "золотой снапшот снят за \(elapsed(since: totalStart)) с (только состояние ВМ)")
        return nil
    }

    /// Заморозить ВМ на раннем шлагбауме после съёмки golden на первом запуске.
    /// Гость не получал `go`: рабочие диски не смонтированы, containerd и
    /// контейнеры не запущены, поэтому `quiesce` не нужен — достаточно паузы
    /// QEMU и сброса кэша корневого диска.
    static func freezeEarlyGuest(instance: OpaquePointer, log: EngineLog) async -> String? {
        let started = Date()
        log.debug("qmp", "pause, flushDisk root (ранний шлагбаум)")
        guard QEMU.pause(instance) == 0 else {
            return "не удалось поставить ВМ на паузу: \(QEMU.lastError)"
        }
        _ = QEMU.flushDisk(instance, id: "root")
        log.info("engine", "ВМ выключена за \(elapsed(since: started)) с (ранний шлагбаум, диски не монтировались)")
        return nil
    }

    /// Штатно выключить гостя: остановить контейнеры, синхронизировать диски,
    /// поставить машину на паузу и сбросить кэши. Процесс QEMU не
    /// завершается: второй `qemu_init` в том же процессе на iOS невозможен,
    /// поэтому включение поднимает ранний golden в уже работающем движке через
    /// `snapshot-load` (`resumeSuspended`), а не создаёт новый QEMU.
    static func suspendGuest(instance: OpaquePointer, log: EngineLog) async -> String? {
        let started = Date()
        let reply = GuestControl.send(command: "quiesce", timeout: 120)
        log.info("engine", "выключение гостя: quiesce ответ \(reply ?? "нет")")
        log.debug("qmp", "pause, flushDisk root/data/images")
        guard QEMU.pause(instance) == 0 else {
            return "не удалось поставить ВМ на паузу: \(QEMU.lastError)"
        }
        _ = QEMU.flushDisk(instance, id: "root")
        _ = QEMU.flushDataDisk(instance)
        _ = QEMU.flushImagesDisk(instance)
        log.info("engine", "ВМ выключена за \(elapsed(since: started)) с (гость остановлен, движок на паузе)")
        return nil
    }

    /// Включить ВМ в текущем процессе: подготовить образы на iPhone (гость
    /// стоит на паузе), вернуть состояние ВМ к раннему golden через
    /// `snapshot-load` в qcow2-диске состояния и снова довести Docker до
    /// готовности. Рабочие raw-диски при этом не откатываются.
    static func resumeSuspended(
        instance: OpaquePointer,
        paths: SteadPaths,
        layout: ImageLayout,
        log: EngineLog,
        clock: ActiveTimeClock,
        report: @escaping @Sendable (EngineStatus) async -> Void
    ) async -> EngineRunResult {
        let startedAt = Date()
        var status = EngineStatus(phase: .preparing, detail: "готовлю образы на диске iPhone")
        await report(status)

        func failed(_ reason: String) async -> EngineRunResult {
            status.fail(reason)
            log.error("engine", "отказ: \(reason)")
            await report(status)
            return EngineRunResult(status: status, readySeconds: nil)
        }

        guard QEMU.isAlive(instance) else {
            return await failed("движок QEMU завершился — перезапустите приложение")
        }
        // Сначала гарантированно останавливаем гостя (если он ещё работал
        // после неудачного включения), и только потом правим images.img:
        // гость не должен исполняться во время подготовки образов.
        log.debug("qmp", "pause перед восстановлением golden")
        guard QEMU.pause(instance) == 0 else {
            return await failed("пауза перед восстановлением: \(QEMU.lastError)")
        }

        log.info("образы", "готовлю containerd на images.img (ВМ выключена, гость не запускается)")
        log.debug("memory", "память до подготовки образов (движок на паузе): \(EngineController.footprintMB()) МБ")
        let syncStart = Date()
        let pendingRemovals = (try? LocalStore(root: paths.storeDir).pendingDeletes())?.imageReferences ?? []
        do {
            let report = try ContainerdStore.sync(
                imagesDisk: paths.imagesDisk,
                layout: layout,
                removing: pendingRemovals,
                log: { message in log.info("образы", message) }
            )
            log.info(
                "образы",
                "containerd на диске iPhone готов: образов \(report.images), новых слоёв \(report.addedLayers), удалено образов \(report.removedImages.count)"
            )
            log.debug("memory", "память после подготовки образов (движок на паузе): \(EngineController.footprintMB()) МБ (за \(elapsed(since: syncStart)) с)")
        } catch {
            return await failed("подготовка образов на images.img: \(error)")
        }

        log.info("golden", "золотой снапшот на месте — восстанавливаю раннее состояние ВМ в текущем движке")
        status.phase = .restoring
        status.detail = "восстанавливаю золотой снапшот"
        await report(status)

        log.debug("qmp", "snapshot-load tag=golden")
        if QEMU.snapshotLoad(instance, tag: "golden") != 0 {
            return await failed("восстановление golden в QEMU: \(QEMU.lastError)")
        }

        if let restoreError = await finishRestore(instance: instance, clock: clock) {
            return await failed(restoreError)
        }

        status.detail = "ждю раннюю точку загрузки"
        await report(status)
        switch await waitForEarlyHandoff(
            instance: instance,
            timeout: restoreTimeout,
            log: log,
            console: paths.consoleLog,
            clock: clock
        ) {
        case .failed(let reason):
            return await failed(reason)
        case .ready:
            break
        }

        log.info("engine", "отправляю гостю go: продолжаю загрузку дисков и Docker")
        if let goError = await sendGo(instance: instance, log: log, clock: clock) {
            return await failed(goError)
        }

        status.phase = .waitingDocker
        status.detail = "жду ответа Docker API"
        await report(status)

        switch await waitForDocker(
            instance: instance,
            port: EngineStatus.defaultDockerPort,
            timeout: restoreTimeout,
            log: log,
            console: paths.consoleLog,
            clock: clock
        ) {
        case .failed(let reason):
            return await failed(reason)
        case .ready:
            break
        }

        let elapsed = clock.activeElapsed(since: startedAt)
        let seconds = String(format: "%.1f", elapsed)
        status.markReady(.golden)
        status.detail = "готово за \(seconds) с"
        log.info("engine", "Docker готов за \(seconds) с (снапшот)")
        await report(status)
        return EngineRunResult(status: status, readySeconds: elapsed)
    }

    /// Дождаться окончания загрузки состояния и снять паузу, если гость стоял.
    private static func finishRestore(instance: OpaquePointer, clock: ActiveTimeClock) async -> String? {
        let started = Date()
        var resumeAttempted = false
        while clock.activeElapsed(since: started) < 60 {
            if !QEMU.isAlive(instance) {
                return "движок завершился при восстановлении"
            }
            let state = guestStatus(instance)
            switch RestoreResume.next(state: state, resumeAttempted: resumeAttempted) {
            case .pending:
                break
            case .resume:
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
        console: URL,
        clock: ActiveTimeClock
    ) async -> WaitOutcome {
        let started = Date()
        var nextReport: TimeInterval = 5
        while clock.activeElapsed(since: started) < timeout {
            if !QEMU.isAlive(instance) {
                let tail = consoleTail(console)
                if !tail.isEmpty { log.error("console", "хвост консоли: \(tail)") }
                return .failed("движок завершился, не дождавшись Docker")
            }
            if DockerProbe.ping(port: port, timeout: 1.0) {
                return .ready
            }
            let elapsed = clock.activeElapsed(since: started)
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

struct ContainerStartError: Error, CustomStringConvertible, Sendable {
    var description: String

    init(description: String) {
        self.description = description
    }
}

/// Ошибка скачивания, которую лечит вход в реестр: что показать рядом с
/// отказом и куда вести по кнопке «Войти в Docker Hub» / «Войти в реестр».
struct RegistrySignInPrompt: Identifiable, Equatable, Sendable {
    var id: String { registry }
    /// Канонический хост реестра (`registry-1.docker.io`, `ghcr.io`, …).
    var registry: String
    /// Адрес для формы входа: Docker Hub — `docker.io`, прочие — как есть.
    var displayHost: String
    /// Подпись кнопки: «Войти в Docker Hub» или «Войти в реестр».
    var title: String
    /// Текст ошибки для плашки.
    var message: String
    var isDockerHub: Bool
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
    /// Отметка «был на первой версии»: по ней s-appicon показывает подарочную
    /// иконку SteadFirst. Ставится один раз при первом запуске в окне v1 и
    /// хранится локально и в iCloud key-value (ключ FirstVersionBadge.iCloudKey).
    @Published var hasFirstVersion = false
    private var firstVersionObserver: NSObjectProtocol?

    /// Живой ответ `docker image list` (Docker API `/images/json`).
    @Published var dockerImages: [DockerImage] = []
    @Published var dockerImagesKnown = false
    @Published var dockerContainers: [DockerContainer] = []
    @Published var dockerContainersKnown = false
    /// Образы, скачанные на iPhone в OCI-хранилище (доступны без Docker).
    @Published var localImages: [StoredImage] = []
    /// Контейнеры, созданные в приложении (доступны без Docker).
    @Published var localContainers: [LocalContainer] = []
    /// Идёт импорт/создание отложенных контейнеров в Docker.
    @Published var dockerSyncing = false
    /// Операция с Docker API: скачивание образа, создание/удаление контейнера.
    @Published var operationBusy = false
    /// Контейнеры, которые сейчас запускаются: у каждого свой оранжевый
    /// индикатор, запуск одного не блокирует запуск другого.
    @Published var startingContainerIDs: Set<String> = []
    @Published var operationStage = ""
    @Published var operationError: String?
    /// Ошибка скачивания образа, которую можно исправить входом в реестр.
    /// UI показывает по этому признаку плашку с кнопкой `title`.
    @Published var registrySignIn: RegistrySignInPrompt?
    /// Сохранённые входы в реестры (без токенов, только маска) для экрана
    /// «Реестры»: Docker Hub первым, остальные по алфавиту.
    @Published var registryAccounts: [RegistryAccount] = []
    @Published var pullProgress: DockerPullProgress?
    @Published var containerLogsVisible = false
    @Published var containerLogsTitle = ""
    @Published var containerLogsText = ""
    @Published var containerLogsLoading = false
    @Published var containerLogsError: String?
    /// Тома на `data.img` (`GET /volumes`): размер, число ссылок, метки.
    @Published var volumes: [DockerVolume] = []
    @Published var volumesKnown = false
    @Published var volumesLoading = false
    @Published var volumesError: String?
    /// Группы контейнеров (сети Docker): одна сеть на группу, изоляция между
    /// группами, резолв имён внутри группы.
    @Published var containerGroups: [LocalGroup] = []
    @Published var groupsKnown = false
    @Published var groupsError: String?
    /// Терминал контейнера (exec): вывод, ввод, размер TTY.
    @Published var terminalActive = false
    @Published var terminalRunning = false
    @Published var terminalContainerName = ""
    @Published var terminalOutput = ""
    @Published var terminalError: String?
    @Published var terminalExitCode: Int?
    private var terminalSession: DockerExecTerminal?
    private var terminalOutputTask: Task<Void, Never>?
    /// Сборка образа по Dockerfile в гостевом Docker.
    @Published var imageBuildActive = false
    @Published var imageBuildLog = ""
    @Published var imageBuildError: String?
    @Published var imageBuildResultID: String?
    /// Инспекция/теги/очистка/сохранение/загрузка образов.
    @Published var imageInspectDetails: [String: DockerImageInspect] = [:]
    @Published var imageInspectError: String?
    @Published var imageActionError: String?
    @Published var imageSaveProgress: Int64 = 0
    @Published var lastPrunedBytes: Int64 = 0
    @Published var lastPrunedImages: [String] = []
    /// Сводка движка и использование диска.
    @Published var systemInfo: DockerSystemInfo?
    @Published var systemInfoLoading = false
    @Published var systemInfoError: String?
    @Published var diskUsage: DockerDiskUsage?
    @Published var diskUsageLoading = false
    @Published var diskUsageError: String?
    /// Процессы контейнера (`top`) и результат ожидания остановки.
    @Published var containerProcesses: DockerContainerTop?
    @Published var containerProcessesError: String?
    @Published var lastContainerWaitCode: Int?
    @Published var lastCommittedImageID: String?
    /// Автоматически выбранные ресурсы ВМ (память, vCPU, swap в госте).
    @Published var plannedMemoryMB: Int = SteadConfig.VM.memoryMB
    @Published var plannedCPUs: Int = SteadConfig.VM.cpus
    @Published var swapMB: Int = SteadConfig.Guest.swapMB
    /// Диагностика: готовый zip-архив для сохранения/отправки.
    @Published var diagnosticsBundleURL: URL?
    @Published var diagnosticsError: String?
    @Published var diagnosticsBuilding = false
    /// Рецепт: ошибка импорта/экспорта (текст для экрана).
    @Published var recipeError: String?
    /// Диск данных: размер, операция расширения и сброса движка.
    @Published var dataDiskSizeBytes: Int64 = 0
    @Published var dataDiskResizeActive = false
    @Published var dataDiskResizeError: String?
    @Published var engineResetActive = false
    /// Каталог Docker Hub: динамические категории, кэш образов, поиск и описания.
    @Published var catalogCategories: [CatalogCategory] = []
    @Published var catalogCategoriesLoading = false
    @Published var catalogRepositories: [String: [CatalogRepository]] = [:]
    @Published var catalogLoading = false
    @Published var catalogOffline = false
    @Published var catalogError: String?
    @Published var catalogUpdatedAt: Date?
    @Published var catalogSearchResults: [CatalogRepository] = []
    @Published var catalogSearchLoading = false
    @Published var catalogSearchQuery = ""
    @Published var catalogSearchError: String?
    /// Постраничная загрузка Библиотеки: есть ли ещё страницы у категории/поиска,
    /// идёт ли догрузка и текст ошибки догрузки (уже показанный список остаётся).
    @Published var catalogHasMore: [String: Bool] = [:]
    @Published var catalogLoadingMore = false
    @Published var catalogMoreError: String?
    @Published var catalogSearchHasMore = false
    @Published var catalogSearchLoadingMore = false
    @Published var catalogSearchMoreError: String?
    @Published var catalogImageInfo: [String: CatalogImageInfo] = [:]
    @Published var catalogImageInfoLoading: Set<String> = []
    @Published var catalogImageInfoErrors: [String: String] = [:]
    private let catalogClient: DockerHubCatalogClient
    private var catalogSearchSequence = 0
    private var catalogSequences: [String: Int] = [:]
    private var catalogPages: [String: Int] = [:]
    private var catalogSearchPage = 1
    private var catalogImageInfoSequences: [String: Int] = [:]
    private var pullDebugPhase: PullProgress.Phase?
    private var pullDebugLayers = -1
    private var imageDownloadTask: Task<Void, Never>?
    private var imageDownloadToken: ImageDownloadToken?
    let resources: ResourcePlan

    let paths: SteadPaths
    private let templates: GuestTemplates?
    private let assets: GuestAssets
    private let store: GoldenSnapshotStore
    private let localStore: LocalStore
    private let log: EngineLog
    /// Ключи реестров в Keychain: единственное место, где лежит токен.
    private let registryCredentials = RegistryCredentialsKeychain()
    /// QMP через Unix-сокет в коротком временном каталоге контейнера; nil —
    /// fallback на TCP loopback (путь не влез в `sun_path`).
    private let monitorSocketPath: String?
    private let handle = EngineHandle()
    private let clock = ActiveTimeClock()
    /// Приложение уходило в фон при живом движке: таймауты ожидания замирают.
    private var backgroundSuspended = false
    private var foregroundRefreshTask: Task<Void, Never>?
    private var containerLogsTask: Task<Void, Never>?
    private var containerLogsTarget: String?
    private var started = false
    private var monitorTask: Task<Void, Never>?
    /// Порты, которые приложение уже пробросило с телефона в гостя через QEMU.
    private var forwardedPorts: Set<Int> = []
    /// Адрес привязки для каждого проброшенного порта: `0.0.0.0` (из локальной
    /// сети) или `127.0.0.1` (только с iPhone). Нужен, чтобы снять правило с
    /// тем же адресом, с которым оно добавлялось, и переоформить при смене
    /// `lanAccess` у контейнера.
    private var forwardedBindAddresses: [Int: String] = [:]
    /// Переключатель «Доступ из локальной сети» для контейнеров, созданных
    /// через Docker API или в группе (у них нет локальной записи): ключ
    /// `id:<dockerID>` или `name:<имя>` → включён ли LAN. По умолчанию
    /// выключен: проброс только на 127.0.0.1.
    private var lanAccessOverrides: [String: Bool] = [:]
    private static let lanAccessOverridesDefaultsKey = "stead.lanAccessOverrides"
    /// Последние подписи списков Docker: неизменившийся список не пишется в
    /// журнал повторно (опрос раз в 2 с иначе засыпал бы лог строками).
    private var lastLoggedImagesSignature: String?
    private var lastLoggedContainersSignature: String?
    private var warnedForwardPorts: Set<Int> = []
    /// Локальный id контейнера, который владелец попросил запустить при
    /// выключенной ВМ: запуск выполнится после готовности Docker и синхронизации.
    private var pendingStartContainerID: String?
    /// id строки UI, для которой стоит pending-запуск: нужно, чтобы снять
    /// `startingContainerIDs` при отмене/ошибке запуска.
    private var pendingStartRowID: String?
    /// Номер текущей попытки запуска строки. Отмена убирает его, и старая
    /// фоновая задача `performStartContainer` больше не может ни запустить
    /// контейнер, ни перезаписать состояние новой попытки.
    private var startAttemptIDs: [String: UUID] = [:]

    init() {
        let manager = FileManager.default
        let support = (try? manager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let root = support.appendingPathComponent(SteadConfig.App.supportDirectoryName, isDirectory: true)
        paths = SteadPaths(root: root)
        templates = GuestTemplates.inBundle(.main)

        var session = try? SessionLog(directory: paths.logsDir)
        if session == nil {
            let fallback = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent(SteadConfig.App.logsDirectoryName, isDirectory: true)
            session = try? SessionLog(directory: fallback)
        }
        let log = EngineLog(session: session)
        self.log = log
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("q.sock").path
        monitorSocketPath = temporary.utf8.count < 104 ? temporary : nil
        let assets = GuestAssets(paths: paths) { message in
            log.info("guest", message)
        }
        self.assets = assets
        store = GoldenSnapshotStore(paths: paths)
        localStore = LocalStore(root: paths.storeDir)
        let plan = ResourcePlanner.current()
        resources = plan
        plannedMemoryMB = plan.memoryMB
        plannedCPUs = plan.cpus
        swapMB = plan.swapMB
        catalogClient = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: paths.root))

        log.info("app", "\(SteadConfig.App.displayName) запущен")
        log.debug("engine", "ресурсы ВМ (авто): \(plan.memoryMB) МБ RAM, \(plan.cpus) vCPU, swap \(plan.swapMB) МБ (tb-size \(SteadConfig.VM.tbSizeMB) МБ)")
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
        loadLanAccessOverrides()
        refreshRegistryAccounts()
        refreshLog()
        markFirstVersionIfNeeded()
        // Если отметку поставили на другом устройстве того же Apple ID,
        // iCloud key-value пришлёт уведомление — обновим UI.
        firstVersionObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.pullFirstVersionFromCloud() }
        }
    }

    /// Ставит отметку «был на первой версии» при первом запуске сборки из
    /// App Store с версией 1.x и поднимает уже сохранённую отметку из
    /// локального хранилища или iCloud key-value. Тестовые сборки (без чека
    /// App Store / sandboxReceipt) отметку не ставят; повторный вызов
    /// безопасен, отметка никогда не снимается. UI может вызывать в `.task`.
    func markFirstVersionIfNeeded() {
        let defaults = UserDefaults.standard
        let cloud = NSUbiquitousKeyValueStore.default
        let localMark = defaults.bool(forKey: FirstVersionBadge.localDefaultsKey)
        let cloudMark = cloud.bool(forKey: FirstVersionBadge.iCloudKey)
        if localMark || cloudMark {
            if !localMark {
                defaults.set(true, forKey: FirstVersionBadge.localDefaultsKey)
            }
            if !cloudMark {
                cloud.set(true, forKey: FirstVersionBadge.iCloudKey)
                cloud.synchronize()
            }
            hasFirstVersion = true
            return
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let appStoreBuild = FirstVersionBadge.isAppStoreBuild(receiptURL: Self.appStoreReceiptURL())
        guard FirstVersionBadge.shouldMark(
            appStoreBuild: appStoreBuild,
            marketingVersion: version,
            alreadyMarked: false
        ) else {
            hasFirstVersion = false
            return
        }
        defaults.set(true, forKey: FirstVersionBadge.localDefaultsKey)
        cloud.set(true, forKey: FirstVersionBadge.iCloudKey)
        cloud.synchronize()
        hasFirstVersion = true
        log.info("app", "отметка первой версии поставлена: сборка App Store \(version), иконка SteadFirst доступна")
    }

    /// URL чека App Store. `Bundle.appStoreReceiptURL` в SDK iOS 18 помечен
    /// deprecated в пользу StoreKit 2, но сам чек по-прежнему отдаёт
    /// Foundation; берём его через ObjC-селектор, чтобы сборка оставалась без
    /// предупреждений. Селектора нет или значение не URL — nil (fail closed).
    private static func appStoreReceiptURL() -> URL? {
        let selector = Selector(("appStoreReceiptURL"))
        guard Bundle.main.responds(to: selector),
              let value = Bundle.main.perform(selector)?.takeUnretainedValue() else { return nil }
        if let url = value as? URL { return url }
        if let url = value as? NSURL { return url as URL }
        return nil
    }

    /// Отметка пришла из iCloud key-value с другого устройства того же Apple ID.
    private func pullFirstVersionFromCloud() {
        guard NSUbiquitousKeyValueStore.default.bool(forKey: FirstVersionBadge.iCloudKey) else { return }
        UserDefaults.standard.set(true, forKey: FirstVersionBadge.localDefaultsKey)
        if !hasFirstVersion {
            hasFirstVersion = true
            log.info("app", "отметка первой версии получена из iCloud key-value")
        }
    }

    /// Приложение открылось: ВМ сама не стартует — только по кнопке.
    /// Локальные образы и контейнеры уже на iPhone; состояние ВМ — выключена.
    func startOnAppear() {
        guard !started else { return }
        started = true
        let previousQEMU = LogTail.lastLines(at: paths.qemuLog, maxLines: 10)
        let previousWarnings = previousQEMU.filter {
            !EngineRunner.qemuLogLineIsNoise($0) && EngineRunner.qemuLogLineIsWarning($0)
        }
        if !previousWarnings.isEmpty {
            log.warn("qemu", "хвост qemu.log прошлого запуска (до аварийного выхода): " + previousWarnings.joined(separator: " | "))
        }
        try? FileManager.default.removeItem(at: paths.qemuLog)
        log.debug("memory", "память приложения при запуске: \(Self.footprintMB()) МБ")
        loadLocalState()
        refreshLog()
    }

    /// Подготовка золотого снапшота при входе: если под текущие шаблоны и
    /// ресурсы его нет — снимаем в фоне (холодная загрузка до раннего
    /// шлагбаума) и сразу выключаем ВМ. Docker при этом не запускается:
    /// индикатор ядра горит «занят», а после съёмки гаснет. Дальнейший запуск
    /// ядра — только по кнопке или при запуске контейнера.
    func prepareGoldenInBackgroundIfNeeded() {
        guard !busy, !operationBusy, status.phase == .idle else { return }
        guard let templates else { return }
        if let instance = handle.current, QEMU.isAlive(instance) { return }
        let identity = assets.guestIdentity(templates: templates)
        if store.isUsable(guestIdentity: identity, memoryMB: resources.memoryMB, cpus: resources.cpus) {
            return
        }
        log.info("golden", "золотого снапшота нет — снимаю в фоне, Docker не запускаю")
        launch()
    }

    /// Физическая память процесса (phys_footprint) в мегабайтах — то, что
    /// считает jetsam. Лог нужен, чтобы отличать нехватку памяти от ошибок
    /// QEMU/диска при разборе вылетов.
    nonisolated static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / (1024 * 1024))
    }

    /// iOS предупредил о нехватке памяти: пишем след в журнал, чтобы вылет
    /// через секунды после этого был объясним.
    func memoryWarning() {
        log.warn("memory", "iOS предупредил о нехватке памяти: память приложения \(Self.footprintMB()) МБ")
    }

    /// Docker-идентификатор контейнера; если контейнер ещё не создан в
    /// Docker, API наблюдаемости недоступно.
    private func observabilityContainerID(_ row: ContainerRow) throws -> String {
        guard let id = row.dockerID, !id.isEmpty else {
            throw DockerClientError.unexpectedStatus(
                code: 409,
                message: "Контейнер ещё не создан в Docker — включите ВМ"
            )
        }
        return id
    }

    /// Сеансы журнала контейнера: время начала/конца, длительность, код
    /// выхода, размер, активность. Для экрана журнала/селектора сеансов.
    func containerLogSessions(_ row: ContainerRow) async throws -> DockerLogSessionsResponse {
        try await dockerClient.containerLogSessions(id: observabilityContainerID(row))
    }

    /// Текст журнала: `session` — номер сеанса (nil = последний), `tail` —
    /// число последних строк (0 — пусто, при `all=true` — весь журнал),
    /// `offset` — байтовое смещение для инкрементальной догрузки.
    func containerLogText(
        _ row: ContainerRow,
        session: Int? = nil,
        tail: Int = 400,
        offset: Int? = nil,
        all: Bool = false
    ) async throws -> String {
        try await dockerClient.containerLogs(
            id: observabilityContainerID(row),
            tail: tail,
            session: session,
            offset: offset,
            tailAll: all
        )
    }

    /// Потоковый follow журнала (`follow=1`). Отмена задачи прекращает поток.
    func streamContainerLogs(
        _ row: ContainerRow,
        session: Int? = nil,
        tail: Int = 400,
        offset: Int? = nil,
        all: Bool = false,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws {
        try await dockerClient.streamContainerLogs(
            id: observabilityContainerID(row),
            tail: tail,
            session: session,
            offset: offset,
            tailAll: all,
            onChunk: onChunk
        )
    }

    /// Очистить журнал контейнера: `session == nil` — все сеансы (активный
    /// обнуляется), иначе указанный сеанс.
    func clearContainerLogs(_ row: ContainerRow, session: Int? = nil) async throws {
        try await dockerClient.clearContainerLogs(
            id: observabilityContainerID(row),
            session: session
        )
    }

    /// Очистить журналы всех контейнеров в госте; возвращает занятый объём.
    func clearAllContainerLogs() async throws -> DockerLogStorage {
        try await dockerClient.clearAllLogs()
    }

    /// Статистика контейнера: память, CPU, сеть, uptime, число процессов.
    func containerStats(_ row: ContainerRow) async throws -> DockerContainerStats {
        try await dockerClient.containerStats(id: observabilityContainerID(row))
    }

    /// Потоковая статистика (`stream=1`), замер примерно раз в секунду.
    func streamContainerStats(
        _ row: ContainerRow,
        onSample: @escaping @Sendable (DockerContainerStats) -> Void
    ) async throws {
        try await dockerClient.streamContainerStats(
            id: observabilityContainerID(row),
            onSample: onSample
        )
    }

    /// Последние события движка (журнал событий приложения).
    func recentEvents(limit: Int = 200) async throws -> [DockerEvent] {
        try await dockerClient.recentEvents(limit: limit)
    }

    /// Поток событий `/events`; без `since` — только новые.
    func streamEvents(
        since: Date? = nil,
        until: Date? = nil,
        filters: [String: [String]] = [:],
        onEvent: @escaping @Sendable (DockerEvent) -> Void
    ) async throws {
        try await dockerClient.streamEvents(
            since: since,
            until: until,
            filters: filters,
            onEvent: onEvent
        )
    }

    /// Занятый журналами объём и настройки автоочистки.
    func logStorage() async throws -> DockerLogStorage {
        try await dockerClient.logStorage()
    }

    /// Сменить срок хранения и общий лимит журналов (0 — без ограничения);
    /// агент сразу применяет очистку.
    func updateLogRetention(retentionDays: Int, maxTotalBytes: Int64) async throws -> DockerLogStorage {
        try await dockerClient.updateLogSettings(
            retentionDays: retentionDays,
            maxTotalBytes: maxTotalBytes
        )
    }

    /// Принудительная очистка по текущим настройкам.
    func pruneLogsNow() async throws -> DockerLogStorage {
        try await dockerClient.pruneLogs()
    }

    // MARK: - Тома и файлы томов

    /// Docker готов отвечать за тома (ВМ запущена и агент доступен).
    private var dockerVolumeReady: Bool {
        status.isReady && handle.current != nil
    }

    /// `data.img` можно читать и править с iPhone: ВМ выключена или остановлена
    /// на паузе после размонтирования дисков, а Docker ещё не готов.
    private var localVolumeDiskAvailable: Bool {
        if status.phase == .idle { return true }
        if let instance = handle.current, QEMU.isAlive(instance) { return false }
        return !status.isBusy
    }

    private func localVolumeRefCounts() -> [String: Int] {
        var counts: [String: Int] = [:]
        for container in localContainers {
            var seen: Set<String> = []
            for mount in container.mounts where !mount.volumeName.isEmpty {
                guard seen.insert(mount.volumeName).inserted else { continue }
                counts[mount.volumeName, default: 0] += 1
            }
        }
        return counts
    }

    private func withLocalVolumes<T>(_ body: (LocalVolumeStore) throws -> T) throws -> T {
        guard localVolumeDiskAvailable else {
            throw LocalVolumeError.unavailable(
                "ВМ запущена — управление томами доступно после её выключения или когда Docker готов"
            )
        }
        return try body(LocalVolumeStore(disk: paths.dataDisk))
    }

    private static func volumeErrorMessage(_ error: Error) -> String {
        if let error = error as? DockerClientError { return error.description }
        if let error = error as? LocalVolumeError { return error.description }
        return error.localizedDescription
    }

    /// Перечитать список томов (асинхронно, для `.task`/`.refreshable` экрана).
    func refreshVolumes() {
        Task { await loadVolumes() }
    }

    /// Загрузить список томов и обновить published-состояние. При выключенном
    /// Docker список читается прямо из `data.img` силами iPhone.
    func loadVolumes() async {
        guard !volumesLoading else { return }
        volumesLoading = true
        defer { volumesLoading = false }
        if dockerVolumeReady {
            do {
                volumes = try await dockerClient.listVolumes()
                volumesKnown = true
                volumesError = nil
            } catch {
                volumesError = Self.volumeErrorMessage(error)
                log.warn("тома", "список томов недоступен: \(volumesError ?? "")")
            }
            return
        }
        guard localVolumeDiskAvailable else {
            volumesError = "ВМ запускается — тома появятся после готовности Docker"
            return
        }
        do {
            volumes = try LocalVolumeStore(disk: paths.dataDisk)
                .listVolumes(refCounts: localVolumeRefCounts())
            volumesKnown = true
            volumesError = nil
        } catch {
            volumesError = Self.volumeErrorMessage(error)
            log.warn("тома", "список томов на диске iPhone недоступен: \(volumesError ?? "")")
        }
    }

    /// Создать том; `nil` — успех, иначе текст ошибки для плашки.
    @discardableResult
    func createVolume(name rawName: String, labels: [String: String] = [:]) async -> String? {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "Укажите имя тома" }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard name.count <= 128, name != ".", name != "..",
              name.rangeOfCharacter(from: allowed.inverted) == nil else {
            return "Имя тома может содержать латинские буквы, цифры, «_», «.» и «-»"
        }
        do {
            if dockerVolumeReady {
                let created = try await dockerClient.createVolume(name: name, labels: labels)
                log.debug("тома", "том создан: \(created.name)")
            } else {
                let created = try withLocalVolumes {
                    try $0.createVolume(name: name, labels: labels, refCounts: localVolumeRefCounts())
                }
                log.debug("тома", "том создан на диске iPhone: \(created.name)")
            }
            await loadVolumes()
            return nil
        } catch {
            let message = Self.volumeErrorMessage(error)
            log.warn("тома", "том \(name) не создан: \(message)")
            return message
        }
    }

    /// Удалить том; при занятом контейнером томе без `force` — ошибка 409.
    @discardableResult
    func deleteVolume(name: String, force: Bool = false) async -> String? {
        do {
            if dockerVolumeReady {
                try await dockerClient.removeVolume(name: name, force: force)
                log.debug("тома", "том удалён: \(name)\(force ? " (force)" : "")")
            } else {
                try withLocalVolumes {
                    try $0.removeVolume(
                        name: name,
                        force: force,
                        refCounts: localVolumeRefCounts()
                    )
                }
                log.debug("тома", "том удалён с диска iPhone: \(name)\(force ? " (force)" : "")")
            }
            await loadVolumes()
            return nil
        } catch {
            let message = Self.volumeErrorMessage(error)
            log.warn("тома", "том \(name) не удалён: \(message)")
            return message
        }
    }

    func listVolumeFiles(volume: String, path: String = "/") async throws -> DockerVolumeListing {
        if dockerVolumeReady {
            return try await dockerClient.listVolumeFiles(volume: volume, path: path)
        }
        return try withLocalVolumes { try $0.listFiles(volume: volume, path: path) }
    }

    func volumeFileInfo(volume: String, path: String) async throws -> DockerVolumeFileEntry {
        if dockerVolumeReady {
            return try await dockerClient.statVolumeFile(volume: volume, path: path)
        }
        return try withLocalVolumes { try $0.statFile(volume: volume, path: path) }
    }

    func readVolumeFile(volume: String, path: String) async throws -> Data {
        if dockerVolumeReady {
            return try await dockerClient.readVolumeFile(volume: volume, path: path)
        }
        return try withLocalVolumes { try $0.readFile(volume: volume, path: path) }
    }

    func streamVolumeFile(
        volume: String,
        path: String,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws {
        if dockerVolumeReady {
            try await dockerClient.streamVolumeFile(volume: volume, path: path, onChunk: onChunk)
            return
        }
        let data = try withLocalVolumes { try $0.readFile(volume: volume, path: path) }
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(offset + 256 * 1024, data.endIndex)
            onChunk(Data(data[offset..<end]))
            offset = end
        }
    }

    @discardableResult
    func writeVolumeFile(volume: String, path: String, data: Data) async throws -> DockerVolumeWriteResult {
        let result: DockerVolumeWriteResult
        if dockerVolumeReady {
            result = try await dockerClient.writeVolumeFile(volume: volume, path: path, data: data)
        } else {
            result = try withLocalVolumes { try $0.writeFile(volume: volume, path: path, data: data) }
        }
        log.debug("тома", "файл записан: \(volume)\(result.path) (\(result.sizeBytes) Б)")
        return result
    }

    @discardableResult
    func uploadVolumeFile(volume: String, path: String, fileAt url: URL) async throws -> DockerVolumeWriteResult {
        let result: DockerVolumeWriteResult
        if dockerVolumeReady {
            result = try await dockerClient.uploadVolumeFile(volume: volume, path: path, fileAt: url)
        } else {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            guard size <= LocalVolumeStore.maxFileBytes else {
                throw LocalVolumeError.tooLarge(
                    "файл больше \(LocalVolumeStore.maxFileBytes >> 20) МиБ; уменьшите размер"
                )
            }
            let data = try Data(contentsOf: url)
            result = try withLocalVolumes { try $0.writeFile(volume: volume, path: path, data: data) }
        }
        log.debug("тома", "файл загружен: \(volume)\(result.path) (\(result.sizeBytes) Б)")
        return result
    }

    func createVolumeDirectory(volume: String, path: String) async throws {
        if dockerVolumeReady {
            try await dockerClient.createVolumeDirectory(volume: volume, path: path)
        } else {
            try withLocalVolumes { try $0.createDirectory(volume: volume, path: path) }
        }
    }

    func moveOrCopyVolumePath(
        volume: String,
        from: String,
        to: String,
        move: Bool = true,
        overwrite: Bool = false
    ) async throws {
        if dockerVolumeReady {
            try await dockerClient.moveOrCopyVolumePath(
                volume: volume, from: from, to: to, move: move, overwrite: overwrite
            )
        } else {
            _ = try withLocalVolumes {
                try $0.moveOrCopy(
                    volume: volume, from: from, to: to, move: move, overwrite: overwrite
                )
            }
        }
    }

    func deleteVolumePath(volume: String, path: String, recursive: Bool = false) async throws {
        if dockerVolumeReady {
            try await dockerClient.deleteVolumePath(volume: volume, path: path, recursive: recursive)
        } else {
            try withLocalVolumes { try $0.deletePath(volume: volume, path: path, recursive: recursive) }
        }
    }

    // MARK: - Группы контейнеров (сети Docker)

    static func validGroupName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "Укажите имя группы" }
        return nil
    }

    // Имя группы в интерфейсе может быть любым (кириллица, пробелы, эмодзи).
    // В Docker группы — это сети, и имя сети должно быть латинским; поэтому
    // отображаемое имя и имя сети разведены и связаны в UserDefaults.
    private nonisolated static func groupNetworkMap() -> [String: String] {
        (UserDefaults.standard.dictionary(forKey: "stead.groupNetworkNames.v1") as? [String: String]) ?? [:]
    }

    private nonisolated static func saveGroupNetworkMap(_ map: [String: String]) {
        UserDefaults.standard.set(map, forKey: "stead.groupNetworkNames.v1")
    }

    private nonisolated static func isDockerNetworkNameValid(_ name: String) -> Bool {
        guard name.count <= 63, name != ".", name != "..",
              let first = name.first, first.isASCII, first.isLetter || first.isNumber else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        return name.rangeOfCharacter(from: allowed.inverted) == nil
    }

    /// Имя сети Docker для группы (латиница). Для старых групп с допустимым
    /// латинским именем совпадает с ним; для остальных — стабильный `stead-…`.
    nonisolated static func dockerNetworkName(for group: String) -> String {
        let key = group.trimmingCharacters(in: .whitespacesAndNewlines)
        var map = groupNetworkMap()
        if let existing = map[key], !existing.isEmpty { return existing }
        if isDockerNetworkNameValid(key), !["bridge", "host", "none"].contains(key.lowercased()),
           !map.values.contains(key) {
            map[key] = key
            saveGroupNetworkMap(map)
            return key
        }
        var candidate = "stead-\(UUID().uuidString.prefix(12).lowercased())"
        while map.values.contains(candidate) {
            candidate = "stead-\(UUID().uuidString.prefix(12).lowercased())"
        }
        map[key] = candidate
        saveGroupNetworkMap(map)
        return candidate
    }

    /// Имя сети для группы без создания новой записи в карте отображений:
    /// для латинского имени, совпадающего с именем группы, — само имя.
    nonisolated static func existingGroupNetworkName(for group: String) -> String? {
        let key = group.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        let map = groupNetworkMap()
        if let existing = map[key], !existing.isEmpty { return existing }
        if isDockerNetworkNameValid(key), !["bridge", "host", "none"].contains(key.lowercased()),
           !map.values.contains(key) {
            return key
        }
        return nil
    }

    /// Отображаемое имя группы по имени сети Docker.
    nonisolated static func displayGroupName(forNetwork network: String) -> String? {
        groupNetworkMap().first { $0.value == network }?.key
    }

    nonisolated static func rememberGroupNetwork(display: String, network: String) {
        var map = groupNetworkMap()
        guard map[display] == nil else { return }
        map[display] = network
        saveGroupNetworkMap(map)
    }

    nonisolated static func removeGroupNetworkMapping(_ group: String) {
        var map = groupNetworkMap()
        map.removeValue(forKey: group)
        saveGroupNetworkMap(map)
    }

    func containers(inGroup name: String) -> [LocalContainer] {
        localContainers.filter { $0.groupID == name }
    }

    /// Перевести контейнер в группу или снять привязку (`nil` — без группы).
    /// Меняет `groupID`; если контейнер уже создан в Docker при работающей ВМ,
    /// пересоздаёт его в сети группы (тома сохраняются, запущенный ранее
    /// контейнер запускается снова после синхронизации). При выключенной ВМ
    /// новая сеть применится при следующем включении. `nil` — успех, иначе
    /// текст ошибки.
    @discardableResult
    func setContainerGroup(_ row: ContainerRow, to group: String?) async -> String? {
        guard canLocalOperate, !busy else { return "Дождитесь завершения текущей операции" }
        guard let localID = row.localID,
              let original = localContainers.first(where: { $0.id == localID }) else {
            return "перевести в группу можно только контейнер, созданный в приложении"
        }
        let target: String?
        if let raw = group?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let localGroups = (try? localStore.groups()) ?? containerGroups
            guard localGroups.contains(where: { $0.name == raw })
                    || containerGroups.contains(where: { $0.name == raw }) else {
                return "Группа «\(raw)» не найдена"
            }
            target = raw
        } else {
            target = nil
        }
        guard original.groupID != target else { return nil }
        operationError = nil
        var updated = original
        updated.groupID = target
        updated.error = nil
        updated.state = .pending
        let displayName = updated.displayName
        let oldDockerID = original.dockerID
        let dockerReady = status.isReady && handle.current != nil
        let wasRunning = original.state == .running || row.isRunning
        if let oldDockerID, dockerReady {
            operationBusy = true
            operationStage = "переношу контейнер \(displayName)"
            let client = dockerClient
            let log = self.log
            log.debug("контейнеры", "смена группы контейнера \(displayName): \(original.groupID ?? "без группы") → \(target ?? "без группы")")
            refreshLog()
            do {
                try await client.removeContainer(id: oldDockerID, force: true, volumes: false)
            } catch let error as DockerClientError {
                if case .unexpectedStatus(let code, _) = error, code == 404 {
                    // уже нет — не мешает
                } else {
                    operationBusy = false
                    operationStage = ""
                    let message = error.description
                    operationError = message
                    log.error("контейнеры", "контейнер \(displayName) не перенесён: \(message)")
                    refreshLog()
                    return message
                }
            } catch {
                operationBusy = false
                operationStage = ""
                let message = String(describing: error)
                operationError = message
                log.error("контейнеры", "контейнер \(displayName) не перенесён: \(message)")
                refreshLog()
                return message
            }
            updated.dockerID = nil
            do {
                try Self.updateContainer(updated, in: localStore)
            } catch {
                operationBusy = false
                operationStage = ""
                let message = String(describing: error)
                operationError = message
                log.error("контейнеры", "контейнер \(displayName) не сохранился: \(message)")
                refreshLog()
                return message
            }
            operationBusy = false
            operationStage = ""
            loadLocalState()
            if wasRunning { setPendingStart(localID, rowID: localID) }
            log.debug("контейнеры", "контейнер \(displayName) перенесён в группу \(target ?? "без группы"); создаю его заново в Docker")
            refreshLog()
            syncWithDocker(reason: "перенос контейнера в группу", onlyContainerID: localID)
            return nil
        }
        updated.dockerID = nil
        do {
            try Self.updateContainer(updated, in: localStore)
        } catch {
            let message = String(describing: error)
            operationError = message
            return message
        }
        if let oldDockerID {
            enqueuePendingDelete(containerID: oldDockerID, removeVolumes: false)
            log.debug("контейнеры", "Docker выключен — контейнер \(displayName) перенесён в группу \(target ?? "без группы") на iPhone; пересоздание при включении ВМ, тома сохранятся")
        } else {
            log.debug("контейнеры", "контейнер \(displayName) перенесён в группу \(target ?? "без группы") на iPhone")
        }
        loadLocalState()
        refreshLog()
        return nil
    }

    /// Распустить группы, где осталось не больше одного приложения: последнее
    /// приложение возвращается в общий список, группа и её сеть удаляются
    /// (как в макете — «Папка стала приложением»).
    func collapseLoneGroups() async {
        guard !operationBusy else { return }
        for group in containerGroups {
            let members = containers(inGroup: group.name)
            guard members.count <= 1 else { continue }
            if let last = members.first {
                var updated = last
                updated.groupID = nil
                if let row = containerRows.first(where: { $0.localID == last.id }) {
                    let error = await setContainerGroup(row, to: nil)
                    if let error, !error.isEmpty { continue }
                    // setContainerGroup пересоздаёт контейнер в фоне: сначала
                    // дожидаемся сохранения groupID=nil и завершения sync,
                    // только потом удаляем сеть группы.
                    await waitForEngineIdle(timeout: 120)
                    guard localContainers.first(where: { $0.id == last.id })?.groupID == nil else {
                        continue
                    }
                } else {
                    let oldDockerID = updated.dockerID
                    updated.dockerID = nil
                    do {
                        try Self.updateContainer(updated, in: localStore)
                    } catch {
                        continue
                    }
                    if let oldDockerID { enqueuePendingDelete(containerID: oldDockerID, removeVolumes: false) }
                    loadLocalState()
                    guard localContainers.first(where: { $0.id == last.id })?.groupID == nil else {
                        continue
                    }
                }
            }
            _ = await deleteGroup(name: group.name)
            log.debug("сети", "группа \(group.name) стала приложением: осталось меньше двух")
            refreshLog()
        }
    }

    /// Запустить контейнеры группы. Если ВМ выключена — сначала включает её,
    /// затем последовательно создаёт недостающие контейнеры группы и запускает
    /// их (остальные контейнеры не трогает и не пересоздаёт). Возвращает `nil`
    /// или текст ошибок по контейнерам.
    @discardableResult
    func startGroup(_ group: LocalGroup) async -> String? {
        guard !busy, !operationBusy, !dockerSyncing else {
            return "Дождитесь завершения текущей операции"
        }
        let members = containers(inGroup: group.name)
        guard !members.isEmpty else { return "В группе «\(group.name)» нет контейнеров" }
        let memberIDs = Set(members.map(\.id))
        let runningCount = containerRows.filter { row in
            row.localID.map(memberIDs.contains) == true && row.isRunning
        }.count
        if runningCount == members.count { return nil }
        if !(status.isReady && handle.current != nil) {
            log.debug("контейнеры", "запуск группы \(group.name): движок выключен — сначала включаю ВМ")
            refreshLog()
            startEngineIfNeeded()
            await waitForEngineIdle(timeout: EngineRunner.coldTimeout + 180)
            if status.phase == .failed { return "ВМ не запустилась: \(status.detail)" }
            guard status.isReady, handle.current != nil else { return "ВМ не готова — попробуйте ещё раз" }
            await waitForEngineIdle(timeout: 60)
        }
        var failures: [String] = []
        for member in members {
            var row = containerRows.first(where: { $0.localID == member.id })
            if row?.isRunning == true { continue }
            if row?.dockerID == nil {
                if !operationBusy && !dockerSyncing {
                    syncWithDocker(reason: "запуск группы \(group.name)", onlyContainerID: member.id)
                }
                await waitForEngineIdle(timeout: 120)
                row = containerRows.first(where: { $0.localID == member.id })
            }
            guard let row, let dockerID = row.dockerID else {
                let message = localContainers.first(where: { $0.id == member.id })?.error
                    ?? "контейнер не создан в Docker"
                failures.append("\(member.displayName): \(message)")
                continue
            }
            if row.isRunning { continue }
            guard canStartContainer(row) else {
                failures.append("\(member.displayName): запуск сейчас недоступен")
                continue
            }
            operationError = nil
            let attempt = UUID()
            startAttemptIDs[row.id] = attempt
            startingContainerIDs.insert(row.id)
            performStartContainer(row: row, dockerID: dockerID, attempt: attempt)
            await waitForEngineIdle(timeout: 120)
            if let error = operationError {
                failures.append("\(member.displayName): \(error)")
            }
        }
        return failures.isEmpty ? nil : failures.joined(separator: "; ")
    }

    /// Остановить контейнеры группы. Если после остановки не осталось
    /// запущенных контейнеров — выключает ВМ штатно. Возвращает `nil` или
    /// текст ошибок по контейнерам.
    @discardableResult
    func stopGroup(_ group: LocalGroup) async -> String? {
        guard !busy, !operationBusy, !dockerSyncing else {
            return "Дождитесь завершения текущей операции"
        }
        let memberIDs = Set(containers(inGroup: group.name).map(\.id))
        guard !memberIDs.isEmpty else { return "В группе «\(group.name)» нет контейнеров" }
        let running = containerRows.filter { row in
            row.localID.map(memberIDs.contains) == true && row.isRunning
        }
        guard !running.isEmpty else { return nil }
        guard status.isReady, handle.current != nil else {
            markRunningContainersStoppedLocally()
            return nil
        }
        operationBusy = true
        operationStage = "останавливаю группу \(group.name)"
        operationError = nil
        let client = dockerClient
        let log = self.log
        let store = localStore
        log.debug("контейнеры", "остановка группы \(group.name): \(running.map(\.displayName).joined(separator: ", "))")
        refreshLog()
        var failures: [String] = []
        for row in running {
            guard let dockerID = row.dockerID else {
                failures.append("\(row.displayName): нет идентификатора в Docker")
                continue
            }
            do {
                try await client.stopContainer(id: dockerID, timeoutSeconds: 5)
                if let localID = row.localID {
                    Self.updateLocalContainer(localID, in: store) { container in
                        container.state = .exited
                        container.error = nil
                        if container.dockerID == nil { container.dockerID = dockerID }
                    }
                }
                log.debug("контейнеры", "контейнер \(row.displayName) остановлен")
            } catch {
                let message = (error as? DockerClientError)?.description ?? error.localizedDescription
                if let localID = row.localID {
                    Self.updateLocalContainer(localID, in: store) { container in
                        container.error = message
                    }
                }
                failures.append("\(row.displayName): \(message)")
                log.error("контейнеры", "контейнер \(row.displayName) не остановился: \(message)")
            }
        }
        let anyRunning: Bool?
        do {
            let list = try await client.listContainers(all: true)
            anyRunning = list.contains { $0.isRunning }
        } catch {
            anyRunning = nil
            log.warn("контейнеры", "список Docker после остановки группы \(group.name) не прочитался: \(error)")
        }
        operationBusy = false
        operationStage = ""
        loadLocalState()
        refreshLog()
        let failureText = failures.isEmpty ? nil : failures.joined(separator: "; ")
        if let failureText { operationError = failureText }
        if anyRunning == false {
            log.info("engine", "остановлена группа \(group.name) — запущенных контейнеров не осталось, выключаю ВМ")
            refreshLog()
            stopEngine(reason: "остановлен последний контейнер")
        } else {
            refreshDocker(reason: "после остановки группы")
        }
        return failureText
    }

    /// Перечитать список групп: при работающем Docker — из `/networks`,
    /// иначе из локального хранилища iPhone.
    func refreshGroups() {
        Task { await loadGroups() }
    }

    func loadGroups() async {
        let local = (try? localStore.groups()) ?? []
        guard status.isReady, handle.current != nil else {
            containerGroups = local.sorted { $0.name < $1.name }
            groupsKnown = true
            groupsError = nil
            return
        }
        do {
            let networks = try await dockerClient.listNetworks()
            let client = dockerClient
            let infos = networks.map { GroupNetworkInfo(name: $0.name, driver: $0.driver) }
            let result = await GroupCatalogMerge.reconcile(
                local: local,
                networks: infos,
                displayNameForNetwork: { Self.displayGroupName(forNetwork: $0) },
                existingNetworkNameForGroup: { Self.existingGroupNetworkName(for: $0) },
                networkNameForGroup: { Self.dockerNetworkName(for: $0) },
                createNetwork: { name in
                    do {
                        _ = try await client.createNetwork(DockerNetworkCreateRequest(name: name))
                        return nil
                    } catch {
                        return (error as? DockerClientError)?.description ?? error.localizedDescription
                    }
                }
            )
            for mapping in result.recoveredMappings {
                Self.rememberGroupNetwork(display: mapping.display, network: mapping.network)
            }
            for mapping in result.createdNetworks {
                log.debug("сети", "группа \(mapping.display) создана в Docker (\(mapping.network))")
            }
            for failure in result.creationFailures {
                // Сеть группы создать не удалось — группу всё равно оставляем,
                // иначе приложения с её groupID пропадают из UI.
                log.warn("сети", "группа \(failure.display) не создана в Docker: \(failure.message)")
            }
            for network in result.ignoredNetworks {
                log.debug("сети", "сеть \(network) не отображена на группу — пропускаю")
            }
            let sorted = result.groups.sorted { $0.name < $1.name }
            containerGroups = sorted
            groupsKnown = true
            groupsError = nil
            do {
                try localStore.saveGroups(sorted)
            } catch {
                log.warn("store", "группы не сохранились: \(error)")
            }
        } catch {
            containerGroups = local.sorted { $0.name < $1.name }
            groupsKnown = true
            groupsError = (error as? DockerClientError)?.description ?? error.localizedDescription
            log.warn("сети", "список сетей недоступен: \(groupsError ?? "")")
        }
    }

    /// Создать группу; `nil` — успех, иначе текст ошибки.
    @discardableResult
    func createGroup(name rawName: String) async -> String? {
        if let invalid = Self.validGroupName(rawName) { return invalid }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if containerGroups.contains(where: { $0.name == name }) {
            return "Группа «\(name)» уже есть"
        }
        var group = LocalGroup(name: name)
        if status.isReady, handle.current != nil {
            do {
                let networkName = Self.dockerNetworkName(for: name)
                _ = try await dockerClient.createNetwork(DockerNetworkCreateRequest(name: networkName))
            } catch {
                let message = (error as? DockerClientError)?.description ?? error.localizedDescription
                Self.removeGroupNetworkMapping(name)
                log.warn("сети", "группа \(name) не создана: \(message)")
                return message
            }
        }
        group = LocalGroup(name: name, createdAt: group.createdAt)
        var groups = containerGroups
        groups.append(group)
        groups.sort { $0.name < $1.name }
        do {
            try localStore.saveGroups(groups)
        } catch {
            return String(describing: error)
        }
        containerGroups = groups
        groupsKnown = true
        groupsError = nil
        log.debug("сети", "группа создана: \(name)")
        return nil
    }

    /// Удалить группу. Непустая группа не удаляется — сначала перенесите
    /// контейнеры в другую группу или снимите привязку.
    @discardableResult
    func deleteGroup(name: String) async -> String? {
        let inGroup = containers(inGroup: name)
        if !inGroup.isEmpty {
            return "В группе «\(name)» есть контейнеры (\(inGroup.map(\.displayName).joined(separator: ", "))) — сначала перенесите их"
        }
        if status.isReady, handle.current != nil {
            do {
                try await dockerClient.removeNetwork(idOrName: Self.dockerNetworkName(for: name))
            } catch {
                let message = (error as? DockerClientError)?.description ?? error.localizedDescription
                log.warn("сети", "группа \(name) не удалена: \(message)")
                return message
            }
        }
        Self.removeGroupNetworkMapping(name)
        let groups = containerGroups.filter { $0.name != name }
        do {
            try localStore.saveGroups(groups)
        } catch {
            return String(describing: error)
        }
        containerGroups = groups
        log.debug("сети", "группа удалена: \(name)")
        return nil
    }

    /// Переименовать группу. Контейнеры группы переносятся в новую сеть:
    /// при работающем Docker старые контейнеры удаляются и пересоздаются с
    /// новым `groupID`, локальные записи сохраняются.
    @discardableResult
    func renameGroup(name oldName: String, to rawNewName: String) async -> String? {
        if let invalid = Self.validGroupName(rawNewName) { return invalid }
        let newName = rawNewName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard oldName != newName else { return nil }
        guard let existing = containerGroups.first(where: { $0.name == oldName }) else {
            return "Группа «\(oldName)» не найдена"
        }
        if containerGroups.contains(where: { $0.name == newName }) {
            return "Группа «\(newName)» уже есть"
        }
        let dockerReady = status.isReady && handle.current != nil
        let affected = containers(inGroup: oldName)
        let oldNetwork = Self.dockerNetworkName(for: oldName)
        if dockerReady {
            let client = dockerClient
            let newNetwork = Self.dockerNetworkName(for: newName)
            do {
                _ = try await client.createNetwork(DockerNetworkCreateRequest(name: newNetwork))
            } catch {
                let message = (error as? DockerClientError)?.description ?? error.localizedDescription
                return "Новая сеть «\(newName)» не создана: \(message)"
            }
            for container in affected {
                if let id = container.dockerID {
                    do {
                        try await client.removeContainer(id: id, force: true, volumes: false)
                    } catch let error as DockerClientError {
                        if case .unexpectedStatus(let code, _) = error, code == 404 {
                            // уже нет — не мешает
                        } else {
                            _ = try? await client.removeNetwork(idOrName: newNetwork)
                            return "Не удалось перенести контейнер \(container.displayName): \(error)"
                        }
                    } catch {
                        _ = try? await client.removeNetwork(idOrName: newNetwork)
                        return "Не удалось перенести контейнер \(container.displayName): \(error)"
                    }
                }
            }
            var list = (try? localStore.containers()) ?? localContainers
            for index in list.indices where list[index].groupID == oldName {
                list[index].groupID = newName
                list[index].dockerID = nil
                list[index].state = .pending
                list[index].error = nil
            }
            do {
                try localStore.saveContainers(list)
            } catch {
                return String(describing: error)
            }
            try? await client.removeNetwork(idOrName: oldNetwork)
        } else {
            var list = (try? localStore.containers()) ?? localContainers
            for index in list.indices where list[index].groupID == oldName {
                list[index].groupID = newName
            }
            do {
                try localStore.saveContainers(list)
            } catch {
                return String(describing: error)
            }
        }
        var groups = containerGroups.filter { $0.name != oldName }
        groups.append(LocalGroup(name: newName, createdAt: existing.createdAt, lanAccess: existing.lanAccess))
        groups.sort { $0.name < $1.name }
        do {
            try localStore.saveGroups(groups)
        } catch {
            return String(describing: error)
        }
        containerGroups = groups
        Self.removeGroupNetworkMapping(oldName)
        loadLocalState()
        log.debug("сети", "группа \(oldName) переименована в \(newName)")
        if dockerReady, !affected.isEmpty {
            syncWithDocker(reason: "перенос контейнеров после переименования группы")
        }
        return nil
    }

    /// Клонировать группу со всеми контейнерами: новая сеть, клоны
    /// контейнеров в ней (порты не публикуются, тома общие).
    @discardableResult
    func cloneGroup(name sourceName: String, to rawNewName: String) async -> String? {
        if let invalid = Self.validGroupName(rawNewName) { return invalid }
        let newName = rawNewName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let source = containerGroups.first(where: { $0.name == sourceName }) else {
            return "Группа «\(sourceName)» не найдена"
        }
        if containerGroups.contains(where: { $0.name == newName }) {
            return "Группа «\(newName)» уже есть"
        }
        let dockerReady = status.isReady && handle.current != nil
        if dockerReady {
            do {
                let networkName = Self.dockerNetworkName(for: newName)
                _ = try await dockerClient.createNetwork(DockerNetworkCreateRequest(name: networkName))
            } catch {
                let message = (error as? DockerClientError)?.description ?? error.localizedDescription
                return "Сеть «\(newName)» не создана: \(message)"
            }
        }
        var list = (try? localStore.containers()) ?? localContainers
        var copies: [LocalContainer] = []
        for original in list where original.groupID == sourceName {
            var copy = original
            copy.id = UUID().uuidString
            copy.name = Self.uniqueContainerName(base: "\(original.name)-\(newName)", existing: Set(list.map(\.name)))
            copy.dockerID = nil
            copy.state = .pending
            copy.error = nil
            copy.createdAt = Date()
            copy.groupID = newName
            copy.ports = original.ports.map { mapping in
                PortMapping(hostPort: nil, containerPort: mapping.containerPort, protocol: mapping.protocol)
            }
            list.append(copy)
            copies.append(copy)
        }
        var groups = containerGroups
        groups.append(LocalGroup(name: newName, createdAt: source.createdAt, lanAccess: source.lanAccess))
        groups.sort { $0.name < $1.name }
        do {
            try localStore.saveContainers(list)
            try localStore.saveGroups(groups)
        } catch {
            return String(describing: error)
        }
        containerGroups = groups
        loadLocalState()
        log.debug("сети", "группа \(sourceName) клонирована в \(newName): контейнеров \(copies.count)")
        if dockerReady, !copies.isEmpty {
            syncWithDocker(reason: "клонирование группы \(sourceName)")
        }
        return nil
    }

    private static func uniqueContainerName(base: String, existing: Set<String>) -> String {
        var allowed = base
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        allowed = String(base.unicodeScalars.map { safe.contains($0) ? Character($0) : "-" })
        if allowed.count > 64 { allowed = String(allowed.prefix(64)) }
        if !existing.contains(allowed) { return allowed }
        var suffix = 2
        while true {
            let tail = "-\(suffix)"
            let head = String(allowed.prefix(max(1, 64 - tail.count)))
            let candidate = head + tail
            if !existing.contains(candidate) { return candidate }
            suffix += 1
        }
    }

    private var dockerClient: DockerClient {
        DockerClient(transport: LoopbackDockerTransport(port: EngineStatus.defaultDockerPort))
    }

    /// Показать лог контейнера из Docker (stdout+stderr) и обновлять его,
    /// пока лист открыт. Это главный способ понять, запустилось ли приложение
    /// внутри контейнера, если порт молчит.
    func showContainerLogs(_ row: ContainerRow) {
        containerLogsTask?.cancel()
        containerLogsTask = nil
        containerLogsTitle = row.displayName
        containerLogsText = ""
        containerLogsError = nil
        containerLogsVisible = true
        containerLogsTarget = row.dockerID ?? row.displayName
        guard status.isReady, let id = row.dockerID else {
            containerLogsLoading = false
            containerLogsText = "Контейнер ещё не запущен в Docker: лог появится после включения ВМ."
            return
        }
        containerLogsLoading = true
        let client = dockerClient
        let target = row.dockerID ?? row.displayName
        containerLogsTask = Task { [weak self] in
            while !Task.isCancelled {
                let outcome: Result<String, Error>
                do {
                    outcome = .success(try await client.containerLogs(id: id, tail: 400))
                } catch {
                    outcome = .failure(error)
                }
                let keepGoing: Bool = await MainActor.run {
                    guard let self,
                          self.containerLogsVisible,
                          self.containerLogsTarget == target,
                          self.containerLogsTitle == row.displayName
                    else { return false }
                    switch outcome {
                    case .success(let raw):
                        self.containerLogsError = nil
                        self.containerLogsText = raw.isEmpty
                            ? "(лог пуст — контейнер ещё ничего не вывел)"
                            : raw
                    case .failure(let error):
                        let message = "Не удалось получить лог: \(error.localizedDescription)"
                        self.containerLogsError = message
                        if self.containerLogsText.isEmpty {
                            self.containerLogsText = message
                        }
                    }
                    self.containerLogsLoading = false
                    return true
                }
                if !keepGoing { return }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    /// Закрыть лист лога и прекратить опрос Docker.
    func stopContainerLogs() {
        containerLogsTask?.cancel()
        containerLogsTask = nil
        containerLogsTarget = nil
        containerLogsLoading = false
    }

    var canOperate: Bool {
        !busy && !operationBusy && status.isReady && handle.current != nil
    }

    /// Скачивание образов и создание контейнеров не требуют Docker: работают
    /// при выключенной ВМ и во время загрузки движка.
    var canLocalOperate: Bool {
        !operationBusy
    }

    /// Пока идёт скачивание/распаковка или запуск ВМ, экран не должен
    /// гаснуть сам: иначе приложение уходит в фон и iOS приостанавливает
    /// долгую запись на images.img (а при нехватке памяти — убивает процесс).
    var keepsScreenAwake: Bool {
        busy || operationBusy
    }

    var imageRows: [ImageRow] {
        CatalogMerge.images(stored: localImages, docker: dockerImages, dockerKnown: dockerImagesKnown)
    }

    var containerRows: [ContainerRow] {
        CatalogMerge.containers(local: localContainers, docker: dockerContainers, dockerKnown: dockerContainersKnown)
    }

    var vmToggleTitle: String {
        status.isReady && handle.current != nil ? "Выключить ВМ" : "Включить ВМ"
    }

    var canToggleVM: Bool {
        guard !busy, !operationBusy else { return false }
        if status.isReady { return handle.current != nil }
        return true
    }

    /// Кнопка запуска контейнера. Доступна и при выключенной ВМ: нажатие
    /// сначала включает движок, затем запускает выбранный контейнер.
    func isStartingContainer(_ row: ContainerRow) -> Bool {
        if startingContainerIDs.contains(row.id) { return true }
        if let pending = pendingStartContainerID {
            return pending == row.localID || pending == row.dockerID || pending == row.id
        }
        return false
    }

    func canStartContainer(_ row: ContainerRow) -> Bool {
        // Можно нажать и во время запуска ВМ: запуск встанет в очередь
        // (pendingStartContainerID) и выполнится, когда Docker поднимется.
        // Запуск другого контейнера не блокируется: у каждого свой старт.
        !isStartingContainer(row) && !startingContainerIDs.contains(row.id)
            && !dockerSyncing && !row.isRunning
    }

    /// Кнопка остановки контейнера. Для запускающегося контейнера тоже
    /// доступна — нажатие отменяет запуск (в том числе в очереди при
    /// выключенной ВМ, пока ВМ ещё поднимается), не дожидаясь, пока он
    /// станет `running`.
    func canStopContainer(_ row: ContainerRow) -> Bool {
        if isStartingContainer(row) {
            return true
        }
        return canLocalOperate && !busy && !dockerSyncing
            && status.isReady && handle.current != nil && row.isRunning
    }

    private func loadLocalState() {
        do {
            localImages = try localStore.images()
        } catch {
            log.warn("store", "образы на iPhone не прочитались: \(error)")
        }
        do {
            let engineLive = status.isReady && handle.current != nil
            if engineLive {
                localContainers = try localStore.containers()
            } else {
                localContainers = try localStore.markRunningContainersStopped().containers
            }
        } catch {
            log.warn("store", "контейнеры на iPhone не прочитались: \(error)")
        }
    }

    /// Пометить локальные запущенные записи остановленными после выключения ВМ.
    private func markRunningContainersStoppedLocally() {
        do {
            localContainers = try localStore.markRunningContainersStopped().containers
        } catch {
            log.warn("store", "не удалось обновить состояния контейнеров: \(error)")
            localContainers = localContainers.map { container in
                var copy = container
                if copy.state == .running { copy.state = .exited }
                return copy
            }
        }
    }

    /// Кнопка «Включить ВМ» / «Выключить ВМ». Выключение останавливает
    /// контейнеры, сбрасывает диски и замораживает гостя на паузе (процесс
    /// QEMU остаётся жив, потому что второй `qemu_init` в том же процессе на
    /// iOS невозможен); iPhone готовит образы и контейнеры при выключенной ВМ,
    /// а включение возвращает ранний golden в том же движке через
    /// `snapshot-load` без перезапуска QEMU.
    func toggleVM() {
        guard !busy, !operationBusy else { return }
        if status.isReady, let instance = handle.current, QEMU.isAlive(instance) {
            stopEngine(reason: "по кнопке")
            return
        }
        startEngineIfNeeded()
    }

    /// Выключить ядро (кнопку «Остановить ядро»): штатная остановка, как
    /// кнопкой «Выключить ВМ». Если ВМ уже выключена — ничего не делает.
    func stopEngineNow() {
        guard !busy, !operationBusy else { return }
        guard status.isReady, let instance = handle.current, QEMU.isAlive(instance) else { return }
        stopEngine(reason: "по кнопке")
    }

    /// Перезапустить ядро: выключить ВМ и дождаться остановки, затем включить
    /// её снова (восстановление golden в том же движке). При уже выключенной
    /// ВМ просто включает её. `nil` — успех, иначе текст ошибки.
    @discardableResult
    func restartEngine() async -> String? {
        guard !busy, !operationBusy else { return "Дождитесь завершения текущей операции" }
        if status.isReady, let instance = handle.current, QEMU.isAlive(instance) {
            operationError = nil
            stopEngine(reason: "перезапуск ядра")
            await waitForEngineIdle(timeout: 120)
            if let error = operationError, status.isReady {
                return "Не удалось выключить ВМ: \(error)"
            }
        }
        guard !busy, !operationBusy else { return "Дождитесь завершения текущей операции" }
        if !(status.isReady && handle.current != nil) {
            startEngineIfNeeded()
            await waitForEngineIdle(timeout: EngineRunner.coldTimeout + 180)
            if status.phase == .failed { return "ВМ не запустилась: \(status.detail)" }
            guard status.isReady else { return "ВМ не готова — попробуйте ещё раз" }
        }
        return nil
    }

    /// Включить ВМ, если она ещё не запущена: восстановить golden в живом
    /// движке или выполнить холодный запуск. Контейнеры при этом не запускаются:
    /// автозапуска нет, запуск — только вручную кнопкой ▶.
    private func startEngineIfNeeded() {
        guard !busy, !operationBusy else { return }
        if status.isReady, handle.current != nil { return }
        // Включение при живом движке (ВМ выключена на паузе): ранний golden
        // поднимается в том же QEMU через snapshot-load.
        if let instance = handle.current, QEMU.isAlive(instance) {
            guard let templates else {
                let message = "в сборке нет гостевых файлов"
                status.fail(message)
                failPendingStart(message)
                return
            }
            let identity = assets.guestIdentity(templates: templates)
            guard store.isUsable(guestIdentity: identity, memoryMB: resources.memoryMB, cpus: resources.cpus) else {
                let message = "золотой снапшот не готов — перезапустите приложение"
                status.fail(message)
                failPendingStart(message)
                return
            }
            resumeSuspendedVM(instance: instance)
            return
        }
        launch()
    }

    /// Выключить ВМ: остановить контейнеры в госте (quiesce), сохранить диски
    /// и поставить QEMU на паузу. Используется кнопкой и остановкой последнего
    /// запущенного контейнера.
    private func stopEngine(reason: String) {
        guard !busy, !operationBusy else { return }
        guard status.isReady, let instance = handle.current, QEMU.isAlive(instance) else { return }
        operationBusy = true
        operationError = nil
        operationStage = "выключаю ВМ"
        let log = self.log
        let paths = self.paths
        let layout = localStore.layout
        let ports = forwardedPorts
        let portBinds = forwardedBindAddresses
        forwardedPorts = []
        forwardedBindAddresses = [:]
        warnedForwardPorts.removeAll()
        lastLoggedImagesSignature = nil
        lastLoggedContainersSignature = nil
        clearAllStartTracking()
        // Указатель на C-объект QEMU неизменяем; доступ к нему сериализует
        // сам QEMUKit, поэтому его можно передать фоновой задаче.
        nonisolated(unsafe) let engine = instance
        log.info("engine", "выключение ВМ: \(reason)")
        refreshLog()
        Task.detached(priority: .userInitiated) { [weak self] in
            for port in ports.sorted() {
                let bind = portBinds[port] ?? "0.0.0.0"
                _ = QEMU.removeForward(engine, rule: "tcp:\(bind):\(port)")
            }
            let failure = await EngineRunner.suspendGuest(instance: engine, log: log)
            var imageFailure: String?
            if failure == nil {
                // Гость уже остановлен и ВМ на паузе: раскладываем образы в
                // containerd на images.img сейчас, пока ВМ выключена. Тогда
                // следующее включение ВМ не тратит время на распаковку слоёв
                // и Docker стартует сразу с готовыми снапшотами.
                await MainActor.run {
                    self?.operationStage = "готовлю образы на диске iPhone"
                }
                log.info("образы", "готовлю containerd на images.img при выключении ВМ (гость остановлен)")
                log.debug("memory", "память до подготовки образов (движок на паузе): \(EngineController.footprintMB()) МБ")
                let syncStart = Date()
                do {
                    let pendingRemovals = (try? LocalStore(root: paths.storeDir).pendingDeletes())?.imageReferences ?? []
                    let report = try ContainerdStore.sync(
                        imagesDisk: paths.imagesDisk,
                        layout: layout,
                        removing: pendingRemovals,
                        log: { message in log.info("образы", message) }
                    )
                    let seconds = String(format: "%.1f", Date().timeIntervalSince(syncStart))
                    log.info(
                        "образы",
                        "containerd на диске iPhone готов: образов \(report.images), новых слоёв \(report.addedLayers), удалено образов \(report.removedImages.count) (за \(seconds) с)"
                    )
                    log.debug("memory", "память после подготовки образов (движок на паузе): \(EngineController.footprintMB()) МБ")
                } catch {
                    imageFailure = "подготовка образов на images.img: \(error)"
                    log.error("образы", "подготовка образов при выключении ВМ не удалась: \(error)")
                }
            }
            await MainActor.run {
                guard let self else { return }
                self.operationBusy = false
                self.operationStage = ""
                if let failure {
                    self.operationError = failure
                    log.error("engine", "выключение ВМ не удалось: \(failure)")
                    self.refreshLog()
                    return
                }
                if let imageFailure {
                    self.operationError = imageFailure
                }
                self.busy = false
                self.readySeconds = nil
                // Образы, скачанные гостем из реестра, лежат в containerd на
                // images.img, но не в OCI-раскладе iPhone. Оставляем их в
                // списке (в Docker) до следующего включения ВМ, чтобы они не
                // пропадали с экрана сразу после выключения; при запуске ВМ
                // список обновится из Docker заново.
                self.dockerContainers = []
                self.dockerContainersKnown = false
                self.markRunningContainersStoppedLocally()
                var idle = EngineStatus()
                idle.detail = reason == "остановлен последний контейнер"
                    ? "ВМ выключена — контейнеры остановлены, нажмите ▶ у контейнера, чтобы включить ВМ"
                    : "ВМ выключена — образы и контейнеры можно готовить на iPhone"
                self.status = idle
                log.info("engine", "ВМ выключена: Docker остановлен, диски сохранены")
                self.refreshLog()
            }
        }
    }

    /// Включить ВМ в уже работающем движке: `snapshot-load` раннего golden,
    /// затем обычный путь `go` → Docker. Рабочие диски остаются на месте.
    private func resumeSuspendedVM(instance: OpaquePointer) {
        guard !busy, !operationBusy else { return }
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
        forwardedBindAddresses = [:]
        warnedForwardPorts.removeAll()
        lastLoggedImagesSignature = nil
        lastLoggedContainersSignature = nil
        let log = self.log
        let paths = self.paths
        let layout = localStore.layout
        let clock = self.clock
        clock.reset()
        nonisolated(unsafe) let engine = instance
        log.info("app", "запуск ВМ")
        log.debug("engine", "ресурсы ВМ: \(plannedMemoryMB) МБ RAM, \(plannedCPUs) vCPU, swap \(swapMB) МБ, TCG (TCI), tb-size \(SteadConfig.VM.tbSizeMB) МБ")
        log.debug("memory", "память приложения до восстановления ВМ: \(Self.footprintMB()) МБ")
        log.info("engine", "восстанавливаю golden в текущем движке (snapshot-load)")
        Task.detached(priority: .userInitiated) { [weak self] in
            let report: @Sendable (EngineStatus) async -> Void = { status in
                await MainActor.run { self?.status = status }
            }
            let result = await EngineRunner.resumeSuspended(
                instance: engine,
                paths: paths,
                layout: layout,
                log: log,
                clock: clock,
                report: report
            )
            await MainActor.run {
                guard let self else { return }
                self.busy = false
                self.status = result.status
                self.readySeconds = result.readySeconds
                self.refreshLog()
                if self.status.phase == .ready {
                    self.afterEngineReady()
                } else if self.pendingStartContainerID != nil {
                    if self.status.phase == .idle,
                       let instance = self.handle.current, QEMU.isAlive(instance) {
                        // Первый холодный запуск снял golden и выключил ВМ —
                        // продолжаем включение, чтобы выполнить запуск контейнера.
                        self.startEngineIfNeeded()
                    } else if self.status.phase == .failed {
                        self.failPendingStart(self.status.detail.isEmpty ? "ВМ не запустилась" : self.status.detail)
                    }
                }
            }
        }
    }

    /// Перечитать образы и контейнеры у живого Docker API.
    func refreshDocker(reason: String = "текущий список") {
        guard status.isReady, handle.current != nil,
              !backgroundSuspended else { return }
        let client = dockerClient
        Task.detached(priority: .utility) { [weak self] in
            let images: Result<[DockerImage], Error>
            do {
                images = .success(try await client.listImages())
            } catch {
                images = .failure(error)
            }
            let containers: Result<[DockerContainer], Error>
            do {
                containers = .success(try await client.listContainers(all: true))
            } catch {
                containers = .failure(error)
            }
            await MainActor.run {
                self?.applyDockerImages(images, reason: reason)
                self?.applyDockerContainers(containers, reason: reason)
            }
        }
    }

    /// Краткое описание сетевой ошибки с доменом и кодом: без него
    /// «не ответил» не отличить отказ соединения (`ECONNREFUSED`) от
    /// зависшего Docker API.
    private static func describeError(_ error: Error) -> String {
        if let client = error as? DockerClientError {
            return client.description
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return "\(ns.localizedDescription) (NSURLErrorDomain \(ns.code))"
        }
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }

    private func applyDockerImages(_ images: Result<[DockerImage], Error>, reason: String) {
        let list: [DockerImage]
        switch images {
        case .success(let value):
            list = value
        case .failure(let error):
            dockerImagesKnown = false
            log.warn("образы", "docker image list (\(reason)): Docker API не ответил — \(Self.describeError(error))")
            return
        }
        dockerImages = list
        dockerImagesKnown = true
        let signature = list
            .map { "\($0.id)|\($0.references.sorted().joined(separator: ","))" }
            .sorted()
            .joined(separator: "|")
        guard signature != lastLoggedImagesSignature else { return }
        lastLoggedImagesSignature = signature
        log.debug("образы", "Docker (\(reason)): образов \(list.count)")
        refreshLog()
    }

    private func applyDockerContainers(_ containers: Result<[DockerContainer], Error>, reason: String) {
        let list: [DockerContainer]
        switch containers {
        case .success(let value):
            list = value
        case .failure(let error):
            dockerContainersKnown = false
            log.warn("контейнеры", "docker container list (\(reason)): Docker API не ответил — \(Self.describeError(error))")
            return
        }
        dockerContainers = list
        dockerContainersKnown = true
        let signature = list
            .map { item in
                let names = item.names.sorted().joined(separator: ",")
                let ports = item.ports
                    .map { "\($0.privatePort):\($0.publicPort ?? 0):\($0.type)" }
                    .sorted()
                    .joined(separator: ",")
                return "\(item.id)|\(item.state)|\(names)|\(item.image)|\(ports)"
            }
            .sorted()
            .joined(separator: "|")
        if signature != lastLoggedContainersSignature {
            lastLoggedContainersSignature = signature
            let running = list.filter { $0.isRunning }.map(\.displayName)
            let summary: String
            if list.isEmpty {
                summary = "пусто"
            } else if running.isEmpty {
                summary = "всего \(list.count), запущенных нет"
            } else {
                summary = "запущено \(running.count) (\(running.joined(separator: ", "))), всего \(list.count)"
            }
            log.debug("контейнеры", "Docker (\(reason)): \(summary)")
            refreshLog()
        }
        syncHostForwards(for: list)
    }

    /// Проброс портов опубликованных контейнеров с телефона в гостя. После
    /// холодной загрузки и восстановления снапшота таблица hostfwd у QEMU
    /// пустая (кроме служебных портов Docker API), поэтому её нужно собрать
    /// заново по живому списку контейнеров. Пробрасываются только порты
    /// реально запущенных контейнеров: остановленным и ожидающим порты не
    /// нужны, а лишние слушающие порты на телефоне только мешают.
    private func syncHostForwards(for containers: [DockerContainer]) {
        guard let instance = handle.current, QEMU.isAlive(instance) else { return }
        var reserved: Set<Int> = Set([
            Int(SteadConfig.Ports.hostDocker),
            Int(SteadConfig.Ports.hostMonitor),
            Int(SteadConfig.Ports.hostControl),
        ])
        // Зарезервированные порты гостя (Docker API 2375, управление 2376 и 2377)
        // не пробрасываем никогда, даже если контейнер создан в обход приложения:
        // hostfwd на этот порт открыл бы API движка снаружи.
        reserved.formUnion(SteadConfig.Ports.reserved.map(Int.init))
        // Порт -> адрес привязки на телефоне. Если контейнер есть в локальных
        // записях, адрес берётся из его `lanAccess`; у контейнеров из Docker
        // API/группы — из переключателя (по умолчанию выключен, только
        // 127.0.0.1). `HostIP` из ответа Docker на телефон не влияет: наружу
        // публикуется только при явно включённом `lanAccess` или доступе
        // группы (групповой переключатель приоритетнее индивидуального).
        var wanted: [Int: String] = [:]
        for container in containers where container.isRunning {
            let local = localContainers.first { item in
                item.dockerID == container.id
                    || (item.name == container.displayName && !item.name.isEmpty)
            }
            let individual = local?.lanAccess
                ?? storedLanAccessOverride(dockerID: container.id, name: container.displayName)
                ?? false
            let group = groupLanGroup(named: local?.groupID)
            let lan = ContainerNetworkAccess.effective(individual: individual, group: group)
            for port in container.ports {
                guard let publicPort = port.publicPort, !reserved.contains(publicPort) else { continue }
                guard port.type.lowercased() == "tcp" else { continue }
                wanted[publicPort] = lan ? "0.0.0.0" : "127.0.0.1"
            }
        }
        var added: [String] = []
        var removed: [Int] = []
        var rebound: [String] = []
        for port in Set(wanted.keys).subtracting(forwardedPorts).sorted() {
            let bind = wanted[port] ?? "0.0.0.0"
            let rule = "tcp:\(bind):\(port)-:\(port)"
            if QEMU.addForward(instance, rule: rule) == 0 {
                forwardedPorts.insert(port)
                forwardedBindAddresses[port] = bind
                warnedForwardPorts.remove(port)
                added.append(bind == "127.0.0.1" ? "\(port) (только iPhone)" : "\(port)")
            } else if warnedForwardPorts.insert(port).inserted {
                log.warn("порты", "проброс порта \(port) не добавлен: \(QEMU.lastError)")
            }
        }
        let stale = forwardedPorts.subtracting(wanted.keys)
        for port in stale.sorted() {
            let bind = forwardedBindAddresses[port] ?? "0.0.0.0"
            let rule = "tcp:\(bind):\(port)"
            if QEMU.removeForward(instance, rule: rule) == 0 {
                removed.append(port)
            }
            forwardedPorts.remove(port)
            forwardedBindAddresses.removeValue(forKey: port)
            warnedForwardPorts.remove(port)
        }
        for port in Set(wanted.keys).intersection(forwardedPorts).sorted() {
            let newBind = wanted[port] ?? "0.0.0.0"
            let oldBind = forwardedBindAddresses[port] ?? "0.0.0.0"
            guard oldBind != newBind else { continue }
            _ = QEMU.removeForward(instance, rule: "tcp:\(oldBind):\(port)")
            let rule = "tcp:\(newBind):\(port)-:\(port)"
            if QEMU.addForward(instance, rule: rule) == 0 {
                forwardedBindAddresses[port] = newBind
                rebound.append("\(port) (\(oldBind)→\(newBind))")
            } else {
                // Старое правило стараемся вернуть, чтобы не потерять проброс.
                if QEMU.addForward(instance, rule: "tcp:\(oldBind):\(port)-:\(port)") != 0 {
                    forwardedPorts.remove(port)
                    forwardedBindAddresses.removeValue(forKey: port)
                }
                log.warn("порты", "переоформление проброса \(port) на \(newBind) не удалось: \(QEMU.lastError)")
            }
        }
        if !added.isEmpty || !removed.isEmpty || !rebound.isEmpty {
            var parts: [String] = []
            if !added.isEmpty { parts.append("добавлены \(added.joined(separator: ", "))") }
            if !removed.isEmpty { parts.append("сняты \(removed.map(String.init).joined(separator: ", "))") }
            if !rebound.isEmpty { parts.append("переоформлены \(rebound.joined(separator: ", "))") }
            log.info("порты", "пробросы портов (\(parts.joined(separator: "; ")))")
            refreshLog()
        }
    }

    /// Скачать образ напрямую из реестра в OCI-хранилище на iPhone: это не
    /// Перечитать список сохранённых реестров из Keychain.
    func refreshRegistryAccounts() {
        registryAccounts = registryCredentials.accounts()
    }

    /// Проверить вход запросом `GET /v2/` с Basic и сохранить в Keychain.
    /// Возвращает `nil` при успехе или понятный текст ошибки для экрана.
    /// Токен не пишется в журнал и не возвращается в UI.
    @discardableResult
    func saveRegistryCredential(
        server: String,
        login: String,
        token: String,
        allowInsecure: Bool = false
    ) async -> String? {
        let serverText = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard RegistryCredentials.isValidServer(serverText) else {
            return "Укажите адрес реестра, например ghcr.io или 10.0.0.5:5000"
        }
        let loginText = login.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !loginText.isEmpty else { return "Укажите логин" }
        let tokenText = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tokenText.isEmpty else { return "Укажите токен или пароль" }
        let credentials = RegistryCredentials(
            server: serverText,
            login: loginText,
            token: tokenText,
            allowInsecure: allowInsecure
        )
        do {
            try await RegistryCredentialVerifier(
                transport: URLSessionRegistryTransport()
            ).verify(credentials)
        } catch let error as RegistryVerificationError {
            log.warn("реестры", "проверка входа в \(credentials.host) не прошла: \(error.description)")
            return error.description
        } catch {
            return "не удалось проверить вход: \(error.localizedDescription)"
        }
        do {
            try registryCredentials.save(credentials)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "не удалось сохранить вход"
            log.warn("реестры", "сохранение входа в \(credentials.host) не удалось: \(message)")
            return message
        }
        refreshRegistryAccounts()
        log.info("реестры", "вход сохранён: \(credentials.host) — \(loginText)")
        if registrySignIn?.registry == credentials.host {
            registrySignIn = nil
        }
        return nil
    }

    /// Удалить сохранённый вход. Возвращает `nil` при успехе или текст ошибки.
    @discardableResult
    func removeRegistryCredential(server: String) -> String? {
        let host = RegistryCredentials.host(for: server)
        do {
            try registryCredentials.remove(server: server)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "не удалось удалить вход"
            log.warn("реестры", "удаление входа в \(host) не удалось: \(message)")
            return message
        }
        refreshRegistryAccounts()
        log.info("реестры", "вход удалён: \(host)")
        if registrySignIn?.registry == host {
            registrySignIn = nil
        }
        return nil
    }

    /// Скачать образ напрямую из реестра в OCI-хранилище на iPhone: это не
    /// требует Docker. При выключенной ВМ образ сразу раскладывается в
    /// containerd на images.img силами iPhone; гость для этого не запускается.
    /// Учётные данные берутся из Keychain; если реестр требует вход,
    /// `registrySignIn` говорит, какая кнопка нужна.
    func downloadImage(reference rawReference: String) {
        guard canLocalOperate else { return }
        let reference = rawReference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reference.isEmpty else {
            operationError = "введите имя образа, например nginx:alpine"
            return
        }
        operationBusy = true
        operationError = nil
        registrySignIn = nil
        pullDebugPhase = nil
        pullDebugLayers = -1
        pullProgress = DockerPullProgress(statusText: "получаю манифест (OCI, без Docker)")
        operationStage = "скачиваю \(reference)"
        let layout = localStore.layout
        let paths = self.paths
        let log = self.log
        let registryCredentials = self.registryCredentials
        let pendingRemovals = (try? localStore.pendingDeletes())?.imageReferences ?? []
        let hadImageBefore = (try? layout.image(reference: reference)) != nil
        let token = ImageDownloadToken()
        imageDownloadTask?.cancel()
        imageDownloadToken?.cancel()
        imageDownloadToken = token
        // ВМ выключена не потому, что handle.current == nil: с внутренним
        // снимком движок остаётся жив на паузе. Готовим images.img без гостя,
        // когда Docker не готов (ВМ выключена/на паузе).
        let vmOffline = !(status.isReady && handle.current != nil)
        log.info("образы", "скачивание образа напрямую из реестра (OCI, без Docker): \(reference)")
        log.debug("memory", "память до скачивания \(reference): \(Self.footprintMB()) МБ")
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let client = RegistryClient(
                transport: URLSessionRegistryTransport(),
                availableBytes: { Self.availableDiskBytes() },
                credentials: registryCredentials
            )
            do {
                let stored = try await client.pull(reference: reference, into: layout) { progress in
                    let mapped = Self.mapPullProgress(progress)
                    Task { @MainActor in
                        guard let self, self.imageDownloadToken === token, !token.isCancelled else { return }
                        self.pullProgress = mapped
                        if self.pullDebugPhase != progress.phase || self.pullDebugLayers != progress.layersDone {
                            self.pullDebugPhase = progress.phase
                            self.pullDebugLayers = progress.layersDone
                            log.debug(
                                "образы",
                                "OCI \(reference): \(progress.phase) · \(progress.downloadedBytes)/\(progress.totalBytes) Б · доля \(String(format: "%.2f", progress.fraction)) · слоёв \(progress.layersDone)/\(progress.layersKnown) · параллельно \(progress.activeLayers)"
                            )
                        }
                    }
                }
                if token.isCancelled || Task.isCancelled {
                    if !hadImageBefore { try? layout.removeImage(reference: stored.reference) }
                    layout.cleanTemporaryFiles()
                    throw CancellationError()
                }
                log.info(
                    "memory",
                    "память после скачивания \(reference) (OCI на iPhone): \(Self.footprintMB()) МБ"
                )
                if vmOffline {
                    await MainActor.run {
                        guard let self, self.imageDownloadToken === token, !token.isCancelled else { return }
                        self.operationStage = "готовлю образ в containerd на images.img"
                        let previous = self.pullProgress
                        self.pullProgress = DockerPullProgress(
                            downloadedBytes: previous?.downloadedBytes ?? 0,
                            totalBytes: previous?.totalBytes ?? 0,
                            fraction: previous?.fraction ?? 0,
                            layersDone: previous?.layersDone ?? 0,
                            layersKnown: previous?.layersKnown ?? 0,
                            statusText: "раскладываю образ на диске iPhone (containerd, без запуска ВМ)"
                        )
                    }
                    if token.isCancelled || Task.isCancelled {
                        throw CancellationError()
                    }
                    let syncReport = try ContainerdStore.sync(
                        imagesDisk: paths.imagesDisk,
                        layout: layout,
                        removing: pendingRemovals,
                        log: { message in log.info("образы", message) }
                    )
                    log.info(
                        "образы",
                        "образ разложен в containerd на images.img: новых слоёв \(syncReport.addedLayers), изменено \(syncReport.changed)"
                    )
                    log.debug("memory", "память после раскладки \(reference) в containerd: \(Self.footprintMB()) МБ")
                } else {
                    log.info("образы", "образ сохранён на iPhone; в containerd на images.img попадёт после выключения ВМ")
                }
                if token.isCancelled || Task.isCancelled {
                    if !hadImageBefore { try? layout.removeImage(reference: stored.reference) }
                    layout.cleanTemporaryFiles()
                    throw CancellationError()
                }
                await MainActor.run {
                    guard let self, self.imageDownloadToken === token else { return }
                    self.imageDownloadTask = nil
                    self.imageDownloadToken = nil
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
                    if self.status.isReady, self.handle.current != nil {
                        self.syncWithDocker(reason: "после скачивания образа")
                    }
                }
            } catch {
                let registryError = error as? RegistryError
                let message = registryError?.description ?? String(describing: error)
                let needsSignIn = registryError?.needsRegistrySignIn ?? false
                let signInTitle = registryError?.signInTitle
                let parsed = RegistryReference.parse(reference)
                let host = parsed.map { RegistryCredentials.host(for: $0.registry) } ?? ""
                let cancelled = token.isCancelled || Self.isCancellationError(error)
                await MainActor.run {
                    guard let self, self.imageDownloadToken === token else { return }
                    self.imageDownloadTask = nil
                    self.imageDownloadToken = nil
                    self.operationBusy = false
                    self.operationStage = ""
                    self.pullProgress = nil
                    if cancelled {
                        self.operationError = nil
                        self.registrySignIn = nil
                        layout.cleanTemporaryFiles()
                        log.info("образы", "скачивание \(reference) отменено")
                        self.refreshLog()
                        return
                    }
                    self.operationError = message
                    if needsSignIn, let signInTitle, !host.isEmpty {
                        let isDockerHub = RegistryCredentials.isDockerHub(host)
                        self.registrySignIn = RegistrySignInPrompt(
                            registry: host,
                            displayHost: isDockerHub ? "docker.io" : host,
                            title: signInTitle,
                            message: message,
                            isDockerHub: isDockerHub
                        )
                    }
                    log.error("образы", "скачивание \(reference) не удалось: \(message)")
                }
            }
        }
        imageDownloadTask = task
    }

    /// Отменить текущее скачивание образа. Недокачанные файлы и регистрация
    /// убираются, ошибка «отменено» не показывается, повторное скачивание
    /// работает. UI вызывает по кнопке «Отменить» в баннере прогресса.
    func cancelImageDownload() {
        guard imageDownloadToken != nil || imageDownloadTask != nil else { return }
        imageDownloadToken?.cancel()
        imageDownloadToken = nil
        imageDownloadTask?.cancel()
        imageDownloadTask = nil
        pullDebugPhase = nil
        pullDebugLayers = -1
        operationBusy = false
        operationStage = ""
        pullProgress = nil
        operationError = nil
        registrySignIn = nil
        localStore.layout.cleanTemporaryFiles()
        log.info("образы", "скачивание образа отменено пользователем")
        refreshLog()
    }

    func cancelDownloadImage() {
        cancelImageDownload()
    }

    private nonisolated static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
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

    /// Создать контейнер из локального образа с пробросом порта на телефон
    /// (порт телефона = порт, опубликованный Docker в госте). Контейнер не
    /// запускается: запуск — отдельной кнопкой ▶ у строки контейнера.
    func createContainer(
        image rawImage: String,
        name rawName: String,
        containerPort rawContainerPort: String,
        hostPort rawHostPort: String,
        command rawCommand: String,
        arguments rawArguments: String = "",
        environment rawEnvironment: String = "",
        shmSizeMB rawShmSizeMB: String = "",
        mounts: [ContainerMount] = [],
        ports rawPorts: [PortMapping] = [],
        lanAccess: Bool = false,
        restartPolicy: ContainerRestartPolicy = ContainerRestartPolicy(),
        memoryLimitMB: Int? = nil,
        nanoCpus: Int64? = nil,
        user rawUser: String = "",
        privileged: Bool = false,
        labels: [String: String] = [:],
        groupID: String? = nil,
        logConfig: ContainerLogConfig = ContainerLogConfig(),
        entrypoint rawEntrypoint: String = "",
        hostname rawHostname: String = "",
        workingDir rawWorkingDir: String = "",
        extraHosts rawExtraHosts: [String] = [],
        dns rawDns: [String] = [],
        dnsSearch rawDnsSearch: [String] = [],
        dnsOptions rawDnsOptions: [String] = [],
        capAdd rawCapAdd: [String] = [],
        capDrop rawCapDrop: [String] = [],
        devices rawDevices: [ContainerDevice] = [],
        readonlyRootfs: Bool = false,
        pidsLimit: Int? = nil,
        ulimits rawUlimits: [ContainerUlimit] = [],
        memorySwapMB: Int? = nil,
        cpuShares: Int? = nil,
        stopSignal rawStopSignal: String = "",
        stopTimeout: Int? = nil,
        healthcheck rawHealthcheck: ContainerHealthcheck? = nil,
        initProcess: Bool = false,
        exposedPorts rawExposedPorts: [PortMapping] = [],
        tty: Bool = false,
        ipcMode rawIpcMode: String = "",
        pidMode rawPidMode: String = "",
        networkMode rawNetworkMode: String = ""
    ) {
        guard canLocalOperate else { return }
        let image = rawImage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !image.isEmpty else {
            operationError = "укажите образ, из которого создать контейнер"
            return
        }
        let environment: [String]
        do {
            environment = try ContainerEnvironment.parse(rawEnvironment)
        } catch {
            operationError = String(describing: error)
            return
        }
        let containerPortText = rawContainerPort.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostPortText = rawHostPort.trimmingCharacters(in: .whitespacesAndNewlines)
        var ports = rawPorts
        if ports.isEmpty {
            let containerPort = Int(containerPortText)
            let hostPort = Int(hostPortText)
            if containerPortText.isEmpty != hostPortText.isEmpty {
                operationError = "для проброса порта укажите оба порта: контейнера и телефона"
                return
            }
            if let containerPort, containerPort < 1 || containerPort > 65535 {
                operationError = "порт контейнера должен быть от 1 до 65535"
                return
            }
            if containerPort == nil && hostPort != nil {
                operationError = "для проброса порта укажите оба порта"
                return
            }
            if let containerPort {
                ports = [PortMapping(hostPort: hostPort, containerPort: containerPort, protocol: "tcp")]
            }
        }
        if let error = ContainerPortRules.validationError(
            ports: ports,
            reservedPorts: Self.reservedHostPorts(),
            reservedDescription: Self.reservedHostPortsDescription()
        ) {
            operationError = error
            return
        }
        let cleanMounts = mounts.map { mount in
            ContainerMount(
                volumeName: mount.volumeName.trimmingCharacters(in: .whitespacesAndNewlines),
                containerPath: mount.containerPath.trimmingCharacters(in: .whitespacesAndNewlines),
                readOnly: mount.readOnly
            )
        }
        if let error = Self.mountsValidationError(cleanMounts) {
            operationError = error
            return
        }
        if let memoryLimitMB, memoryLimitMB < 16 || memoryLimitMB > 65_536 {
            operationError = "лимит памяти должен быть от 16 до 65536 МБ"
            return
        }
        if let nanoCpus, nanoCpus < 1_000_000 || nanoCpus > 16_000_000_000 {
            operationError = "лимит процессора должен быть от 0.001 до 16 CPU"
            return
        }
        let cleanUser = rawUser.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanUser.contains(where: { $0.isWhitespace }) {
            operationError = "имя пользователя не должно содержать пробелы"
            return
        }
        let cleanLogConfig = ContainerLogConfig(
            driver: logConfig.driver.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "json-file" : logConfig.driver.trimmingCharacters(in: .whitespacesAndNewlines),
            maxSize: logConfig.maxSize?.trimmingCharacters(in: .whitespacesAndNewlines),
            maxFile: logConfig.maxFile
        )
        if let maxFile = cleanLogConfig.maxFile, maxFile < 1 || maxFile > 100 {
            operationError = "число файлов журнала должно быть от 1 до 100"
            return
        }
        let entrypointText = rawEntrypoint.trimmingCharacters(in: .whitespacesAndNewlines)
        var entrypoint: [String]?
        if !entrypointText.isEmpty {
            do {
                entrypoint = try ContainerCommandLine.parse(entrypointText)
            } catch {
                operationError = String(describing: error)
                return
            }
        }
        let cleanHostname = rawHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanWorkingDir = rawWorkingDir.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanExtraHosts = Self.cleanedRunList(rawExtraHosts)
        let cleanDns = Self.cleanedRunList(rawDns)
        let cleanDnsSearch = Self.cleanedRunList(rawDnsSearch)
        let cleanDnsOptions = Self.cleanedRunList(rawDnsOptions)
        let cleanCapAdd = Self.normalizedCapabilityList(rawCapAdd)
        let cleanCapDrop = Self.normalizedCapabilityList(rawCapDrop)
        let cleanDevices = rawDevices.map { device in
            let target = device.containerPath?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ContainerDevice(
                hostPath: device.hostPath.trimmingCharacters(in: .whitespacesAndNewlines),
                containerPath: (target?.isEmpty ?? true) ? nil : target,
                permissions: device.permissions.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            )
        }
        let cleanUlimits = rawUlimits.map { limit in
            ContainerUlimit(
                name: limit.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                soft: limit.soft,
                hard: limit.hard
            )
        }
        let cleanStopSignal = rawStopSignal.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedStopSignal = cleanStopSignal.isEmpty
            ? nil : (ContainerRunRules.normalizedSignal(cleanStopSignal) ?? cleanStopSignal)
        let cleanHealthcheck = Self.normalizedHealthcheck(rawHealthcheck)
        let cleanExposedPorts = rawExposedPorts.map { mapping in
            let proto = mapping.protocol.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return PortMapping(
                hostPort: mapping.hostPort,
                containerPort: mapping.containerPort,
                protocol: proto.isEmpty ? "tcp" : proto
            )
        }
        if let error = ContainerRunRules.exposeValidationError(cleanExposedPorts) {
            operationError = error
            return
        }
        let cleanIpcMode = rawIpcMode.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPidMode = rawPidMode.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNetworkMode = rawNetworkMode.trimmingCharacters(in: .whitespacesAndNewlines)
        let flagErrors = ContainerRunRules.unsupportedFlagErrors(
            ipcMode: cleanIpcMode,
            pidMode: cleanPidMode,
            networkMode: cleanNetworkMode,
            groupID: groupID
        )
        if !flagErrors.isEmpty {
            operationError = flagErrors.joined(separator: "; ")
            return
        }
        if let error = ContainerRunRules.validationError(
            entrypoint: entrypoint,
            hostname: cleanHostname.isEmpty ? nil : cleanHostname,
            workingDir: cleanWorkingDir.isEmpty ? nil : cleanWorkingDir,
            extraHosts: cleanExtraHosts,
            dns: cleanDns,
            dnsSearch: cleanDnsSearch,
            dnsOptions: cleanDnsOptions,
            capAdd: cleanCapAdd,
            capDrop: cleanCapDrop,
            devices: cleanDevices,
            pidsLimit: pidsLimit,
            ulimits: cleanUlimits,
            memoryLimitMB: memoryLimitMB,
            memorySwapMB: memorySwapMB,
            cpuShares: cpuShares,
            stopSignal: normalizedStopSignal,
            stopTimeout: stopTimeout,
            healthcheck: cleanHealthcheck,
            ipcMode: cleanIpcMode,
            pidMode: cleanPidMode,
            networkMode: cleanNetworkMode,
            groupID: groupID
        ) {
            operationError = error
            return
        }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = name.isEmpty
            ? "\(SteadConfig.Naming.temporaryContainerPrefix)\(String(UUID().uuidString.prefix(6)).lowercased())"
            : name
        let shmText = rawShmSizeMB.trimmingCharacters(in: .whitespacesAndNewlines)
        var shmSizeBytes: Int64?
        if !shmText.isEmpty {
            guard let megabytes = Int(shmText), megabytes >= 1, megabytes <= 4096 else {
                operationError = "размер /dev/shm должен быть целым числом мегабайт от 1 до 4096"
                return
            }
            shmSizeBytes = Int64(megabytes) * 1_048_576
        }
        let command: [String]
        let arguments: [String]
        do {
            command = try ContainerCommandLine.parse(rawCommand)
            arguments = try ContainerCommandLine.parse(rawArguments)
        } catch {
            operationError = String(describing: error)
            return
        }
        if let existing = localContainers.first(where: { $0.name == displayName }) {
            operationError = "контейнер с именем «\(existing.displayName)» уже есть"
            return
        }
        let container = LocalContainer(
            name: displayName,
            imageReference: image,
            command: command,
            arguments: arguments,
            environment: environment,
            shmSizeBytes: shmSizeBytes,
            state: .pending,
            mounts: cleanMounts,
            ports: ports,
            lanAccess: lanAccess,
            restartPolicy: restartPolicy,
            memoryLimitMB: memoryLimitMB,
            nanoCpus: nanoCpus,
            user: cleanUser,
            privileged: privileged,
            labels: labels,
            groupID: groupID,
            logConfig: cleanLogConfig,
            entrypoint: entrypoint,
            hostname: cleanHostname.isEmpty ? nil : cleanHostname,
            workingDir: cleanWorkingDir.isEmpty ? nil : cleanWorkingDir,
            extraHosts: cleanExtraHosts,
            dns: cleanDns,
            dnsSearch: cleanDnsSearch,
            dnsOptions: cleanDnsOptions,
            capAdd: cleanCapAdd,
            capDrop: cleanCapDrop,
            devices: cleanDevices,
            readonlyRootfs: readonlyRootfs,
            pidsLimit: pidsLimit,
            ulimits: cleanUlimits,
            memorySwapMB: memorySwapMB,
            cpuShares: cpuShares,
            stopSignal: normalizedStopSignal,
            stopTimeout: stopTimeout,
            healthcheck: cleanHealthcheck,
            initProcess: initProcess,
            exposedPorts: cleanExposedPorts,
            tty: tty,
            ipcMode: cleanIpcMode.isEmpty ? nil : cleanIpcMode,
            pidMode: cleanPidMode.isEmpty ? nil : cleanPidMode,
            networkMode: cleanNetworkMode.isEmpty ? nil : cleanNetworkMode
        )
        var listSnapshot: [LocalContainer] = []
        do {
            var list = (try? localStore.containers()) ?? []
            list.append(container)
            try localStore.saveContainers(list)
            localContainers = list
            listSnapshot = list
        } catch {
            let message = String(describing: error)
            operationError = message
            log.error("контейнеры", "контейнер \(displayName) не сохранился на iPhone: \(message)")
            return
        }
        operationError = nil
        let portSummary = ports.map { mapping in
            let host = mapping.hostPort.map(String.init) ?? "—"
            return "\(mapping.containerPort)/\(mapping.protocol)→\(host)"
        }.joined(separator: ", ")
        let conflictMessages = ContainerPortRules.conflicts(
            ports: ports,
            against: listSnapshot.filter { $0.id != container.id }.map {
                (id: $0.id, name: $0.displayName, ports: $0.ports)
            }
        )
        log.debug(
            "контейнеры",
            "контейнер создан на iPhone: \(displayName), образ \(image), команда \(command.isEmpty ? "по умолчанию" : command.joined(separator: " ")), аргументы \(arguments.isEmpty ? "—" : arguments.joined(separator: " ")), порты \(portSummary.isEmpty ? "—" : portSummary), сеть \(lanAccess ? "LAN и iPhone" : "только iPhone"), перезапуск \(restartPolicy.mode.rawValue)\(restartPolicy.mode == .onFailure ? ":\(restartPolicy.maxRetries)" : ""), лимит памяти \(memoryLimitMB.map { "\($0) МБ" } ?? "—"), CPU \(nanoCpus.map { String(format: "%.2f", Double($0) / 1_000_000_000) } ?? "—"), томов \(cleanMounts.count)"
        )
        for message in conflictMessages {
            log.warn("контейнеры", "\(displayName): \(message) — одновременно запустить оба контейнера нельзя")
        }
        refreshLog()
        if status.isReady, handle.current != nil {
            syncWithDocker(reason: "после создания контейнера")
        } else {
            log.debug("контейнеры", "ВМ выключена — контейнер \(displayName) создастся в Docker при включении ВМ и останется остановленным")
        }
    }

    /// Служебные порты телефона, которые нельзя публиковать контейнерам.
    nonisolated static func reservedHostPorts() -> Set<Int> {
        var result: Set<Int> = [
            Int(SteadConfig.Ports.hostDocker),
            Int(SteadConfig.Ports.hostMonitor),
            Int(SteadConfig.Ports.hostControl),
        ]
        result.formUnion(SteadConfig.Ports.reserved.map(Int.init))
        return result
    }

    nonisolated static func reservedHostPortsDescription() -> String {
        "\(SteadConfig.Ports.reservedRange), \(SteadConfig.Ports.hostDocker)–\(SteadConfig.Ports.hostControl)"
    }

    nonisolated static func mountsValidationError(_ mounts: [ContainerMount]) -> String? {
        var seen = Set<String>()
        for mount in mounts {
            guard !mount.volumeName.isEmpty else { return "укажите имя тома для монтирования" }
            if mount.volumeName == "." || mount.volumeName == ".."
                || mount.volumeName.contains("/") || mount.volumeName.contains("\\")
                || mount.volumeName.contains(where: { $0.isWhitespace }) {
                return "недопустимое имя тома «\(mount.volumeName)»"
            }
            guard mount.containerPath.hasPrefix("/"), mount.containerPath.count > 1 else {
                return "путь в контейнере должен быть абсолютным: «\(mount.containerPath)»"
            }
            let cleaned = (mount.containerPath as NSString).standardizingPath
            if cleaned == "/etc/hosts" || cleaned == "/etc/hostname" || cleaned == "/etc/resolv.conf" {
                return "путь \(cleaned) занят системным файлом контейнера"
            }
            if !seen.insert(cleaned).inserted {
                return "путь \(cleaned) смонтирован дважды"
            }
        }
        return nil
    }

    nonisolated static func cleanedRunList(_ values: [String]) -> [String] {
        values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    nonisolated static func normalizedCapabilityList(_ values: [String]) -> [String] {
        cleanedRunList(values).map { raw in
            guard let name = ContainerRunRules.normalizedCapability(raw) else { return raw }
            return name == "ALL" ? "ALL" : "CAP_" + name
        }
    }

    nonisolated static func normalizedHealthcheck(_ healthcheck: ContainerHealthcheck?) -> ContainerHealthcheck? {
        guard var check = healthcheck else { return nil }
        check.test = check.test.map { part in
            part.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let first = check.test.first, !first.isEmpty {
            check.test[0] = first.uppercased()
        }
        if check.isDisabled {
            check.test = ["NONE"]
            return check
        }
        return check
    }

    nonisolated static func normalizeRunOptions(_ container: inout LocalContainer) {
        if let hostname = container.hostname?.trimmingCharacters(in: .whitespacesAndNewlines) {
            container.hostname = hostname.isEmpty ? nil : hostname
        }
        if let workingDir = container.workingDir?.trimmingCharacters(in: .whitespacesAndNewlines) {
            container.workingDir = workingDir.isEmpty ? nil : workingDir
        }
        if let entrypoint = container.entrypoint, entrypoint.isEmpty {
            container.entrypoint = nil
        }
        container.extraHosts = cleanedRunList(container.extraHosts)
        container.dns = cleanedRunList(container.dns)
        container.dnsSearch = cleanedRunList(container.dnsSearch)
        container.dnsOptions = cleanedRunList(container.dnsOptions)
        container.capAdd = normalizedCapabilityList(container.capAdd)
        container.capDrop = normalizedCapabilityList(container.capDrop)
        container.devices = container.devices.map { device in
            let target = device.containerPath?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ContainerDevice(
                hostPath: device.hostPath.trimmingCharacters(in: .whitespacesAndNewlines),
                containerPath: (target?.isEmpty ?? true) ? nil : target,
                permissions: device.permissions.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            )
        }
        container.ulimits = container.ulimits.map { limit in
            ContainerUlimit(
                name: limit.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                soft: limit.soft,
                hard: limit.hard
            )
        }
        if let signal = container.stopSignal?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if signal.isEmpty {
                container.stopSignal = nil
            } else {
                container.stopSignal = ContainerRunRules.normalizedSignal(signal) ?? signal
            }
        }
        container.healthcheck = normalizedHealthcheck(container.healthcheck)
        container.exposedPorts = container.exposedPorts.map { mapping in
            let proto = mapping.protocol.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return PortMapping(
                hostPort: mapping.hostPort,
                containerPort: mapping.containerPort,
                protocol: proto.isEmpty ? "tcp" : proto
            )
        }
        if let ipc = container.ipcMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            container.ipcMode = ipc.isEmpty ? nil : ipc
        }
        if let pid = container.pidMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            container.pidMode = pid.isEmpty ? nil : pid
        }
        if let network = container.networkMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            container.networkMode = network.isEmpty ? nil : network
        }
    }

    nonisolated static func runOptionsValidationError(_ container: LocalContainer) -> String? {
        ContainerRunRules.validationError(
            entrypoint: container.entrypoint,
            hostname: container.hostname,
            workingDir: container.workingDir,
            extraHosts: container.extraHosts,
            dns: container.dns,
            dnsSearch: container.dnsSearch,
            dnsOptions: container.dnsOptions,
            capAdd: container.capAdd,
            capDrop: container.capDrop,
            devices: container.devices,
            pidsLimit: container.pidsLimit,
            ulimits: container.ulimits,
            memoryLimitMB: container.memoryLimitMB,
            memorySwapMB: container.memorySwapMB,
            cpuShares: container.cpuShares,
            stopSignal: container.stopSignal,
            stopTimeout: container.stopTimeout,
            healthcheck: container.healthcheck,
            ipcMode: container.ipcMode,
            pidMode: container.pidMode,
            networkMode: container.networkMode,
            groupID: container.groupID
        )
    }

    /// Конфликты опубликованных портов с другими локальными контейнерами —
    /// для предупреждения в интерфейсе (создать можно, запустить вместе — нет).
    func portConflicts(forPorts ports: [PortMapping], excludingLocalID: String? = nil) -> [String] {
        ContainerPortRules.conflicts(
            ports: ports,
            against: localContainers.map { (id: $0.id, name: $0.displayName, ports: $0.ports) },
            excludingID: excludingLocalID
        )
    }

    /// Запустить контейнер. Если движок выключен, сначала включить ВМ, затем
    /// создать недостающие контейнеры и запустить выбранный.
    func startContainer(_ row: ContainerRow) {
        guard canStartContainer(row) else { return }
        operationError = nil
        let attempt = UUID()
        startAttemptIDs[row.id] = attempt
        startingContainerIDs.insert(row.id)
        if status.isReady, handle.current != nil {
            if let dockerID = row.dockerID {
                performStartContainer(row: row, dockerID: dockerID, attempt: attempt)
            } else if let localID = row.localID {
                pendingStartContainerID = localID
                pendingStartRowID = row.id
                log.debug("контейнеры", "запуск контейнера \(row.displayName): контейнер ещё не создан в Docker — синхронизирую")
                refreshLog()
                syncWithDocker(reason: "перед запуском контейнера", onlyContainerID: localID)
            } else {
                clearStartTracking(for: row.id)
                let message = "у контейнера \(row.displayName) нет идентификатора в Docker"
                operationError = message
                log.error("контейнеры", message)
                refreshLog()
            }
            return
        }
        guard let key = row.localID ?? row.dockerID else {
            clearStartTracking(for: row.id)
            let message = "у контейнера \(row.displayName) нет локальной записи — включите ВМ вручную"
            operationError = message
            log.error("контейнеры", message)
            refreshLog()
            return
        }
        pendingStartContainerID = key
        pendingStartRowID = row.id
        log.debug("контейнеры", "запуск контейнера \(row.displayName): движок выключен — сначала включаю ВМ")
        refreshLog()
        startEngineIfNeeded()
    }

    /// Пометить запуск как отложенный (ждёт Docker/ВМ) и сразу показать его
    /// стартующим в UI.
    private func setPendingStart(_ key: String, rowID: String) {
        pendingStartContainerID = key
        pendingStartRowID = rowID
        if startAttemptIDs[rowID] == nil {
            startAttemptIDs[rowID] = UUID()
        }
        startingContainerIDs.insert(rowID)
    }

    /// Снять признаки запуска строки (attempt и лампу), не трогая другие строки.
    private func clearStartTracking(for rowID: String) {
        startAttemptIDs.removeValue(forKey: rowID)
        startingContainerIDs.remove(rowID)
        if pendingStartRowID == rowID {
            pendingStartContainerID = nil
            pendingStartRowID = nil
        }
    }

    private func clearAllStartTracking() {
        pendingStartContainerID = nil
        pendingStartRowID = nil
        startAttemptIDs.removeAll()
        startingContainerIDs.removeAll()
    }

    /// Остановить контейнер; если после этого не осталось запущенных
    /// контейнеров — выключить ВМ.
    func stopContainer(_ row: ContainerRow) {
        guard canStopContainer(row) else { return }
        operationError = nil
        if isStartingContainer(row) {
            cancelStartingContainer(row)
            if !row.isRunning { return }
            // Контейнер уже успел стать running, но запуск ещё числился
            // идущим — отменяем отметку и штатно останавливаем ниже.
        }
        guard let dockerID = row.dockerID else {
            operationError = "у контейнера \(row.displayName) нет идентификатора в Docker"
            return
        }
        operationBusy = true
        operationStage = "останавливаю контейнер \(row.displayName)"
        let client = dockerClient
        let log = self.log
        let store = localStore
        let localID = row.localID
        log.debug("контейнеры", "остановка контейнера \(row.displayName)")
        refreshLog()
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await client.stopContainer(id: dockerID, timeoutSeconds: 5)
                // Свежий список нужен, чтобы понять, остался ли хоть один
                // запущенный контейнер; ошибка чтения не выключает ВМ.
                let anyRunning: Bool?
                do {
                    let list = try await client.listContainers(all: true)
                    anyRunning = list.contains { $0.isRunning }
                } catch {
                    anyRunning = nil
                    log.warn("контейнеры", "список Docker после остановки \(row.displayName) не прочитался: \(error)")
                }
                if let localID {
                    Self.updateLocalContainer(localID, in: store) { container in
                        container.state = .exited
                        container.error = nil
                        if container.dockerID == nil { container.dockerID = dockerID }
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    self.operationBusy = false
                    self.operationStage = ""
                    self.loadLocalState()
                    log.debug("контейнеры", "контейнер \(row.displayName) остановлен")
                    self.refreshLog()
                    if anyRunning == false {
                        log.info("engine", "остановлен последний контейнер — выключаю ВМ")
                        self.refreshLog()
                        self.stopEngine(reason: "остановлен последний контейнер")
                    } else {
                        self.refreshDocker(reason: "после остановки контейнера")
                    }
                }
            } catch {
                let message = String(describing: error)
                if let localID {
                    Self.updateLocalContainer(localID, in: store) { container in
                        container.error = message
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    self.operationBusy = false
                    self.operationStage = ""
                    self.operationError = message
                    self.loadLocalState()
                    log.error("контейнеры", "контейнер \(row.displayName) не остановился: \(message)")
                    self.refreshLog()
                }
            }
        }
    }

    /// Отменить запуск контейнера кнопкой «Остановить», пока он ещё
    /// стартует: снять из очереди, убрать отметку «стартует» и сделать так,
    /// чтобы `performStartContainer` уже не смог его запустить или
    /// перезаписать состояние. Если Docker успел запустить контейнер,
    /// `performStartContainer` сам остановит его (см. проверку attempt).
    private func cancelStartingContainer(_ row: ContainerRow) {
        if pendingStartRowID == row.id
            || pendingStartContainerID == row.localID
            || pendingStartContainerID == row.dockerID
            || pendingStartContainerID == row.id {
            pendingStartContainerID = nil
            pendingStartRowID = nil
        }
        startAttemptIDs.removeValue(forKey: row.id)
        startingContainerIDs.remove(row.id)
        if let localID = row.localID {
            Self.updateLocalContainer(localID, in: localStore) { container in
                if container.state != .running {
                    container.state = .exited
                }
                container.error = nil
            }
        }
        operationError = nil
        log.debug("контейнеры", "запуск контейнера \(row.displayName) отменён")
        loadLocalState()
        refreshLog()
    }

    private func performStartContainer(row: ContainerRow, dockerID: String, attempt: UUID) {
        guard startAttemptIDs[row.id] == attempt, !dockerSyncing else { return }
        startingContainerIDs.insert(row.id)
        let client = dockerClient
        let log = self.log
        let store = localStore
        let localID = row.localID
        log.debug("контейнеры", "запуск контейнера \(row.displayName) в Docker")
        refreshLog()
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                // Два контейнера на одном порту телефона одновременно
                // запускать нельзя — проверяем до обращения к Docker.
                if let localID, let local = (try? store.containers())?.first(where: { $0.id == localID }) {
                    let containers = (try? await client.listContainers(all: true)) ?? []
                    let occupied = ContainerPortRules.occupiedHostPorts(containers: containers, excludingID: dockerID)
                    if let conflict = ContainerPortRules.startConflict(ports: local.ports, occupied: occupied) {
                        throw ContainerStartError(description: conflict)
                    }
                }
                // Образ мог быть удалён, пока контейнер остался: тогда он
                // скачивается из реестра в guest заново до запуска.
                if !row.image.isEmpty {
                    try await Self.ensureImageInDocker(
                        reference: row.image,
                        client: client,
                        log: log
                    )
                }
                // Запуск могли отменить кнопкой «Остановить», пока качался
                // образ: тогда не стартуем контейнер.
                let stillStarted = await MainActor.run { [weak self] in
                    self?.startAttemptIDs[row.id] == attempt
                }
                if !stillStarted { return }
                try await client.startContainer(id: dockerID)
                // Атомарная проверка после старта: либо фиксируем успех,
                // либо, если запуск отменили/перезапустили, не трогаем
                // состояние новой попытки и останавливаем контейнер.
                let applied = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.startAttemptIDs[row.id] == attempt else { return false }
                    self.startAttemptIDs.removeValue(forKey: row.id)
                    self.startingContainerIDs.remove(row.id)
                    if let localID {
                        Self.updateLocalContainer(localID, in: store) { container in
                            container.dockerID = dockerID
                            container.state = .running
                            container.error = nil
                        }
                    }
                    self.loadLocalState()
                    log.debug("контейнеры", "контейнер \(row.displayName) запущен")
                    self.refreshLog()
                    self.refreshDocker(reason: "после запуска контейнера")
                    return true
                }
                if !applied {
                    let hasNewer = await MainActor.run { [weak self] in
                        self?.startAttemptIDs[row.id] != nil
                    }
                    if !hasNewer {
                        try? await client.stopContainer(id: dockerID, timeoutSeconds: 5)
                        if let localID {
                            Self.updateLocalContainer(localID, in: store) { container in
                                if container.state != .running {
                                    container.state = .exited
                                }
                                container.error = nil
                            }
                        }
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            guard self.startAttemptIDs[row.id] == nil else { return }
                            self.loadLocalState()
                            log.debug("контейнеры", "запуск контейнера \(row.displayName) отменён")
                            self.refreshLog()
                            self.refreshDocker(reason: "после отмены запуска контейнера")
                        }
                    }
                }
            } catch {
                let message = String(describing: error)
                var missing = false
                if case DockerClientError.unexpectedStatus(let code, _) = error, code == 404 {
                    missing = true
                }
                let applied = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.startAttemptIDs[row.id] == attempt else { return false }
                    self.startAttemptIDs.removeValue(forKey: row.id)
                    self.startingContainerIDs.remove(row.id)
                    if let localID {
                        Self.updateLocalContainer(localID, in: store) { container in
                            container.error = message
                            if missing {
                                container.state = .pending
                                container.dockerID = nil
                            }
                        }
                    }
                    self.operationError = message
                    if missing, let localID {
                        self.setPendingStart(localID, rowID: row.id)
                    }
                    self.loadLocalState()
                    log.error("контейнеры", "контейнер \(row.displayName) не запустился: \(message)")
                    self.refreshLog()
                    if missing, let localID {
                        self.syncWithDocker(
                            reason: "контейнер не найден в Docker — ищу по имени",
                            onlyContainerID: localID
                        )
                    }
                    return true
                }
                if !applied {
                    // Запуск отменён — ошибку отмены не показываем и
                    // оставляем контейнер в спокойном состоянии.
                    let hasNewer = await MainActor.run { [weak self] in
                        self?.startAttemptIDs[row.id] != nil
                    }
                    if !hasNewer {
                        if let localID {
                            Self.updateLocalContainer(localID, in: store) { container in
                                if container.state != .running {
                                    container.state = .exited
                                }
                                container.error = nil
                            }
                        }
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            guard self.startAttemptIDs[row.id] == nil else { return }
                            self.operationError = nil
                            self.loadLocalState()
                            self.refreshLog()
                        }
                    }
                }
            }
        }
    }

    /// Отложенный запуск контейнера после синхронизации с Docker.
    private func continuePendingStartIfNeeded() {
        guard let key = pendingStartContainerID else { return }
        guard status.isReady, handle.current != nil else { return }
        guard !busy, !dockerSyncing, !operationBusy else { return }
        let pendingRowID = pendingStartRowID
        pendingStartContainerID = nil
        pendingStartRowID = nil
        guard let row = containerRows.first(where: {
            $0.localID == key || $0.dockerID == key || $0.id == key
                || (pendingRowID != nil && $0.id == pendingRowID!)
        }) else {
            if let pendingRowID {
                clearStartTracking(for: pendingRowID)
            } else {
                startAttemptIDs.removeValue(forKey: key)
                startingContainerIDs.remove(key)
            }
            let message = "контейнер для отложенного запуска не найден"
            operationError = message
            log.error("контейнеры", message)
            refreshLog()
            return
        }
        guard !row.isRunning else {
            clearStartTracking(for: row.id)
            log.debug("контейнеры", "контейнер \(row.displayName) уже запущен")
            refreshLog()
            return
        }
        guard let dockerID = row.dockerID else {
            clearStartTracking(for: row.id)
            let message = row.error ?? "контейнер \(row.displayName) не создан в Docker"
            operationError = message
            log.error("контейнеры", "запуск контейнера \(row.displayName) не выполнен: \(message)")
            refreshLog()
            return
        }
        let attempt = startAttemptIDs[row.id] ?? UUID()
        startAttemptIDs[row.id] = attempt
        startingContainerIDs.insert(row.id)
        performStartContainer(row: row, dockerID: dockerID, attempt: attempt)
    }

    private func failPendingStart(_ reason: String) {
        guard let key = pendingStartContainerID else { return }
        let pendingRowID = pendingStartRowID
        pendingStartContainerID = nil
        pendingStartRowID = nil
        if let pendingRowID {
            startAttemptIDs.removeValue(forKey: pendingRowID)
            startingContainerIDs.remove(pendingRowID)
        } else {
            startAttemptIDs.removeValue(forKey: key)
            startingContainerIDs.remove(key)
        }
        operationError = reason
        let name = localContainers.first { $0.id == key || $0.dockerID == key }?.displayName ?? key
        log.error("контейнеры", "запуск контейнера \(name) не выполнен: \(reason)")
        refreshLog()
    }

    private nonisolated static func updateLocalContainer(
        _ localID: String,
        in store: LocalStore,
        _ body: (inout LocalContainer) -> Void
    ) {
        guard var list = try? store.containers(),
              let index = list.firstIndex(where: { $0.id == localID }) else { return }
        body(&list[index])
        try? store.saveContainers(list)
    }

    private nonisolated static func containerUsesImage(
        _ container: DockerContainer,
        reference: String,
        dockerID: String?
    ) -> Bool {
        if let dockerID, !dockerID.isEmpty, container.image == dockerID { return true }
        return ImageName.same(container.image, reference)
    }

    private nonisolated static func markLocalContainerStopped(dockerID: String, in store: LocalStore) {
        guard var list = try? store.containers() else { return }
        var changed = false
        for index in list.indices where list[index].dockerID == dockerID {
            if list[index].state == .running {
                list[index].state = .exited
                changed = true
            }
            list[index].error = nil
        }
        if changed { try? store.saveContainers(list) }
    }

    /// Удалить образ: из хранилища iPhone и/или из Docker. Если Docker
    /// выключен, удаление из Docker ставится в очередь и выполняется при
    /// включении ВМ. Контейнер, созданный из образа, не мешает удалению: если
    /// он запущен, он останавливается, его запись и снапшот остаются в
    /// containerd, а при следующем запуске недостающий образ скачается заново.
    /// Удалить образ по имени (обёртка для UI и кнопки «Удалить выбранное»):
    /// ищет строку образа и вызывает то же удаление, что и у строки. `nil` —
    /// успех, иначе текст ошибки.
    @discardableResult
    func removeImage(reference raw: String) async -> String? {
        let reference = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reference.isEmpty else { return "не указан образ" }
        guard !operationBusy else { return "Дождитесь завершения текущей операции" }
        guard let row = imageRows.first(where: { image in
            ImageName.same(image.reference, reference)
                || image.reference == reference
                || image.id == reference
        }) else {
            return "Образ «\(reference)» не найден"
        }
        return await removeImageRow(row)
    }

    /// Удалить образ: из хранилища iPhone и/или из Docker. Если Docker
    /// выключен, удаление из Docker ставится в очередь и выполняется при
    /// включении ВМ. Контейнер, созданный из образа, не мешает удалению: если
    /// он запущен, он останавливается, его запись и снапшот остаются в
    /// containerd, а при следующем запуске недостающий образ скачается заново.
    func deleteImageRow(_ row: ImageRow) {
        guard !operationBusy else { return }
        Task { [weak self] in
            guard let self else { return }
            _ = await self.removeImageRow(row)
        }
    }

    @discardableResult
    private func removeImageRow(_ row: ImageRow) async -> String? {
        guard !operationBusy else { return "Дождитесь завершения текущей операции" }
        operationError = nil
        let name = row.reference
        let dockerReady = status.isReady && handle.current != nil
        if dockerReady {
            operationBusy = true
            operationStage = "удаляю образ \(name)"
            let client = dockerClient
            let log = self.log
            let store = localStore
            let knownDockerID = row.dockerID
            log.info("образы", "удаляю образ (iPhone и Docker): \(name)")
            do {
                // Если список Docker устарел или образа не было в нём,
                // всё равно проверяем Docker по имени: удаление должно
                // убрать образ из обоих мест.
                var dockerID = knownDockerID
                if dockerID == nil {
                    dockerID = try await client.findImage(reference: name)?.id
                }
                // Запущенные контейнеры из удаляемого образа сначала
                // останавливаются: контейнер остаётся в списке, но не
                // работает с образом, которого больше не будет.
                let containers = try await client.listContainers(all: true)
                for container in containers where container.isRunning
                    && Self.containerUsesImage(container, reference: name, dockerID: dockerID) {
                    log.info("образы", "останавливаю контейнер \(container.displayName) перед удалением образа \(name)")
                    try await client.stopContainer(id: container.id, timeoutSeconds: 5)
                    Self.markLocalContainerStopped(dockerID: container.id, in: store)
                }
                if let dockerID {
                    try await client.removeImage(id: dockerID)
                }
                // iPhone всегда убирает образ у себя: при включённой ВМ
                // образ удаляют и ВМ, и локальное хранилище iPhone.
                try store.removeImage(reference: name)
                operationBusy = false
                operationStage = ""
                loadLocalState()
                log.info("образы", "образ удалён: \(name)")
                refreshLog()
                refreshDocker(reason: "после удаления образа")
                syncWithDocker(reason: "после удаления образа")
                return nil
            } catch {
                let message = String(describing: error)
                operationBusy = false
                operationStage = ""
                operationError = message
                log.error("образы", "удаление \(name) не удалось: \(message)")
                refreshLog()
                return message
            }
        }
        if row.inStore {
            do {
                try localStore.removeImage(reference: row.reference)
                log.info("образы", "образ удалён с iPhone: \(name)")
            } catch {
                let message = String(describing: error)
                operationError = message
                log.error("образы", "удаление \(name) не удалось: \(message)")
                return message
            }
        }
        enqueuePendingDelete(imageReference: name)
        // ВМ выключена: убираем образ и его блобы/снапшоты из containerd на
        // images.img силами iPhone, не запуская гостя. Список удаления
        // передаём явно: образы, скачанные гостем из реестра, в OCI-раскладе
        // iPhone не значатся и должны сохраняться до явного удаления.
        let pendingRemovals = (try? localStore.pendingDeletes())?.imageReferences ?? []
        operationBusy = true
        operationStage = "убираю образ с диска iPhone"
        let layout = localStore.layout
        let paths = self.paths
        let vmOffline = !dockerReady
        let logRef = log
        var failure: String?
        if vmOffline {
            do {
                let syncReport = try await Task.detached(priority: .userInitiated) {
                    try ContainerdStore.sync(
                        imagesDisk: paths.imagesDisk,
                        layout: layout,
                        removing: pendingRemovals,
                        log: { message in logRef.info("образы", message) }
                    )
                }.value
                logRef.info("образы", "образ убран и из containerd на images.img: удалено образов \(syncReport.removedImages.count), блобов \(syncReport.removedContent.count), снапшотов \(syncReport.removedSnapshots.count)")
            } catch {
                failure = String(describing: error)
            }
        }
        operationBusy = false
        operationStage = ""
        if let failure {
            operationError = failure
            log.error("образы", "удаление \(name) с диска iPhone не удалось: \(failure)")
        }
        if let dockerID = row.dockerID {
            dockerImages.removeAll { $0.id == dockerID }
        }
        dockerImages.removeAll { image in
            image.references.contains { ImageName.same($0, row.reference) }
        }
        loadLocalState()
        refreshLog()
        return failure
    }

    /// Удалить контейнер: локальную запись и/или контейнер Docker. Без Docker
    /// запись убирается сразу, а удаление в Docker ждёт включения ВМ.
    /// `removeVolumes` — удалить и тома контейнера (`v=1` в Docker API).
    func deleteContainerRow(_ row: ContainerRow, removeVolumes: Bool = false) {
        guard !operationBusy else { return }
        operationError = nil
        let displayName = row.displayName
        var groupBefore: String?
        if let localID = row.localID {
            groupBefore = localContainers.first(where: { $0.id == localID })?.groupID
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
            log.debug("контейнеры", "контейнер удалён с iPhone: \(displayName)")
            refreshLog()
            if groupBefore != nil {
                Task { @MainActor [weak self] in await self?.collapseLoneGroups() }
            }
            return
        }
        let dockerReady = status.isReady && handle.current != nil
        if !dockerReady {
            enqueuePendingDelete(containerID: dockerID, removeVolumes: removeVolumes)
            localContainers.removeAll { $0.dockerID == dockerID }
            dockerContainers.removeAll { $0.id == dockerID }
            log.debug("контейнеры", "Docker выключен — удаление контейнера \(displayName) отложено\(removeVolumes ? " вместе с томами" : "")")
            refreshLog()
            if groupBefore != nil {
                Task { @MainActor [weak self] in await self?.collapseLoneGroups() }
            }
            return
        }
        operationBusy = true
        operationStage = "удаляю контейнер \(displayName)"
        let client = dockerClient
        let log = self.log
        log.debug("контейнеры", "удаляю контейнер \(displayName)\(removeVolumes ? " вместе с томами" : "")")
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await client.removeContainer(id: dockerID, force: true, volumes: removeVolumes)
                await MainActor.run {
                    guard let self else { return }
                    self.loadLocalState()
                    self.operationBusy = false
                    self.operationStage = ""
                    self.log.debug("контейнеры", "контейнер удалён: \(displayName)")
                    self.refreshLog()
                    self.refreshDocker(reason: "после удаления контейнера")
                    self.syncWithDocker(reason: "после удаления контейнера")
                    if self.containerGroups.contains(where: { group in
                        self.containers(inGroup: group.name).count <= 1
                    }) {
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            await self.waitForEngineIdle(timeout: 120)
                            await self.collapseLoneGroups()
                        }
                    }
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

    /// Фоновое удаление нескольких контейнеров: локальные записи и строки
    /// исчезают сразу, Docker-id ставятся в очередь отложенных удалений,
    /// `removeContainer` идёт параллельно в `TaskGroup` (без `operationBusy`
    /// по одному), в конце один раз обновляется Docker. Возвращает `nil`
    /// или текст ошибок (он же публикуется в `operationError`); при
    /// выключенной ВМ удаление остаётся в очереди до включения.
    @discardableResult
    func deleteContainersInBackground(
        _ rows: [ContainerRow],
        removeVolumes: Bool = false
    ) async -> String? {
        guard !rows.isEmpty else { return nil }
        operationError = nil
        var localIDs = Set<String>()
        var dockerIDs: [String] = []
        var affectedGroups = Set<String>()
        for row in rows {
            clearStartTracking(for: row.id)
            if pendingStartContainerID == row.localID
                || pendingStartContainerID == row.dockerID
                || pendingStartContainerID == row.id {
                pendingStartContainerID = nil
                pendingStartRowID = nil
            }
            startAttemptIDs.removeValue(forKey: row.id)
            startingContainerIDs.remove(row.id)
            if let localID = row.localID { localIDs.insert(localID) }
            if let dockerID = row.dockerID, !dockerIDs.contains(dockerID) {
                dockerIDs.append(dockerID)
            }
        }
        var list = (try? localStore.containers()) ?? localContainers
        for container in list where localIDs.contains(container.id) {
            if let group = container.groupID { affectedGroups.insert(group) }
        }
        list.removeAll { localIDs.contains($0.id) }
        do {
            try localStore.saveContainers(list)
        } catch {
            let message = String(describing: error)
            operationError = message
            log.error("контейнеры", "фоновое удаление не сохранилось на iPhone: \(message)")
            return message
        }
        localContainers = list
        if !dockerIDs.isEmpty {
            let ids = Set(dockerIDs)
            dockerContainers.removeAll { ids.contains($0.id) }
        }
        if !dockerIDs.isEmpty {
            var pending = (try? localStore.pendingDeletes()) ?? PendingDeletes()
            for id in dockerIDs {
                if !pending.containerIDs.contains(id) { pending.containerIDs.append(id) }
                if removeVolumes, !pending.removeVolumes.contains(id) {
                    pending.removeVolumes.append(id)
                }
            }
            do {
                try localStore.savePendingDeletes(pending)
            } catch {
                log.warn("store", "очередь удалений не сохранилась: \(error)")
            }
        }
        refreshLog()

        let dockerReady = status.isReady && handle.current != nil
        guard dockerReady, !dockerIDs.isEmpty else {
            for row in rows {
                log.debug(
                    "контейнеры",
                    dockerReady
                        ? "контейнер удалён с iPhone: \(row.displayName)"
                        : "Docker выключен — удаление контейнера \(row.displayName) отложено\(removeVolumes ? " вместе с томами" : "")"
                )
            }
            if !affectedGroups.isEmpty {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.collapseLoneGroups()
                }
            }
            return nil
        }

        let jobs: [(id: String, name: String)] = dockerIDs.map { id in
            let name = rows.first(where: { $0.dockerID == id })?.displayName ?? String(id.prefix(12))
            return (id, name)
        }
        let client = dockerClient
        let store = localStore
        log.debug("контейнеры", "фоновое удаление: \(jobs.count) контейнер(ов)\(removeVolumes ? " с томами" : "")")
        refreshLog()
        var results: [(id: String, message: String?)] = []
        await withTaskGroup(of: (String, String?).self) { group in
            for job in jobs {
                group.addTask {
                    do {
                        try await client.removeContainer(
                            id: job.id,
                            force: true,
                            volumes: removeVolumes
                        )
                        return (job.id, nil)
                    } catch let error as DockerClientError {
                        if case .unexpectedStatus(let code, _) = error, code == 404 {
                            return (job.id, nil)
                        }
                        return (job.id, error.description)
                    } catch {
                        return (job.id, String(describing: error))
                    }
                }
            }
            for await result in group { results.append((id: result.0, message: result.1)) }
        }

        var jobsPending = (try? store.pendingDeletes()) ?? PendingDeletes()
        var failures: [String] = []
        for result in results {
            let name = jobs.first(where: { $0.id == result.id })?.name ?? String(result.id.prefix(12))
            if let message = result.message {
                failures.append("\(name): \(message)")
                log.error("контейнеры", "удаление \(name) не удалось: \(message)")
            } else {
                jobsPending.containerIDs.removeAll { $0 == result.id }
                jobsPending.removeVolumes.removeAll { $0 == result.id }
                log.debug("контейнеры", "контейнер удалён: \(name)")
            }
        }
        do {
            try store.savePendingDeletes(jobsPending)
        } catch {
            log.warn("store", "очередь удалений не сохранилась: \(error)")
        }
        refreshDocker(reason: "после фонового удаления")
        syncWithDocker(reason: "после фонового удаления")
        let failureText = failures.isEmpty ? nil : failures.joined(separator: "; ")
        if let failureText { operationError = failureText }
        refreshLog()
        if !affectedGroups.isEmpty {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.waitForEngineIdle(timeout: 120)
                await self.collapseLoneGroups()
            }
        }
        return failureText
    }

    private func enqueuePendingDelete(containerID: String? = nil, imageReference: String? = nil, removeVolumes: Bool = false) {
        var pending = (try? localStore.pendingDeletes()) ?? PendingDeletes()
        if let containerID, !pending.containerIDs.contains(containerID) {
            pending.containerIDs.append(containerID)
        }
        if let containerID, removeVolumes, !pending.removeVolumes.contains(containerID) {
            pending.removeVolumes.append(containerID)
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

    private func enqueuePendingRename(containerID: String, name: String) {
        var pending = (try? localStore.pendingDeletes()) ?? PendingDeletes()
        pending.renames.removeAll { $0.containerID == containerID }
        pending.renames.append(PendingRename(containerID: containerID, name: name))
        do {
            try localStore.savePendingDeletes(pending)
        } catch {
            log.warn("store", "очередь переименований не сохранилась: \(error)")
        }
    }

    /// Копия локальной записи контейнера для экрана редактирования: фронт
    /// меняет поля и передаёт её в `editContainer(_:updated:)`.
    func containerDraft(for row: ContainerRow) -> LocalContainer? {
        guard let localID = row.localID else { return nil }
        return localContainers.first { $0.id == localID }
    }

    /// Подхватить контейнер, который есть в Docker, но не имеет локальной
    /// записи (например, старый `containers.json` не прочитался): создаём
    /// запись по `inspect`, чтобы его можно было изменить и удалить из
    /// приложения. Возвращает id локальной записи.
    @discardableResult
    func adoptDockerContainer(_ row: ContainerRow) async -> String? {
        if let localID = row.localID { return localID }
        guard canLocalOperate else {
            operationError = "Дождитесь завершения текущей операции"
            return nil
        }
        guard let dockerID = row.dockerID else {
            operationError = "у контейнера нет идентификатора в Docker"
            return nil
        }
        var local = LocalContainer(
            name: row.displayName,
            imageReference: row.image,
            dockerID: dockerID,
            state: row.isRunning ? .running : .exited
        )
        if status.isReady, handle.current != nil,
           let info = try? await dockerClient.inspectContainer(id: dockerID) {
            if let image = info.config?.image, !image.isEmpty {
                local.imageReference = image
            } else if let image = info.image, !image.isEmpty {
                local.imageReference = image
            }
            if let env = info.config?.env { local.environment = env }
            if let cmd = info.config?.cmd { local.command = cmd }
            if let user = info.config?.user { local.user = user }
            if let labels = info.config?.labels { local.labels = labels }
            if let memory = info.hostConfig?.memory, memory > 0 {
                local.memoryLimitMB = Int(memory / 1_048_576)
            }
            if let nano = info.hostConfig?.nanoCpus, nano > 0 {
                local.nanoCpus = nano
            }
            if let shm = info.hostConfig?.shmSize, shm > 0 {
                local.shmSizeBytes = shm
            }
            if let privileged = info.hostConfig?.privileged {
                local.privileged = privileged
            }
            if let restart = info.hostConfig?.restartPolicy?.name,
               let mode = ContainerRestartMode(rawValue: restart) {
                local.restartPolicy.mode = mode
            }
            if let network = info.hostConfig?.networkMode, network != "default",
               let display = Self.displayGroupName(forNetwork: network),
               !display.isEmpty {
                local.groupID = display
            }
            if let bindings = info.networkSettings?.ports {
                var mappings: [PortMapping] = []
                for (key, values) in bindings {
                    let parts = key.split(separator: "/")
                    guard let port = parts.first.flatMap({ Int($0) }) else { continue }
                    let proto = parts.count > 1 ? String(parts[1]) : "tcp"
                    let host = values.first.flatMap { $0.hostPort }.flatMap { Int($0) }
                    mappings.append(PortMapping(hostPort: host, containerPort: port, protocol: proto))
                }
                mappings.sort { $0.containerPort < $1.containerPort }
                if !mappings.isEmpty { local.ports = mappings }
            }
        }
        do {
            var list = (try? localStore.containers()) ?? []
            if !list.contains(where: { $0.id == local.id }) { list.append(local) }
            try localStore.saveContainers(list)
        } catch {
            operationError = String(describing: error)
            return nil
        }
        loadLocalState()
        log.debug("контейнеры", "контейнер \(local.displayName) подхвачен из Docker в настройки приложения")
        refreshLog()
        return local.id
    }

    /// Изменить настройки контейнера (образ, команда, порты, тома, лимиты,
    /// перезапуск, сеть, метки, журнал). Тома не удаляются: при включённой ВМ
    /// старый контейнер снимается без `v=1` и создаётся заново с тем же именем
    /// и теми же томами; при выключенной — пересоздание откладывается до
    /// включения ВМ. Запущенный ранее контейнер запускается снова.
    func editContainer(_ row: ContainerRow, updated rawUpdated: LocalContainer) {
        guard canLocalOperate else { return }
        guard let localID = row.localID,
              let original = localContainers.first(where: { $0.id == localID }) else {
            operationError = "изменить можно только контейнер, созданный в приложении"
            return
        }
        var updated = rawUpdated
        updated.id = original.id
        updated.createdAt = original.createdAt
        updated.name = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !updated.name.isEmpty else {
            operationError = "укажите имя контейнера"
            return
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard updated.name.count <= 64, updated.name.rangeOfCharacter(from: allowed.inverted) == nil,
              updated.name.first != "-" && updated.name.first != "." else {
            operationError = "имя контейнера может содержать латинские буквы, цифры, «_», «.» и «-» и не начинаться с «-» или «.»"
            return
        }
        if let clash = localContainers.first(where: { $0.name == updated.name && $0.id != localID }) {
            operationError = "контейнер с именем «\(clash.displayName)» уже есть"
            return
        }
        updated.imageReference = updated.imageReference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !updated.imageReference.isEmpty else {
            operationError = "укажите образ, из которого создать контейнер"
            return
        }
        let effectivePorts = updated.ports
        if let error = ContainerPortRules.validationError(
            ports: effectivePorts,
            reservedPorts: Self.reservedHostPorts(),
            reservedDescription: Self.reservedHostPortsDescription()
        ) {
            operationError = error
            return
        }
        updated.mounts = updated.mounts.map { mount in
            ContainerMount(
                volumeName: mount.volumeName.trimmingCharacters(in: .whitespacesAndNewlines),
                containerPath: mount.containerPath.trimmingCharacters(in: .whitespacesAndNewlines),
                readOnly: mount.readOnly
            )
        }
        if let error = Self.mountsValidationError(updated.mounts) {
            operationError = error
            return
        }
        if let memory = updated.memoryLimitMB, memory < 16 || memory > 65_536 {
            operationError = "лимит памяти должен быть от 16 до 65536 МБ"
            return
        }
        if let nano = updated.nanoCpus, nano < 1_000_000 || nano > 16_000_000_000 {
            operationError = "лимит процессора должен быть от 0.001 до 16 CPU"
            return
        }
        updated.user = updated.user.trimmingCharacters(in: .whitespacesAndNewlines)
        if updated.user.contains(where: { $0.isWhitespace }) {
            operationError = "имя пользователя не должно содержать пробелы"
            return
        }
        if let shm = updated.shmSizeBytes, shm < 1_048_576 || shm > 4_294_967_296 {
            operationError = "размер /dev/shm должен быть от 1 до 4096 МБ"
            return
        }
        if let maxFile = updated.logConfig.maxFile, maxFile < 1 || maxFile > 100 {
            operationError = "число файлов журнала должно быть от 1 до 100"
            return
        }
        updated.logConfig.driver = updated.logConfig.driver.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "json-file" : updated.logConfig.driver.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.restartPolicy.maxRetries = max(0, updated.restartPolicy.maxRetries)
        Self.normalizeRunOptions(&updated)
        if let error = Self.runOptionsValidationError(updated) {
            operationError = error
            return
        }
        if let error = ContainerRunRules.exposeValidationError(updated.exposedPorts) {
            operationError = error
            return
        }
        updated.error = nil
        updated.state = .pending
        operationError = nil
        let wasRunning = localContainers.first(where: { $0.id == localID })?.state == .running
            || row.isRunning
            || row.stateLabel == "restarting"
        let oldDockerID = original.dockerID
        let dockerReady = status.isReady && handle.current != nil
        if let oldDockerID, dockerReady {
            operationBusy = true
            operationStage = "пересоздаю контейнер \(updated.displayName)"
            let client = dockerClient
            let log = self.log
            let store = localStore
            let newLocal = updated
            log.debug("контейнеры", "изменение контейнера \(updated.displayName): снимаю старый контейнер \(oldDockerID.prefix(12)) без удаления томов и создаю заново")
            refreshLog()
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    try await client.removeContainer(id: oldDockerID, force: true, volumes: false)
                    var saved = newLocal
                    saved.dockerID = nil
                    saved.state = .pending
                    try Self.updateContainer(saved, in: store)
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.operationBusy = false
                        self.operationStage = ""
                        self.loadLocalState()
                        if wasRunning { self.setPendingStart(localID, rowID: localID) }
                        log.debug("контейнеры", "контейнер \(updated.displayName) изменён; старый снят, создаю новый в Docker")
                        self.refreshLog()
                        self.syncWithDocker(reason: "после изменения контейнера", onlyContainerID: localID)
                    }
                } catch {
                    let message = String(describing: error)
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.operationBusy = false
                        self.operationStage = ""
                        self.operationError = message
                        log.error("контейнеры", "контейнер \(updated.displayName) не изменён: \(message)")
                        self.refreshLog()
                    }
                }
            }
            return
        }
        updated.dockerID = nil
        do {
            try Self.updateContainer(updated, in: localStore)
            loadLocalState()
        } catch {
            let message = String(describing: error)
            operationError = message
            log.error("контейнеры", "контейнер \(updated.displayName) не сохранён: \(message)")
            return
        }
        if let oldDockerID {
            enqueuePendingDelete(containerID: oldDockerID, removeVolumes: false)
            log.debug("контейнеры", "Docker выключен — контейнер \(updated.displayName) изменён на iPhone; пересоздание при включении ВМ, тома сохранятся")
        } else {
            log.debug("контейнеры", "контейнер \(updated.displayName) изменён на iPhone")
        }
        refreshLog()
    }

    /// Клон контейнера: копия настроек под новым именем. Опубликованные на
    /// телефоне порты снимаются (у клона будут свои, без конфликта с оригиналом),
    /// тома пока общие (копирование тома — в блоке томов). Возвращает id клона.
    @discardableResult
    func cloneContainer(_ row: ContainerRow, newName rawName: String = "") -> String? {
        guard canLocalOperate else { return nil }
        guard let source = containerDraft(for: row) else {
            operationError = "клон возможен только для контейнера, созданного в приложении"
            return nil
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        var name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            let base = source.name.isEmpty ? "container" : source.name
            name = "\(base)-copy"
            var suffix = 2
            while localContainers.contains(where: { $0.name == name }) {
                name = "\(base)-copy\(suffix)"
                suffix += 1
            }
        } else {
            guard name.count <= 64, name.rangeOfCharacter(from: allowed.inverted) == nil,
                  name.first != "-" && name.first != "." else {
                operationError = "имя контейнера может содержать латинские буквы, цифры, «_», «.» и «-» и не начинаться с «-» или «.»"
                return nil
            }
            if localContainers.contains(where: { $0.name == name }) {
                operationError = "контейнер с именем «\(name)» уже есть"
                return nil
            }
        }
        var copy = source
        copy.id = UUID().uuidString
        copy.name = name
        copy.labels = ContainerCloneRules.clonedLabels(
            source.labels,
            sourceName: source.name,
            cloneName: name
        )
        copy.dockerID = nil
        copy.state = .pending
        copy.error = nil
        copy.createdAt = Date()
        copy.ports = source.ports.map { mapping in
            PortMapping(hostPort: nil, containerPort: mapping.containerPort, protocol: mapping.protocol)
        }
        do {
            var list = try localStore.containers()
            list.append(copy)
            try localStore.saveContainers(list)
            localContainers = list
        } catch {
            let message = String(describing: error)
            operationError = message
            log.error("контейнеры", "клон контейнера \(source.displayName) не сохранился: \(message)")
            return nil
        }
        operationError = nil
        log.debug("контейнеры", "создан клон контейнера \(source.displayName): \(name) (порты не публикуются, тома общие)")
        refreshLog()
        if status.isReady, handle.current != nil {
            syncWithDocker(reason: "после клонирования контейнера", onlyContainerID: copy.id)
        }
        return copy.id
    }

    /// Доступ к контейнеру из локальной сети: `false` (по умолчанию) —
    /// слушать только 127.0.0.1 (проброс hostfwd на iPhone), `true` — 0.0.0.0
    /// (LAN и iPhone). Работает и для контейнеров из Docker API/групп: для
    /// них значение хранится отдельно по Id/имени. При смене правило hostfwd
    /// переоформляется, при выключенной ВМ — при следующем запуске.
    func setContainerLanAccess(_ row: ContainerRow, enabled: Bool) {
        if var draft = containerDraft(for: row) {
            draft.lanAccess = enabled
            editContainer(row, updated: draft)
            return
        }
        guard row.localID == nil, !row.displayName.isEmpty else {
            operationError = "контейнер создан не в приложении — изменить доступ из сети нельзя"
            return
        }
        if let dockerID = row.dockerID, !dockerID.isEmpty {
            lanAccessOverrides["id:\(dockerID)"] = enabled
        }
        lanAccessOverrides["name:\(row.displayName)"] = enabled
        saveLanAccessOverrides()
        syncHostForwards(for: dockerContainers)
        log.info("порты", "доступ из локальной сети для \(row.displayName): \(enabled ? "включён (LAN и iPhone)" : "выключен (только iPhone)")")
        refreshLog()
    }

    /// Текущее эффективное значение переключателя «Доступ из локальной сети»
    /// для строки: индивидуальное значение или включённый доступ группы, если
    /// контейнер в ней (групповой переключатель приоритетнее).
    func containerLanAccess(for row: ContainerRow) -> Bool {
        let local = localContainer(for: row)
        let individual = local?.lanAccess
            ?? storedLanAccessOverride(dockerID: row.dockerID, name: row.displayName)
            ?? false
        let group = groupLanGroup(named: local?.groupID)
        return ContainerNetworkAccess.effective(individual: individual, group: group)
    }

    /// Синоним `containerLanAccess(for:)` для UI экрана группы.
    func effectiveLanAccess(for row: ContainerRow) -> Bool {
        containerLanAccess(for: row)
    }

    /// Индивидуальный переключатель контейнера без учёта группы: именно он
    /// возвращается, когда групповой доступ выключен или контейнер вышел из
    /// группы.
    func containerIndividualLanAccess(for row: ContainerRow) -> Bool {
        if let local = localContainer(for: row) { return local.lanAccess }
        return storedLanAccessOverride(dockerID: row.dockerID, name: row.displayName) ?? false
    }

    private func localContainer(for row: ContainerRow) -> LocalContainer? {
        if let localID = row.localID,
           let match = localContainers.first(where: { $0.id == localID }) {
            return match
        }
        if let dockerID = row.dockerID,
           let match = localContainers.first(where: { $0.dockerID == dockerID }) {
            return match
        }
        if !row.displayName.isEmpty,
           let match = localContainers.first(where: { $0.name == row.displayName }) {
            return match
        }
        return nil
    }

    private func groupLanGroup(named name: String?) -> LocalGroup? {
        guard let name, !name.isEmpty else { return nil }
        if let group = containerGroups.first(where: { $0.name == name }) { return group }
        return ((try? localStore.groups()) ?? []).first(where: { $0.name == name })
    }

    /// Переключатель «Доступ с других устройств» у группы. Групповой доступ
    /// приоритетнее индивидуального: пока включён, порты всех участников
    /// слушают 0.0.0.0 (включая уже запущенные — hostfwd переоформляется
    /// сразу); после выключения возвращается индивидуальный `lanAccess`
    /// каждого контейнера.
    func setGroupLanAccess(_ group: LocalGroup, enabled: Bool) {
        guard canLocalOperate else { return }
        var groups = (try? localStore.groups()) ?? containerGroups
        if let index = groups.firstIndex(where: { $0.name == group.name }) {
            groups[index].lanAccess = enabled
        } else {
            var copy = group
            copy.lanAccess = enabled
            groups.append(copy)
        }
        groups.sort { $0.name < $1.name }
        do {
            try localStore.saveGroups(groups)
        } catch {
            operationError = String(describing: error)
            log.error("сети", "доступ группы \(group.name) не сохранён: \(operationError ?? "")")
            refreshLog()
            return
        }
        operationError = nil
        containerGroups = groups
        syncHostForwards(for: dockerContainers)
        log.info(
            "порты",
            "доступ из локальной сети для группы \(group.name): \(enabled ? "включён (LAN и iPhone)" : "выключен (индивидуальные настройки контейнеров)")"
        )
        refreshLog()
    }

    private func storedLanAccessOverride(dockerID: String?, name: String) -> Bool? {
        if let dockerID, !dockerID.isEmpty, let value = lanAccessOverrides["id:\(dockerID)"] {
            return value
        }
        if !name.isEmpty, let value = lanAccessOverrides["name:\(name)"] {
            return value
        }
        return nil
    }

    private func loadLanAccessOverrides() {
        guard let data = UserDefaults.standard.data(forKey: Self.lanAccessOverridesDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: Bool].self, from: data) else { return }
        lanAccessOverrides = decoded
    }

    private func saveLanAccessOverrides() {
        guard let data = try? JSONEncoder().encode(lanAccessOverrides) else { return }
        UserDefaults.standard.set(data, forKey: Self.lanAccessOverridesDefaultsKey)
    }

    /// Переименовать контейнер: локальная запись обновляется сразу, Docker —
    /// сразу при включённой ВМ или при следующем её включении (отложенно).
    func renameContainer(_ row: ContainerRow, to rawName: String) {
        guard canLocalOperate else { return }
        let newName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else {
            operationError = "укажите имя контейнера"
            return
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard newName.count <= 64, newName.rangeOfCharacter(from: allowed.inverted) == nil,
              newName.first != "-" && newName.first != "." else {
            operationError = "имя контейнера может содержать латинские буквы, цифры, «_», «.» и «-» и не начинаться с «-» или «.»"
            return
        }
        if let clash = localContainers.first(where: { $0.name == newName && $0.id != row.localID }) {
            operationError = "контейнер с именем «\(clash.displayName)» уже есть"
            return
        }
        operationError = nil
        let oldName = localContainers.first(where: { $0.id == row.localID })?.name
        guard row.localID != nil || row.dockerID != nil else {
            operationError = "у контейнера \(row.displayName) нет записи для переименования"
            return
        }
        if let localID = row.localID {
            do {
                var list = try localStore.containers()
                if let index = list.firstIndex(where: { $0.id == localID }) {
                    list[index].name = newName
                }
                try localStore.saveContainers(list)
                localContainers = list
            } catch {
                let message = String(describing: error)
                operationError = message
                log.error("контейнеры", "переименование \(row.displayName) не сохранилось: \(message)")
                return
            }
        }
        guard let dockerID = row.dockerID else {
            log.debug("контейнеры", "контейнер переименован на iPhone: \(row.displayName) → \(newName)")
            refreshLog()
            return
        }
        if status.isReady, handle.current != nil {
            operationBusy = true
            operationStage = "переименовываю контейнер в \(newName)"
            let client = dockerClient
            let log = self.log
            let store = localStore
            let localID = row.localID
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    try await client.renameContainer(id: dockerID, name: newName)
                    await MainActor.run {
                        guard let self else { return }
                        self.operationBusy = false
                        self.operationStage = ""
                        log.debug("контейнеры", "контейнер переименован: \(row.displayName) → \(newName)")
                        self.loadLocalState()
                        self.refreshLog()
                        self.refreshDocker(reason: "после переименования контейнера")
                    }
                } catch {
                    let message = String(describing: error)
                    // Возвращаем прежнее имя, чтобы локальная запись не
                    // разошлась с Docker.
                    if let localID, let oldName,
                       var list = try? store.containers(),
                       let index = list.firstIndex(where: { $0.id == localID }) {
                        list[index].name = oldName
                        try? store.saveContainers(list)
                    }
                    await MainActor.run {
                        guard let self else { return }
                        self.operationBusy = false
                        self.operationStage = ""
                        self.operationError = message
                        self.loadLocalState()
                        log.error("контейнеры", "переименование \(row.displayName) → \(newName) не удалось: \(message)")
                        self.refreshLog()
                    }
                }
            }
        } else {
            enqueuePendingRename(containerID: dockerID, name: newName)
            log.debug("контейнеры", "Docker выключен — переименование \(row.displayName) → \(newName) отложено до включения ВМ")
            refreshLog()
        }
    }

    /// Выполнить отложенные удаления и создать в Docker контейнеры, созданные
    /// на iPhone при выключенной ВМ. Образы к этому моменту уже разложены в
    /// containerd на `images.img` при выключенной ВМ; гостю остаётся только
    /// запустить контейнеры.
    func syncWithDocker(reason: String, onlyContainerID: String? = nil) {
        guard !operationBusy, !dockerSyncing,
              status.isReady, handle.current != nil else { return }
        operationBusy = true
        dockerSyncing = true
        operationError = nil
        operationStage = "готовлю контейнеры в Docker"
        let client = dockerClient
        let store = localStore
        let log = self.log
        let only = onlyContainerID
        log.debug("docker", "синхронизация с Docker (\(reason))")
        log.debug("docker", "sync start: reason=\(reason), only=\(only ?? "—"), локальных записей \(localContainers.count)")
        Task.detached(priority: .userInitiated) { [weak self] in
            var pending = (try? store.pendingDeletes()) ?? PendingDeletes()
            if !pending.isEmpty {
                var remainingContainers: [String] = []
                for id in pending.containerIDs {
                    let removeVolumes = pending.removeVolumes.contains(id)
                    do {
                        try await client.removeContainer(id: id, force: true, volumes: removeVolumes)
                        log.debug("контейнеры", "отложенное удаление выполнено: \(id.prefix(12))\(removeVolumes ? " (с томами)" : "")")
                    } catch let error as DockerClientError {
                        if case .unexpectedStatus(let code, _) = error, code == 404 {
                            log.debug("контейнеры", "отложенное удаление \(id.prefix(12)): в Docker уже нет")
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
                pending.removeVolumes = pending.removeVolumes.filter { remainingContainers.contains($0) }
                if !pending.renames.isEmpty {
                    var remainingRenames: [PendingRename] = []
                    for rename in pending.renames {
                        do {
                            try await client.renameContainer(id: rename.containerID, name: rename.name)
                            log.debug("контейнеры", "отложенное переименование выполнено: \(rename.name)")
                        } catch let error as DockerClientError {
                            if case .unexpectedStatus(let code, _) = error, code == 404 {
                                log.debug("контейнеры", "отложенное переименование \(rename.containerID.prefix(12)): в Docker уже нет")
                            } else {
                                remainingRenames.append(rename)
                                log.warn("контейнеры", "отложенное переименование \(rename.name) не удалось: \(error)")
                            }
                        } catch {
                            remainingRenames.append(rename)
                            log.warn("контейнеры", "отложенное переименование \(rename.name) не удалось: \(error)")
                        }
                    }
                    pending.renames = remainingRenames
                }
                if !pending.imageReferences.isEmpty,
                   let images = try? await client.listImages() {
                    var remainingImages: [String] = []
                    for reference in pending.imageReferences {
                        let matches = images.filter { image in
                            image.references.contains { ImageName.same($0, reference) }
                        }
                        if matches.isEmpty {
                            log.debug("образы", "отложенное удаление \(reference): в Docker уже нет")
                            continue
                        }
                        var failed = false
                        for image in matches {
                            do {
                                try await client.removeImage(id: image.id)
                            } catch {
                                failed = true
                                log.warn("образы", "отложенное удаление \(reference) не удалось: \(error)")
                            }
                        }
                        if failed { remainingImages.append(reference) } else {
                            log.debug("образы", "отложенное удаление образа выполнено: \(reference)")
                        }
                    }
                    pending.imageReferences = remainingImages
                }
                try? store.savePendingDeletes(pending)
            }

            // Записи iPhone — источник правды для контейнеров, созданных в
            // приложении. После восстановления снимка старше этих записей
            // (или потери контейнера Docker) запись возвращается в pending,
            // чтобы контейнер был создан в Docker заново. Контейнер с тем же
            // именем, но другим Id (например, после отката метаданных) не
            // пересоздаётся: запись подхватывает его Id.
            if let dockerContainers = try? await client.listContainers(all: true) {
                let ids = Set(dockerContainers.map(\.id))
                let namesByID = Dictionary(
                    uniqueKeysWithValues: dockerContainers.map { ($0.id, $0.names) }
                )
                if let reconciled = try? store.reconcileContainers(
                    withDockerIDs: ids,
                    namesByID: namesByID
                ), reconciled.changed {
                    log.debug("контейнеры", "записи iPhone синхронизированы с Docker")
                }
            }

            if let localGroups = try? store.groups(), !localGroups.isEmpty {
                let existingNetworks = (try? await client.listNetworks()) ?? []
                let existingNames = Set(existingNetworks.map(\.name))
                for group in localGroups {
                    let networkName = Self.dockerNetworkName(for: group.name)
                    if existingNames.contains(networkName) { continue }
                    do {
                        _ = try await client.createNetwork(DockerNetworkCreateRequest(name: networkName))
                        log.debug("сети", "группа \(group.name) создана в Docker")
                    } catch {
                        log.warn("сети", "группа \(group.name) не создана в Docker: \(error)")
                    }
                }
            }

            let containers = (try? store.containers()) ?? []
            let groups = (try? store.groups()) ?? []
            let selected: [LocalContainer]
            if let only {
                selected = containers.filter {
                    $0.id == only || $0.dockerID == only || $0.name == only
                }
            } else {
                selected = containers.filter { $0.isPending }
            }
            log.debug("docker", "sync \(reason): всего записей \(containers.count), к созданию \(selected.count), only=\(only ?? "—")")
            for var container in selected where container.isPending {
                do {
                    try await Self.ensureImageInDocker(
                        reference: container.imageReference,
                        client: client,
                        log: log
                    )
                    let groupLanAccess = groups.first { $0.name == container.groupID }?.lanAccess ?? false
                    let request = Self.dockerCreateRequest(for: container, groupLanAccess: groupLanAccess)
                    let id: String
                    if let existing = container.dockerID {
                        id = existing
                    } else {
                        do {
                            id = try await client.createContainer(
                                name: container.name.isEmpty ? nil : container.name,
                                request: request
                            )
                        } catch let error as DockerClientError {
                            // Имя уже занято контейнером того же приложения
                            // (запись разошлась с Docker) — подхватываем его
                            // Id вместо ошибки 409.
                            if case .unexpectedStatus(let code, _) = error, code == 409,
                               let existing = try? await client.listContainers(all: true),
                               let match = existing.first(where: { item in
                                   item.names.contains { raw in
                                       let name = raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
                                       return name == container.name
                                   }
                               }) {
                                log.debug("контейнеры", "контейнер \(container.displayName) уже есть в Docker — подхватываю его")
                                id = match.id
                            } else {
                                throw error
                            }
                        }
                        container.dockerID = id
                    }
                    let createdID = id
                    container.state = .created
                    container.error = nil
                    try Self.updateContainer(container, in: store)
                    log.debug("контейнеры", "контейнер \(container.displayName) создан в Docker (\(createdID.prefix(12))) и остановлен")
                } catch {
                    container.state = .failed
                    container.error = String(describing: error)
                    try? Self.updateContainer(container, in: store)
                    log.error("контейнеры", "контейнер \(container.displayName) не создан в Docker: \(container.error ?? "")")
                }
                await MainActor.run { [weak self] in self?.loadLocalState() }
            }

            await MainActor.run {
                guard let self else { return }
                self.operationBusy = false
                self.dockerSyncing = false
                self.operationStage = ""
                self.loadLocalState()
                self.refreshLog()
                if self.pendingStartContainerID != nil {
                    self.continuePendingStartIfNeeded()
                } else {
                    self.refreshDocker(reason: reason)
                }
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

    private nonisolated static func dockerCreateRequest(
        for container: LocalContainer,
        groupLanAccess: Bool = false
    ) -> DockerCreateContainerRequest {
        let fullCommand = container.fullCommand
        let ports = container.ports
        var exposedPorts: [String: [String: String]] = [:]
        for mapping in container.exposedPorts where mapping.hostPort == nil {
            let key = "\(mapping.containerPort)/\(mapping.protocol.lowercased())"
            exposedPorts[key] = [:]
        }
        var portBindings: [String: [DockerCreateContainerRequest.PortBinding]] = [:]
        let bindIP = (container.lanAccess || groupLanAccess) ? "0.0.0.0" : "127.0.0.1"
        for mapping in ports {
            let proto = mapping.protocol
            let key = "\(mapping.containerPort)/\(proto)"
            exposedPorts[key] = [:]
            if let hostPort = mapping.hostPort {
                var bindings = portBindings[key] ?? []
                bindings.append(.init(hostIP: bindIP, hostPort: String(hostPort)))
                portBindings[key] = bindings
            }
        }
        let mounts = container.mounts.map { mount in
            DockerCreateContainerRequest.HostConfig.Mount(
                type: "volume",
                source: mount.volumeName,
                target: mount.containerPath,
                readOnly: mount.readOnly
            )
        }
        var logConfigDict: [String: String] = [:]
        if let maxSize = container.logConfig.maxSize, !maxSize.isEmpty {
            logConfigDict["max-size"] = maxSize
        }
        if let maxFile = container.logConfig.maxFile {
            logConfigDict["max-file"] = String(maxFile)
        }
        let logConfig = DockerCreateContainerRequest.HostConfig.LogConfig(
            type: container.logConfig.driver.isEmpty ? "json-file" : container.logConfig.driver,
            config: logConfigDict.isEmpty ? nil : logConfigDict
        )
        let memoryBytes = container.memoryLimitMB.map { Int64($0) * 1_048_576 }
        let memorySwapBytes: Int64? = container.memorySwapMB.map { $0 == -1 ? -1 : Int64($0) * 1_048_576 }
        let restart = DockerCreateContainerRequest.RestartPolicy(
            name: container.restartPolicy.mode.rawValue,
            maximumRetryCount: container.restartPolicy.mode == .onFailure
                ? container.restartPolicy.maxRetries : 0
        )
        let devices = container.devices.isEmpty ? nil : container.devices.map { device in
            DockerCreateContainerRequest.HostConfig.Device(
                pathOnHost: device.hostPath,
                pathInContainer: device.resolvedContainerPath,
                cgroupPermissions: device.permissions.isEmpty ? "rwm" : device.permissions
            )
        }
        let ulimits = container.ulimits.isEmpty ? nil : container.ulimits.map { limit in
            DockerCreateContainerRequest.HostConfig.Ulimit(
                name: limit.name,
                soft: Int64(limit.soft),
                hard: Int64(limit.hard)
            )
        }
        let healthcheck: DockerCreateContainerRequest.Healthcheck? = {
            guard let check = container.healthcheck, !check.isDisabled else { return nil }
            return DockerCreateContainerRequest.Healthcheck(
                test: check.test,
                interval: check.intervalSeconds.map { Int64($0) * 1_000_000_000 },
                timeout: check.timeoutSeconds.map { Int64($0) * 1_000_000_000 },
                retries: check.retries,
                startPeriod: check.startPeriodSeconds.map { Int64($0) * 1_000_000_000 }
            )
        }()
        let networkMode: String? = {
            if let raw = container.networkMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !raw.isEmpty, raw != "default" {
                if raw == "bridge" { return "bridge" }
                if let groupID = container.groupID, raw == groupID.lowercased() {
                    return Self.dockerNetworkName(for: groupID)
                }
                return raw
            }
            return container.groupID.flatMap { $0.isEmpty ? nil : Self.dockerNetworkName(for: $0) }
        }()
        let request = DockerCreateContainerRequest(
            image: container.imageReference,
            cmd: fullCommand.isEmpty ? nil : fullCommand,
            entrypoint: container.entrypoint.flatMap { $0.isEmpty ? nil : $0 },
            hostname: container.hostname,
            tty: container.tty ? true : nil,
            openStdin: container.tty ? true : nil,
            workingDir: container.workingDir,
            stopSignal: container.stopSignal,
            stopTimeout: container.stopTimeout.map(Int64.init),
            healthcheck: healthcheck,
            env: container.environment.isEmpty ? nil : container.environment,
            exposedPorts: exposedPorts.isEmpty ? nil : exposedPorts,
            user: container.user.isEmpty ? nil : container.user,
            labels: container.labels.isEmpty ? nil : container.labels,
            hostConfig: .init(
                portBindings: portBindings.isEmpty ? nil : portBindings,
                restartPolicy: restart,
                shmSize: container.shmSizeBytes,
                networkMode: networkMode,
                dns: container.dns.isEmpty ? nil : container.dns,
                dnsSearch: container.dnsSearch.isEmpty ? nil : container.dnsSearch,
                dnsOptions: container.dnsOptions.isEmpty ? nil : container.dnsOptions,
                extraHosts: container.extraHosts.isEmpty ? nil : container.extraHosts,
                privileged: container.privileged,
                initProcess: container.initProcess ? true : nil,
                ipcMode: container.ipcMode?.isEmpty == false ? container.ipcMode : nil,
                pidMode: container.pidMode?.isEmpty == false ? container.pidMode : nil,
                capAdd: container.capAdd.isEmpty ? nil : container.capAdd,
                capDrop: container.capDrop.isEmpty ? nil : container.capDrop,
                devices: devices,
                readonlyRootfs: container.readonlyRootfs ? true : nil,
                pidsLimit: container.pidsLimit.map(Int64.init),
                ulimits: ulimits,
                mounts: mounts.isEmpty ? nil : mounts,
                memory: memoryBytes,
                memorySwap: memorySwapBytes,
                nanoCpus: container.nanoCpus,
                cpuShares: container.cpuShares.map(Int64.init),
                logConfig: logConfig
            )
        )
        return request
    }

    /// Убедиться, что образ есть в Docker. Если образа нет — он скачивается из
    /// реестра в containerd гостя вместе с распаковкой слоёв в снапшоты
    /// (`POST /images/create`): так контейнер запускается и после удаления его
    /// образа, и после скачивания образа на iPhone при работающей ВМ.
    private nonisolated static func ensureImageInDocker(
        reference: String,
        client: DockerClient,
        log: EngineLog
    ) async throws {
        let clean = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            throw LocalStoreError.io("не указан образ")
        }
        if try await client.findImage(reference: clean) != nil { return }
        log.info("образы", "образа \(clean) нет в Docker — скачиваю его в guest из реестра")
        try await client.pullImage(reference: clean, platform: "linux/arm64")
        log.info("образы", "образ скачан в Docker: \(clean)")
    }

    /// Уход приложения в фон: QMP не трогаем — iOS сам приостанавливает процесс
    /// вместе с движком QEMU, а после возврата ВМ продолжает работу с того же
    /// места. Пауза через QMP в фоне приводила к тому, что монитор после
    /// заморозки приложения переставал принимать подключения, и «снять паузу»
    /// было уже нечем. Замирают только таймауты ожидания на хосте
    /// (`ActiveTimeClock`) и опрос Docker.
    func enterBackground() {
        if operationBusy {
            log.warn("app", "приложение ушло в фон во время операции «\(operationStage)» — iOS приостановит работу")
            return
        }
        guard !backgroundSuspended else { return }
        foregroundRefreshTask?.cancel()
        foregroundRefreshTask = nil
        log.info("app", "приложение в фоне — iOS приостановит ВМ и таймауты ожидания")
        backgroundSuspended = true
        clock.suspend()
    }

    func enterForeground() {
        if operationBusy {
            log.info("app", "приложение вернулось на экран во время операции «\(operationStage)»")
        }
        let returnedFromBackground = backgroundSuspended
        if backgroundSuspended {
            backgroundSuspended = false
            clock.resume()
            log.info("engine", "приложение вернулось на экран — проверяю QMP и Docker API")
        }
        guard let instance = handle.current, QEMU.isAlive(instance), !busy, !operationBusy else { return }
        guard returnedFromBackground || status.isReady else { return }
        let wasReady = status.isReady
        // После возврата из фона QMP-канал мог быть оборван, а слушающие
        // TCP-пробросы на loopback — мертвы. Сначала проверяем QMP (через
        // Unix-сокет он переживает паузу процесса), затем восстанавливаем
        // служебные пробросы и проверяем Docker API. Если гость не отвечает —
        // восстанавливаем ранний golden в том же QEMU без перезапуска приложения.
        foregroundRefreshTask?.cancel()
        foregroundRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, !Task.isCancelled, !self.backgroundSuspended else { return }
            guard !self.busy, !self.operationBusy, let current = self.handle.current,
                  current == instance, QEMU.isAlive(current) else { return }
            let log = self.log
            nonisolated(unsafe) let engine = instance
            let probe: (guest: String?, error: String) = await Task.detached(priority: .userInitiated) {
                if let guest = QEMU.guestStatus(engine) {
                    return (guest, "")
                }
                return (nil, QEMU.lastError)
            }.value
            guard !Task.isCancelled else { return }
            if let guest = probe.guest {
                log.info("engine", "после возврата из фона QMP ответил: гость \(guest)")
                if returnedFromBackground {
                    self.repairHostForwardsAfterForeground(engine)
                }
            } else {
                log.warn("engine", "после возврата из фона QMP не отвечает: \(probe.error)")
            }
            guard wasReady else { return }
            let port = EngineStatus.defaultDockerPort
            let outcome: (reachable: Bool, guest: String) = await Task.detached(priority: .userInitiated) {
                var reachable = false
                if probe.guest != nil {
                    for attempt in 0..<4 {
                        if DockerProbe.ping(port: port, timeout: 1.5) {
                            reachable = true
                            break
                        }
                        if !QEMU.isAlive(engine) { break }
                        if attempt < 3 {
                            try? await Task.sleep(nanoseconds: 500_000_000)
                        }
                    }
                    if !reachable, probe.guest == "paused" {
                        _ = QEMU.resume(engine)
                        for _ in 0..<6 {
                            try? await Task.sleep(nanoseconds: 500_000_000)
                            if DockerProbe.ping(port: port, timeout: 1.5) {
                                reachable = true
                                break
                            }
                        }
                    }
                }
                let guest = QEMU.guestStatus(engine) ?? probe.guest ?? "QMP не ответил"
                return (reachable, guest)
            }.value
            guard !Task.isCancelled else { return }
            if outcome.reachable {
                self.refreshDocker(reason: "после возврата на экран")
                return
            }
            guard self.status.isReady, self.handle.current != nil,
                  !self.busy, !self.operationBusy else { return }
            if !QEMU.isAlive(engine) {
                log.error("engine", "после возврата на экран движок QEMU завершился — перезапустите приложение")
                return
            }
            if probe.guest == nil {
                log.error("engine", "после возврата на экран QMP не отвечает — ВМ нельзя восстановить без перезапуска приложения")
                return
            }
            log.warn(
                "engine",
                "после возврата на экран Docker API не отвечает (гость: \(outcome.guest)) — восстанавливаю ранний golden в текущем движке"
            )
            self.resumeSuspendedVM(instance: instance)
        }
    }

    /// Восстановить служебные TCP-пробросы и снять старые опубликованные
    /// порты после возврата из фона: iOS мог закрыть слушающие loopback-сокеты
    /// во время паузы процесса. Опубликованные порты заново соберёт
    /// `syncHostForwards` по свежему списку контейнеров.
    private func repairHostForwardsAfterForeground(_ instance: OpaquePointer) {
        let old = forwardedPorts
        let oldBinds = forwardedBindAddresses
        for port in old.sorted() {
            let bind = oldBinds[port] ?? "0.0.0.0"
            _ = QEMU.removeForward(instance, rule: "tcp:\(bind):\(port)")
        }
        forwardedPorts.removeAll()
        forwardedBindAddresses.removeAll()
        let hostDocker = Int(SteadConfig.Ports.hostDocker)
        let hostControl = Int(SteadConfig.Ports.hostControl)
        let guestDocker = Int(SteadConfig.Ports.guestDocker)
        let guestControl = Int(SteadConfig.Ports.guestControl)
        let base: [(remove: String, add: String)] = [
            ("tcp:127.0.0.1:\(hostDocker)", "tcp:127.0.0.1:\(hostDocker)-:\(guestDocker)"),
            ("tcp:127.0.0.1:\(hostControl)", "tcp:127.0.0.1:\(hostControl)-:\(guestControl)"),
        ]
        for entry in base {
            _ = QEMU.removeForward(instance, rule: entry.remove)
            if QEMU.addForward(instance, rule: entry.add) == 0 {
                log.info("порты", "служебный проброс \(entry.add) восстановлен после фона")
            } else {
                log.warn("порты", "служебный проброс \(entry.add) не восстановлен: \(QEMU.lastError)")
            }
        }
    }

    private func launch() {
        guard !busy, !operationBusy else { return }
        guard let templates else {
            status.fail("в сборке нет гостевых файлов")
            return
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
        forwardedBindAddresses = [:]
        warnedForwardPorts.removeAll()
        lastLoggedImagesSignature = nil
        lastLoggedContainersSignature = nil
        let log = self.log
        log.info("app", "запуск ВМ")
        log.debug("engine", "ресурсы ВМ: \(plannedMemoryMB) МБ RAM, \(plannedCPUs) vCPU, swap \(swapMB) МБ, TCG (TCI), tb-size \(SteadConfig.VM.tbSizeMB) МБ")
        log.debug("memory", "память приложения до запуска ВМ: \(EngineController.footprintMB()) МБ")

        let paths = self.paths
        let assets = self.assets
        let store = self.store
        let layout = localStore.layout
        let handle = self.handle
        let clock = self.clock
        let monitorSocketPath = self.monitorSocketPath
        let plan = self.resources
        clock.reset()
        Task.detached(priority: .userInitiated) { [weak self] in
            let report: @Sendable (EngineStatus) async -> Void = { status in
                await MainActor.run { self?.status = status }
            }
            let result = await EngineRunner.run(
                paths: paths,
                assets: assets,
                store: store,
                templates: templates,
                layout: layout,
                handle: handle,
                log: log,
                clock: clock,
                monitorSocketPath: monitorSocketPath,
                plan: plan,
                report: report
            )
            await MainActor.run {
                guard let self else { return }
                self.busy = false
                self.status = result.status
                self.readySeconds = result.readySeconds
                self.refreshLog()
                if self.status.phase == .ready {
                    self.afterEngineReady()
                } else if self.pendingStartContainerID != nil {
                    if self.status.phase == .idle,
                       let instance = self.handle.current, QEMU.isAlive(instance) {
                        // Первый холодный запуск снял golden и выключил ВМ —
                        // продолжаем включение, чтобы выполнить запуск контейнера.
                        self.startEngineIfNeeded()
                    } else if self.status.phase == .failed {
                        self.failPendingStart(self.status.detail.isEmpty ? "ВМ не запустилась" : self.status.detail)
                    }
                }
            }
        }
    }

    /// Движок готов. Обычный путь — синхронизация всех записей с Docker. Если
    /// владелец нажал ▶ у одного контейнера при выключенной ВМ, запускаем
    /// именно его сразу: если он уже создан в Docker — без синхронизации
    /// остальных контейнеров; если ещё ждёт Docker — создаём только его.
    private func afterEngineReady() {
        startMonitor()
        guard let key = pendingStartContainerID else {
            refreshDocker(reason: "после запуска")
            syncWithDocker(reason: "после запуска")
            return
        }
        loadLocalState()
        if let local = localContainers.first(where: { $0.id == key || $0.dockerID == key }),
           let dockerID = local.dockerID, !dockerID.isEmpty, !local.isPending {
            log.debug("контейнеры", "Docker готов — запускаю выбранный контейнер без ожидания остальных")
            refreshLog()
            continuePendingStartIfNeeded()
        } else {
            syncWithDocker(reason: "перед запуском контейнера", onlyContainerID: key)
        }
    }

    /// Следит за живым движком: если QEMU завершился сам в текущем процессе,
    /// честно сообщает, что нужен перезапуск приложения (второй `qemu_init`
    /// в этом процессе невозможен).
    private func startMonitor() {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard !self.busy, !self.operationBusy, self.status.phase == .ready else { continue }
                guard let instance = self.handle.current else { continue }
                if !QEMU.isAlive(instance) {
                    self.log.error("engine", "движок QEMU завершился — для запуска перезапустите приложение")
                    self.handle.set(nil)
                    self.handle.stopConsole()
                    self.dockerImages = []
                    self.dockerImagesKnown = false
                    self.dockerContainers = []
                    self.dockerContainersKnown = false
                    self.clearAllStartTracking()
                    self.markRunningContainersStoppedLocally()
                    self.status.fail("движок QEMU завершился — перезапустите приложение")
                    self.refreshLog()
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
            log.debug("журнал", "прочитана сессия \(url.lastPathComponent): \(viewedText.count) символов, \(viewedText.split(separator: "\n").count) строк")
        } else {
            viewedText = logText
            log.debug("журнал", "показан текущий запуск: \(viewedText.count) символов")
        }
    }

    func copyViewed() {
        log.debug("журнал", "копирование просматриваемого журнала: \(viewedText.count) символов")
        if let url = viewedSession {
            viewedText = SessionLog.readText(at: url)
        } else {
            refreshLog()
        }
        UIPasteboard.general.string = viewedText
        copied = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await MainActor.run { self?.copied = false }
        }
    }
}

// MARK: - Терминал, сборка образов и расширенные операции Docker

@MainActor
extension EngineController {
    // MARK: Терминал (exec)

    /// Запустить терминал в контейнере (по умолчанию `/bin/sh` с TTY).
    /// Вывод дополнительно приходит в `onOutput`, полный текст — в
    /// `terminalOutput`; `nil` — успех, иначе текст ошибки.
    @discardableResult
    func startTerminal(
        containerID: String,
        command: [String] = ["/bin/sh"],
        tty: Bool = true,
        rows: Int = 24,
        cols: Int = 80,
        onOutput: (@Sendable (Data) -> Void)? = nil
    ) async -> String? {
        closeTerminal()
        guard status.isReady, handle.current != nil else {
            let message = "Включите ВМ: терминал работает внутри гостевого Docker"
            terminalError = message
            return message
        }
        let resolved: String
        if let local = localContainers.first(where: { $0.id == containerID || $0.dockerID == containerID || $0.name == containerID }) {
            guard let dockerID = local.dockerID, !dockerID.isEmpty else {
                let message = "Контейнер «\(local.displayName)» ещё не создан в Docker"
                terminalError = message
                return message
            }
            resolved = dockerID
            terminalContainerName = local.displayName
        } else {
            resolved = containerID
            terminalContainerName = containerID
        }
        let actualCommand = command.isEmpty ? ["/bin/sh"] : command
        do {
            let session = try await dockerClient.startExecStream(
                containerID: resolved,
                command: actualCommand,
                tty: tty,
                rows: tty ? rows : nil,
                cols: tty ? cols : nil
            )
            terminalSession = session
            terminalActive = true
            terminalRunning = true
            terminalOutput = ""
            terminalError = nil
            terminalExitCode = nil
            terminalOutputTask = Task { [weak self] in
                for await chunk in session.output {
                    onOutput?(chunk)
                    guard let self else { break }
                    self.terminalOutput += String(decoding: chunk, as: UTF8.self)
                    if self.terminalOutput.count > 200_000 {
                        self.terminalOutput = String(self.terminalOutput.suffix(200_000))
                    }
                }
                guard let self else { return }
                if let info = try? await session.inspect() {
                    self.terminalExitCode = info.exitCode
                    self.terminalRunning = info.running
                } else {
                    self.terminalRunning = false
                }
                if let message = session.errorMessage, !message.isEmpty {
                    self.terminalError = message
                }
                if self.terminalSession === session {
                    self.terminalActive = false
                }
            }
            return nil
        } catch {
            let message = String(describing: error)
            terminalError = message
            terminalActive = false
            terminalRunning = false
            return message
        }
    }

    /// Запустить терминал в контейнере из строки списка.
    @discardableResult
    func startTerminal(
        for row: ContainerRow,
        command: [String] = ["/bin/sh"],
        tty: Bool = true,
        rows: Int = 24,
        cols: Int = 80,
        onOutput: (@Sendable (Data) -> Void)? = nil
    ) async -> String? {
        guard status.isReady, handle.current != nil else {
            let message = "Включите ВМ: терминал работает внутри гостевого Docker"
            terminalError = message
            return message
        }
        guard let dockerID = row.dockerID, !dockerID.isEmpty else {
            let message = "Контейнер «\(row.displayName)» ещё не создан в Docker"
            terminalError = message
            return message
        }
        let result = await startTerminal(
            containerID: dockerID,
            command: command,
            tty: tty,
            rows: rows,
            cols: cols,
            onOutput: onOutput
        )
        if result == nil { terminalContainerName = row.displayName }
        return result
    }

    /// Отправить ввод в терминал (UTF-8).
    @discardableResult
    func sendTerminalInput(_ text: String) async -> String? {
        await sendTerminalInput(Data(text.utf8))
    }

    /// Отправить ввод в терминал (байты).
    @discardableResult
    func sendTerminalInput(_ data: Data) async -> String? {
        guard let session = terminalSession else { return "Терминал не запущен" }
        do {
            try await session.send(data)
            return nil
        } catch {
            let message = String(describing: error)
            terminalError = message
            return message
        }
    }

    /// Изменить размер TTY активного терминала.
    @discardableResult
    func resizeTerminal(rows: Int, cols: Int) async -> String? {
        guard let session = terminalSession else { return "Терминал не запущен" }
        do {
            try await session.resize(rows: rows, cols: cols)
            return nil
        } catch {
            let message = String(describing: error)
            terminalError = message
            return message
        }
    }

    /// Закрыть терминал; процесс exec завершается, вывод остаётся в
    /// `terminalOutput` до следующего запуска.
    func closeTerminal() {
        terminalOutputTask?.cancel()
        terminalOutputTask = nil
        terminalSession?.close()
        terminalSession = nil
        terminalActive = false
        terminalRunning = false
    }

    /// Очистить текст терминала (кнопка «Очистить»); сессия не прерывается.
    func clearTerminal() {
        terminalOutput = ""
        terminalError = nil
    }

    /// Дождаться завершения контейнера и записать код возврата в
    /// `lastContainerWaitCode` (`nil` — ошибка, её текст возвращается).
    @discardableResult
    func waitForContainerExit(_ row: ContainerRow) async -> String? {
        guard canOperate else { return "Включите ВМ: ожидание контейнера работает в гостевом Docker" }
        guard let id = row.dockerID else { return "Контейнер «\(row.displayName)» ещё не создан в Docker" }
        do {
            let code = try await dockerClient.waitContainer(id: id)
            lastContainerWaitCode = code
            refreshDocker(reason: "остановка контейнера \(row.displayName)")
            return nil
        } catch {
            return String(describing: error)
        }
    }

    /// Поставить контейнер на паузу.
    @discardableResult
    func pauseContainer(_ row: ContainerRow) async -> String? {
        guard canOperate else { return "Включите ВМ: пауза контейнера работает в гостевом Docker" }
        guard let id = row.dockerID else { return "Контейнер «\(row.displayName)» ещё не создан в Docker" }
        do {
            try await dockerClient.pauseContainer(id: id)
            log.debug("контейнеры", "контейнер \(row.displayName) поставлен на паузу")
            refreshDocker(reason: "пауза контейнера \(row.displayName)")
            return nil
        } catch {
            return String(describing: error)
        }
    }

    /// Снять контейнер с паузы.
    @discardableResult
    func unpauseContainer(_ row: ContainerRow) async -> String? {
        guard canOperate else { return "Включите ВМ: пауза контейнера работает в гостевом Docker" }
        guard let id = row.dockerID else { return "Контейнер «\(row.displayName)» ещё не создан в Docker" }
        do {
            try await dockerClient.unpauseContainer(id: id)
            log.debug("контейнеры", "контейнер \(row.displayName) возобновлён")
            refreshDocker(reason: "возобновление контейнера \(row.displayName)")
            return nil
        } catch {
            return String(describing: error)
        }
    }

    /// Список процессов контейнера (`GET /containers/<id>/top`).
    @discardableResult
    func loadContainerProcesses(_ row: ContainerRow) async -> String? {
        guard canOperate else { return "Включите ВМ: список процессов работает в гостевом Docker" }
        guard let id = row.dockerID else { return "Контейнер «\(row.displayName)» ещё не создан в Docker" }
        do {
            containerProcesses = try await dockerClient.containerTop(id: id)
            containerProcessesError = nil
            return nil
        } catch {
            let message = String(describing: error)
            containerProcessesError = message
            return message
        }
    }

    /// Создать образ из файловой системы контейнера (`docker commit`).
    /// При успехе `lastCommittedImageID` содержит id нового образа.
    @discardableResult
    func commitContainer(
        _ row: ContainerRow,
        repo: String,
        tag: String = "latest",
        comment: String? = nil,
        author: String? = nil
    ) async -> String? {
        guard canOperate else { return "Включите ВМ: коммит контейнера работает в гостевом Docker" }
        let cleanRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRepo.isEmpty else { return "Укажите имя образа (repo)" }
        guard let id = row.dockerID else { return "Контейнер «\(row.displayName)» ещё не создан в Docker" }
        do {
            let digest = try await dockerClient.commitContainer(
                id: id,
                repo: cleanRepo,
                tag: tag,
                comment: comment,
                author: author
            )
            lastCommittedImageID = digest
            imageActionError = nil
            log.info("образы", "создан образ \(cleanRepo):\(tag) из контейнера \(row.displayName)")
            refreshDocker(reason: "коммит контейнера \(row.displayName)")
            return nil
        } catch {
            let message = String(describing: error)
            imageActionError = message
            return message
        }
    }

    // MARK: Сборка образов

    /// Собрать образ из каталога с Dockerfile (контекст упаковывается в tar
    /// и уходит в `POST /build` гостевого агента). `imageBuildLog` обновляется
    /// построчно; `imageBuildResultID` — id собранного образа.
    @discardableResult
    func buildImage(
        directory: URL,
        tags: [String],
        dockerfile: String = "Dockerfile",
        buildArgs: [String: String] = [:]
    ) async -> String? {
        await performBuild(tags: tags) { client, progress in
            try await client.buildImage(
                directory: directory,
                tags: tags,
                dockerfile: dockerfile,
                buildArgs: buildArgs,
                progress: progress
            )
        }
    }

    /// Собрать образ из файлов контекста (`[путь: содержимое]`).
    @discardableResult
    func buildImage(
        files: [String: Data],
        tags: [String],
        dockerfile: String = "Dockerfile",
        buildArgs: [String: String] = [:]
    ) async -> String? {
        await performBuild(tags: tags) { client, progress in
            try await client.buildImage(
                files: files,
                tags: tags,
                dockerfile: dockerfile,
                buildArgs: buildArgs,
                progress: progress
            )
        }
    }

    /// Собрать образ из готового tar-контекста.
    @discardableResult
    func buildImage(
        contextTar: URL,
        tags: [String],
        dockerfile: String = "Dockerfile",
        buildArgs: [String: String] = [:]
    ) async -> String? {
        await performBuild(tags: tags) { client, progress in
            try await client.buildImage(
                contextTar: contextTar,
                tags: tags,
                dockerfile: dockerfile,
                buildArgs: buildArgs,
                progress: progress
            )
        }
    }

    private func performBuild(
        tags: [String],
        operation: (DockerClient, @escaping @Sendable (String) -> Void) async throws -> DockerBuildResult
    ) async -> String? {
        guard status.isReady, handle.current != nil else {
            let message = "Включите ВМ: сборка выполняется в гостевом Docker"
            imageBuildError = message
            return message
        }
        guard !imageBuildActive else { return "Сборка образа уже идёт" }
        guard !tags.isEmpty else {
            imageBuildError = "Укажите тег образа"
            return imageBuildError
        }
        imageBuildActive = true
        imageBuildLog = ""
        imageBuildError = nil
        imageBuildResultID = nil
        defer { imageBuildActive = false }
        let client = dockerClient
        do {
            let result = try await operation(client) { [weak self] line in
                Task { @MainActor [weak self] in
                    self?.imageBuildLog += line + "\n"
                    if let self, self.imageBuildLog.count > 300_000 {
                        self.imageBuildLog = String(self.imageBuildLog.suffix(300_000))
                    }
                }
            }
            imageBuildLog = result.log
            imageBuildResultID = result.imageID
            log.info("образы", "образ \(tags.first ?? "") собран: \(result.imageID.prefix(19))")
            refreshDocker(reason: "сборка образа")
            return nil
        } catch {
            let message = (error as? DockerBuildError)?.description ?? String(describing: error)
            imageBuildError = message
            imageBuildLog += "\nОШИБКА: " + message + "\n"
            log.warn("образы", "сборка не удалась: \(message)")
            return message
        }
    }

    // MARK: Образы: инспекция, теги, очистка, сохранение и загрузка

    @discardableResult
    func inspectImage(_ nameOrID: String) async -> String? {
        guard canOperate else { return "Включите ВМ: инспекция образа работает в гостевом Docker" }
        do {
            let details = try await dockerClient.inspectImage(name: nameOrID)
            imageInspectDetails[nameOrID] = details
            imageInspectError = nil
            return nil
        } catch {
            let message = String(describing: error)
            imageInspectError = message
            return message
        }
    }

    @discardableResult
    func tagImage(name: String, repo: String, tag: String = "latest") async -> String? {
        guard canOperate else { return "Включите ВМ: тег образа работает в гостевом Docker" }
        let cleanRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRepo.isEmpty else { return "Укажите repo" }
        do {
            try await dockerClient.tagImage(name: name, repo: cleanRepo, tag: tag)
            imageActionError = nil
            log.info("образы", "образу \(name) поставлен тег \(cleanRepo):\(tag)")
            refreshDocker(reason: "тег образа")
            return nil
        } catch {
            let message = String(describing: error)
            imageActionError = message
            return message
        }
    }

    @discardableResult
    func pruneImages() async -> String? {
        guard canOperate else { return "Включите ВМ: очистка образов работает в гостевом Docker" }
        do {
            let result = try await dockerClient.pruneImages()
            lastPrunedBytes = result.spaceReclaimed
            lastPrunedImages = result.deleted
            imageActionError = nil
            log.info("образы", "очистка: удалено \(result.deleted.count), освобождено \(result.spaceReclaimed) Б")
            refreshDocker(reason: "очистка образов")
            return nil
        } catch {
            let message = String(describing: error)
            imageActionError = message
            return message
        }
    }

    /// Сохранить образы в OCI image layout tar (файл пишется потоково,
    /// прогресс — в `imageSaveProgress`).
    @discardableResult
    func saveImages(names: [String], to url: URL) async -> String? {
        guard canOperate else { return "Включите ВМ: сохранение образов работает в гостевом Docker" }
        guard !names.isEmpty else { return "Не выбраны образы" }
        imageSaveProgress = 0
        do {
            try await dockerClient.saveImages(names: names, to: url) { [weak self] bytes in
                Task { @MainActor in self?.imageSaveProgress = bytes }
            }
            imageActionError = nil
            log.info("образы", "сохранено образов: \(names.count) → \(url.lastPathComponent)")
            return nil
        } catch {
            let message = String(describing: error)
            imageActionError = message
            return message
        }
    }

    /// Загрузить образы из OCI-архива (`POST /images/load`).
    @discardableResult
    func loadImage(fileAt url: URL) async -> String? {
        guard canOperate else { return "Включите ВМ: загрузка образов работает в гостевом Docker" }
        do {
            try await dockerClient.loadImage(fileAt: url)
            imageActionError = nil
            log.info("образы", "образы загружены из \(url.lastPathComponent)")
            refreshDocker(reason: "загрузка образов")
            return nil
        } catch {
            let message = String(describing: error)
            imageActionError = message
            return message
        }
    }

    // MARK: Система (info/df)

    func refreshSystemInfo() {
        Task { await loadSystemInfo() }
    }

    func loadSystemInfo() async {
        guard status.isReady, handle.current != nil else {
            systemInfoError = nil
            return
        }
        systemInfoLoading = true
        defer { systemInfoLoading = false }
        do {
            systemInfo = try await dockerClient.systemInfo()
            systemInfoError = nil
        } catch {
            systemInfoError = String(describing: error)
        }
    }

    func refreshDiskUsage() {
        Task { await loadDiskUsage() }
    }

    func loadDiskUsage() async {
        guard status.isReady, handle.current != nil else {
            diskUsageError = nil
            return
        }
        diskUsageLoading = true
        defer { diskUsageLoading = false }
        do {
            diskUsage = try await dockerClient.diskUsage()
            diskUsageError = nil
        } catch {
            diskUsageError = String(describing: error)
        }
    }
}

// MARK: - Рецепт, диагностика, каталог и расширение диска

@MainActor
extension EngineController {
    // MARK: Рецепт

    /// Экспортировать контейнер в текст рецепта (`compact` — для QR/буфера,
    /// `standard` — читаемый JSON). Секреты окружения вырезаются по умолчанию.
    func exportRecipe(
        for row: ContainerRow,
        format: RecipeFormat = .compact,
        includeSecrets: Bool = false
    ) -> String? {
        let container: LocalContainer?
        if let localID = row.localID {
            container = localContainers.first { $0.id == localID }
        } else {
            container = localContainers.first { $0.dockerID == row.dockerID && row.dockerID != nil }
        }
        guard let container else {
            recipeError = "Контейнер «\(row.displayName)» не найден в локальном хранилище"
            return nil
        }
        do {
            let text = try ContainerRecipe(container: container, includeSecrets: includeSecrets).encode(to: format)
            recipeError = nil
            return text
        } catch {
            recipeError = String(describing: error)
            return nil
        }
    }

    /// Экспортировать группу со всеми её контейнерами.
    func exportRecipe(
        for group: LocalGroup,
        format: RecipeFormat = .compact,
        includeSecrets: Bool = false
    ) -> String? {
        let members = localContainers.filter { $0.groupID == group.name }
        guard !members.isEmpty else {
            recipeError = "В группе «\(group.name)» нет контейнеров"
            return nil
        }
        do {
            let text = try ContainerRecipe(group: group, containers: members, includeSecrets: includeSecrets).encode(to: format)
            recipeError = nil
            return text
        } catch {
            recipeError = String(describing: error)
            return nil
        }
    }

    /// Импортировать рецепт из текста (стандартный JSON или `stead1:…`).
    /// Контейнеры сохраняются локально в состоянии `pending`, группа
    /// создаётся при необходимости; при работающем Docker идёт синхронизация.
    @discardableResult
    func importRecipe(_ text: String) async -> String? {
        let recipe: ContainerRecipe
        do {
            recipe = try ContainerRecipe.parse(from: text)
        } catch {
            let message = String(describing: error)
            recipeError = message
            return message
        }
        var list = (try? localStore.containers()) ?? localContainers
        var groups = (try? localStore.groups()) ?? containerGroups
        let existingNames = Set(list.map(\.name))
        let imported = recipe.makeLocalContainers()
        var groupResult: String?
        if let group = imported.group, !groups.contains(where: { $0.name == group.name }) {
            if status.isReady, handle.current != nil {
                if let error = await createGroup(name: group.name) {
                    recipeError = error
                    return error
                }
                groups = containerGroups
            } else {
                groups.append(group)
                groups.sort { $0.name < $1.name }
                do {
                    try localStore.saveGroups(groups)
                } catch {
                    let message = String(describing: error)
                    recipeError = message
                    return message
                }
                containerGroups = groups
                groupsKnown = true
            }
        }
        var added: [LocalContainer] = []
        for var container in imported.containers {
            if existingNames.contains(container.name) {
                groupResult = "Контейнер «\(container.name)» уже есть — переименуйте его или удалите старый"
                recipeError = groupResult
                return groupResult
            }
            container.name = Self.uniqueRecipeContainerName(base: container.name, existing: existingNames.union(Set(added.map(\.name))))
            added.append(container)
            list.append(container)
        }
        do {
            try localStore.saveContainers(list)
        } catch {
            let message = String(describing: error)
            recipeError = message
            return message
        }
        loadLocalState()
        recipeError = nil
        log.info("рецепт", "импортировано контейнеров: \(added.count)\(recipe.group.map { ", группа \($0)" } ?? "")")
        if canOperate {
            syncWithDocker(reason: "импорт рецепта")
        }
        return groupResult
    }

    private static func uniqueRecipeContainerName(base: String, existing: Set<String>) -> String {
        var name = base
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        name = String(name.unicodeScalars.map { safe.contains($0) ? Character($0) : "-" })
        if name.isEmpty { name = "container" }
        if name.count > 64 { name = String(name.prefix(64)) }
        if !existing.contains(name) { return name }
        var suffix = 2
        while true {
            let tail = "-\(suffix)"
            let head = String(name.prefix(max(1, 64 - tail.count)))
            let candidate = head + tail
            if !existing.contains(candidate) { return candidate }
            suffix += 1
        }
    }

    // MARK: Диагностика

    /// Собрать zip с диагностикой (журнал движка, сессии, qemu/console,
    /// состояние, версия, модель устройства, реестры без токенов) и вернуть
    /// путь к готовому файлу. Готовый URL также лежит в `diagnosticsBundleURL`.
    @discardableResult
    func makeDiagnosticsBundle() -> URL? {
        guard !diagnosticsBuilding else { return diagnosticsBundleURL }
        diagnosticsBuilding = true
        diagnosticsError = nil
        defer { diagnosticsBuilding = false }
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let infoMap: [String: String] = [
            "app": SteadConfig.App.displayName,
            "bundleID": SteadConfig.App.bundleID,
            "version": version,
            "build": build,
            "deviceModel": DiagnosticsInfo.deviceModel(),
            "osVersion": DiagnosticsInfo.osVersion(),
            "enginePhase": status.phase.rawValue,
            "engineDetail": status.detail,
            "plannedMemoryMB": String(plannedMemoryMB),
            "plannedCPUs": String(plannedCPUs),
            "swapMB": String(swapMB),
            "dataDiskBytes": String(GuestAssets.fileSize(paths.dataDisk)),
            "imagesDiskBytes": String(GuestAssets.fileSize(paths.imagesDisk)),
            "masterDiskBytes": String(GuestAssets.fileSize(paths.guestDisk)),
            "goldenPresent": store.filesPresent ? "yes" : "no",
            "registryAccounts": registryAccounts.map(\.displayHost).joined(separator: ", "),
        ]
        let statusText = [
            "phase=\(status.phase.rawValue)",
            "detail=\(status.detail)",
            "source=\(status.source?.rawValue ?? "-")",
            "dockerPort=\(status.dockerPort)",
            "busy=\(busy)",
            "operationBusy=\(operationBusy)",
            "containers=\(localContainers.count)",
            "images=\(localImages.count)",
        ].joined(separator: "\n")
        let bundle = DiagnosticsBundle.collect(
            engineLog: log.currentText(),
            qemuLog: paths.qemuLog,
            consoleLog: paths.consoleLog,
            sessionsDirectory: paths.logsDir,
            statusText: statusText,
            info: infoMap,
            registryAccounts: registryAccounts
        )
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let directory = paths.root.appendingPathComponent("Diagnostics", isDirectory: true)
        let url = directory.appendingPathComponent("stead-diagnostics-\(formatter.string(from: Date())).zip")
        do {
            try bundle.writeZip(to: url)
            diagnosticsBundleURL = url
            log.info("диагностика", "собран архив \(url.lastPathComponent): \(bundle.files.count) файлов, \(bundle.totalBytes) Б")
            return url
        } catch {
            diagnosticsError = String(describing: error)
            log.warn("диагностика", "архив не собран: \(diagnosticsError ?? "")")
            return nil
        }
    }

    func clearDiagnosticsBundle() {
        diagnosticsBundleURL = nil
        diagnosticsError = nil
    }

    // MARK: Каталог Docker Hub

    /// Загрузить динамические категории с Docker Hub (кэш с TTL, офлайн-фолбэк).
    func loadCatalogCategories(refresh: Bool = false) async {
        catalogCategoriesLoading = true
        defer { catalogCategoriesLoading = false }
        let result = await catalogClient.loadCategories(refresh: refresh)
        if !result.categories.isEmpty {
            catalogCategories = result.categories
        }
        catalogOffline = result.offline
        catalogError = result.error
        if let cache = await catalogClient.readCache() {
            catalogUpdatedAt = cache.categoriesUpdatedAt ?? catalogUpdatedAt
        }
    }

    /// Загрузить категорию каталога: свежий кэш, сеть или офлайн-фолбэк.
    func loadCatalog(categoryID: String, refresh: Bool = false) async {
        if categoryID.isEmpty {
            if catalogCategories.isEmpty {
                await loadCatalogCategories(refresh: false)
            }
            if let first = catalogCategories.first {
                await loadCatalog(category: first, refresh: refresh)
            }
            return
        }
        if catalogCategories.isEmpty {
            await loadCatalogCategories(refresh: false)
        }
        guard let category = catalogCategories.first(where: { $0.id == categoryID }) else {
            catalogError = "Неизвестная категория «\(categoryID)»"
            return
        }
        await loadCatalog(category: category, refresh: refresh)
    }

    /// Первая страница категории: сбрасывает накопленные страницы, ошибку
    /// догрузки и ставит `catalogHasMore[category.id]`.
    func loadCatalog(category: CatalogCategory, refresh: Bool = false) async {
        let sequence = (catalogSequences[category.id] ?? 0) + 1
        catalogSequences[category.id] = sequence
        catalogPages[category.id] = 1
        catalogHasMore[category.id] = false
        catalogLoadingMore = false
        catalogMoreError = nil
        catalogLoading = true
        let result = await catalogClient.load(category: category, page: 1, refresh: refresh)
        guard catalogSequences[category.id] == sequence else { return }
        catalogLoading = false
        catalogRepositories[category.id] = result.repositories
        catalogHasMore[category.id] = result.hasMore
        catalogPages[category.id] = result.page > 0 ? result.page : 1
        catalogOffline = result.offline
        catalogError = result.error
        if let cache = await catalogClient.readCache() {
            catalogUpdatedAt = cache.updatedAt
        }
    }

    /// Догрузить следующую страницу категории. Повторный вызов во время
    /// загрузки — no-op; при ошибке уже показанный список не меняется,
    /// текст ошибки остаётся в `catalogMoreError` для кнопки «Повторить».
    func loadMoreCatalog(categoryID: String) async {
        guard !catalogLoadingMore, !catalogLoading else { return }
        guard catalogHasMore[categoryID] == true else { return }
        guard let category = catalogCategories.first(where: { $0.id == categoryID }) else {
            catalogMoreError = "Неизвестная категория «\(categoryID)»"
            return
        }
        let sequence = catalogSequences[categoryID] ?? 0
        let nextPage = (catalogPages[categoryID] ?? 1) + 1
        catalogLoadingMore = true
        catalogMoreError = nil
        let result = await catalogClient.load(category: category, page: nextPage, refresh: false)
        guard catalogSequences[categoryID] == sequence else { return }
        catalogLoadingMore = false
        if let error = result.error {
            catalogMoreError = error
            return
        }
        let existing = catalogRepositories[categoryID] ?? []
        catalogRepositories[categoryID] = CatalogPaging.merge(
            existing: existing,
            incoming: result.repositories
        )
        catalogPages[categoryID] = result.page > 0 ? result.page : nextPage
        catalogHasMore[categoryID] = result.hasMore
        catalogMoreError = nil
    }

    /// Поднять каталог и категории из кэша без сети. Кэш хранит первые
    /// страницы, поэтому для непустых категорий `catalogHasMore = true` —
    /// следующая страница запросится из сети при прокрутке.
    func loadCachedCatalog() async {
        catalogLoadingMore = false
        catalogMoreError = nil
        if let cache = await catalogClient.readCache() {
            catalogRepositories = cache.repositories
            catalogHasMore = [:]
            catalogPages = [:]
            for (id, repositories) in cache.repositories where !repositories.isEmpty {
                catalogHasMore[id] = true
                catalogPages[id] = 1
            }
            if !cache.categories.isEmpty {
                catalogCategories = cache.categories
            }
            catalogUpdatedAt = cache.updatedAt
            catalogOffline = false
            catalogError = nil
        } else {
            catalogRepositories = [:]
            catalogHasMore = [:]
            catalogPages = [:]
            catalogUpdatedAt = nil
            catalogOffline = true
            catalogError = nil
        }
    }

    /// Поиск по всем образам Docker Hub. Устаревший ответ игнорируется, если
    /// за время запроса начат более новый поиск.
    func searchCatalog(query rawQuery: String, refresh: Bool = false) async {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        catalogSearchSequence &+= 1
        let sequence = catalogSearchSequence
        catalogSearchQuery = query
        catalogSearchPage = 1
        catalogSearchHasMore = false
        catalogSearchMoreError = nil
        catalogSearchLoadingMore = false
        guard !query.isEmpty else {
            catalogSearchResults = []
            catalogSearchLoading = false
            catalogSearchError = nil
            return
        }
        catalogSearchLoading = true
        catalogSearchError = nil
        let result = await catalogClient.search(query: query, page: 1, refresh: refresh)
        guard sequence == catalogSearchSequence else { return }
        if let error = result.error {
            log.warn("каталог", "поиск «\(query)» не удался: \(error)")
        } else {
            log.info("каталог", "поиск «\(query)»: \(result.repositories.count) результатов, стр. \(result.page), есть ещё: \(result.hasMore)")
        }
        catalogSearchResults = result.repositories
        catalogSearchError = result.error
        catalogSearchHasMore = result.hasMore
        catalogSearchPage = result.page > 0 ? result.page : 1
        catalogSearchLoading = false
    }

    /// Догрузить следующую страницу поиска. При смене запроса/очистке/refresh
    /// старый ответ отбрасывается по `catalogSearchSequence`; при ошибке
    /// показанные результаты остаются, ошибка — в `catalogSearchMoreError`.
    func loadMoreCatalogSearch() async {
        guard !catalogSearchLoadingMore, !catalogSearchLoading else { return }
        guard catalogSearchHasMore else { return }
        let query = catalogSearchQuery
        guard !query.isEmpty else { return }
        let sequence = catalogSearchSequence
        let nextPage = catalogSearchPage + 1
        catalogSearchLoadingMore = true
        catalogSearchMoreError = nil
        let result = await catalogClient.search(query: query, page: nextPage, refresh: false)
        guard sequence == catalogSearchSequence, query == catalogSearchQuery else { return }
        catalogSearchLoadingMore = false
        if let error = result.error {
            log.warn("каталог", "поиск «\(query)» стр. \(nextPage) не удался: \(error)")
            catalogSearchMoreError = error
            return
        }
        catalogSearchResults = CatalogPaging.merge(
            existing: catalogSearchResults,
            incoming: result.repositories
        )
        catalogSearchPage = result.page > 0 ? result.page : nextPage
        catalogSearchHasMore = result.hasMore
        catalogSearchMoreError = nil
    }

    /// Полное описание образа с Docker Hub (английский README целиком).
    /// Результат кладётся в `catalogImageInfo[reference]`, ошибка — в
    /// `catalogImageInfoErrors[reference]`.
    @discardableResult
    func fetchCatalogImageInfo(reference rawReference: String, refresh: Bool = false) async -> CatalogImageInfo? {
        let reference = rawReference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reference.isEmpty else { return nil }
        let sequence = (catalogImageInfoSequences[reference] ?? 0) + 1
        catalogImageInfoSequences[reference] = sequence
        catalogImageInfoLoading.insert(reference)
        catalogImageInfoErrors[reference] = nil
        let result = await catalogClient.imageInfo(reference: reference, refresh: refresh)
        guard catalogImageInfoSequences[reference] == sequence else {
            return catalogImageInfo[reference]
        }
        catalogImageInfoLoading.remove(reference)
        if let info = result.info {
            catalogImageInfo[reference] = info
        }
        if let error = result.error {
            catalogImageInfoErrors[reference] = error
        } else {
            catalogImageInfoErrors[reference] = nil
        }
        return result.info ?? catalogImageInfo[reference]
    }

    // MARK: Диск данных, golden и сброс движка

    /// Перечитать размер `data.img` с диска.
    func refreshDataDiskSize() {
        dataDiskSizeBytes = GuestAssets.fileSize(paths.dataDisk)
    }

    /// Остановить QEMU и сбросить состояние приложения для пересоздания
    /// движка/снимка. Возвращает текст ошибки, если QEMU не удалось снять.
    private func stopEngineForReset() -> String? {
        monitorTask?.cancel()
        monitorTask = nil
        foregroundRefreshTask?.cancel()
        foregroundRefreshTask = nil
        if let instance = handle.current {
            if QEMU.isAlive(instance) {
                _ = QEMU.pause(instance)
                let rc = QEMU.stop(instance)
                if rc != 0, QEMU.isAlive(instance) {
                    return "QEMU не остановился: \(QEMU.lastError)"
                }
            }
            handle.set(nil)
            handle.stopConsole()
        }
        forwardedPorts = []
        forwardedBindAddresses = [:]
        warnedForwardPorts.removeAll()
        lastLoggedImagesSignature = nil
        lastLoggedContainersSignature = nil
        clearAllStartTracking()
        dockerImages = []
        dockerImagesKnown = false
        dockerContainers = []
        dockerContainersKnown = false
        markRunningContainersStoppedLocally()
        busy = false
        operationBusy = false
        operationStage = ""
        readySeconds = nil
        status = EngineStatus()
        return nil
    }

    private func removeGoldenDirectory() {
        let manager = FileManager.default
        for url in [paths.goldenDir, paths.snapshotsDir.appendingPathComponent("golden.tmp", isDirectory: true)] {
            try? manager.removeItem(at: url)
        }
        try? manager.removeItem(at: paths.stateWork)
    }

    /// Ждать окончания запуска/остановки движка.
    private func waitForEngineIdle(timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while (busy || operationBusy || dockerSyncing) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    /// Пересоздать золотой снимок: остановить ВМ, удалить golden и заново
    /// пройти холодную загрузку (новый снимок снимется автоматически).
    @discardableResult
    func recreateGoldenSnapshot() async -> String? {
        guard !busy, !operationBusy, !engineResetActive else {
            return "Дождитесь завершения текущей операции"
        }
        guard templates != nil else { return "В сборке нет гостевых файлов" }
        engineResetActive = true
        defer { engineResetActive = false }
        if let error = stopEngineForReset() {
            return error
        }
        log.info("golden", "пересоздаю золотой снимок (сброс движка)")
        removeGoldenDirectory()
        launch()
        await waitForEngineIdle(timeout: EngineRunner.coldTimeout + 180)
        if status.phase == .failed {
            return "Золотой снимок не пересоздан: \(status.detail)"
        }
        if status.phase != .ready {
            return "Не дождался готовности движка после сброса"
        }
        return nil
    }

    /// Сбросить движок и пересоздать золотой снимок (кнопка «Сбросить движок»).
    @discardableResult
    func resetEngine() async -> String? {
        await recreateGoldenSnapshot()
    }

    /// Расширить `data.img` до `gigabytes` гигабайт, пересоздать golden и
    /// сбросить движок; после старта гость расширяет файловую систему
    /// (`resize2fs /dev/vdb`), `dataDiskSizeBytes` получает новый размер.
    @discardableResult
    func extendDataDisk(toGB gigabytes: Int) async -> String? {
        guard !busy, !operationBusy, !dataDiskResizeActive else {
            return "Дождитесь завершения текущей операции"
        }
        guard gigabytes > 0, gigabytes <= 4096 else {
            return "Недопустимый размер диска: \(gigabytes) ГБ"
        }
        guard templates != nil else { return "В сборке нет гостевых файлов" }
        let target = UInt64(gigabytes) * 1024 * 1024 * 1024
        let current = GuestAssets.fileSize(paths.dataDisk)
        guard UInt64(max(0, current)) < target else {
            return "Диск данных уже не меньше \(gigabytes) ГБ"
        }
        dataDiskResizeActive = true
        dataDiskResizeError = nil
        defer { dataDiskResizeActive = false }
        if let error = stopEngineForReset() {
            dataDiskResizeError = error
            return error
        }
        let oldMB = current / (1024 * 1024)
        do {
            let newBytes = try StateDisk.resize(paths.dataDisk, toBytes: target)
            dataDiskSizeBytes = Int64(newBytes)
            log.info("диск", "data.img расширен: \(oldMB) МБ → \(newBytes / (1024 * 1024)) МБ; золотой снимок пересоздаётся")
        } catch {
            let message = String(describing: error)
            dataDiskResizeError = message
            log.error("диск", "расширение data.img не удалось: \(message)")
            return message
        }
        removeGoldenDirectory()
        log.info("golden", "золотой снимок пересоздаю под новый размер data.img")
        launch()
        await waitForEngineIdle(timeout: EngineRunner.coldTimeout + 180)
        if status.phase == .failed {
            let message = "Диск расширен, но ВМ не запустилась: \(status.detail)"
            dataDiskResizeError = message
            return message
        }
        if status.isReady {
            do {
                let resized = try await dockerClient.resizeGuestDataDisk()
                if resized.fsBytes > 0 {
                    dataDiskSizeBytes = resized.fsBytes
                }
                log.info("диск", "гость расширил ФС: \(resized.fsBytes / (1024 * 1024)) МБ (\(resized.device))")
            } catch {
                log.warn("диск", "гость не ответил resize2fs: \(error)")
            }
        }
        return nil
    }
}
