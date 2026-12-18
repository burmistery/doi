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

enum EngineRunner {
    /// 1536 МБ, а не 2048: на iPhone 16 Pro при 2048 МБ + контейнере с /dev/shm 1 ГБ
    /// приложение убил jetsam (лимит на процесс ≈ 3,3 ГБ, включая TCI-буферы QEMU).
    /// Производительность Doom упирается в интерпретатор TCI, а не в RAM.
    static let memoryMB = SteadConfig.VM.memoryMB
    static let cpuCount = SteadConfig.VM.cpus
    static let coldTimeout: TimeInterval = SteadConfig.VM.coldTimeout
    static let restoreTimeout: TimeInterval = SteadConfig.VM.restoreTimeout

    /// QEMUKit пишет в qemu.log и штатные вехи запуска/остановки движка, и
    /// ошибки. Вехи не должны выглядеть предупреждениями в журнале сеанса.
    nonisolated static func qemuLogLineIsWarning(_ line: String) -> Bool {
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
        let golden = store.isUsable(guestIdentity: identity, memoryMB: memoryMB, cpus: cpuCount)
        if golden {
            status.phase = .preparing
            status.detail = "готовлю образы на диске iPhone"
            await report(status)
            log.info("образы", "готовлю containerd на images.img (ВМ выключена, гость не запускается)")
            log.info("memory", "память до подготовки образов: \(EngineController.footprintMB()) МБ")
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
                log.info("memory", "память после подготовки образов: \(EngineController.footprintMB()) МБ (за \(elapsed(since: syncStart)) с)")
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
                memoryMB: memoryMB,
                cpus: cpuCount,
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
            memoryMB: memoryMB,
            cpus: cpuCount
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
        guard QEMU.pause(instance) == 0 else {
            return await failed("пауза перед восстановлением: \(QEMU.lastError)")
        }

        log.info("образы", "готовлю containerd на images.img (ВМ выключена, гость не запускается)")
        log.info("memory", "память до подготовки образов (движок на паузе): \(EngineController.footprintMB()) МБ")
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
            log.info("memory", "память после подготовки образов (движок на паузе): \(EngineController.footprintMB()) МБ (за \(elapsed(since: syncStart)) с)")
        } catch {
            return await failed("подготовка образов на images.img: \(error)")
        }

        log.info("golden", "золотой снапшот на месте — восстанавливаю раннее состояние ВМ в текущем движке")
        status.phase = .restoring
        status.detail = "восстанавливаю золотой снапшот"
        await report(status)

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
    /// Идёт импорт/создание отложенных контейнеров в Docker.
    @Published var dockerSyncing = false
    /// Операция с Docker API: скачивание образа, создание/удаление контейнера.
    @Published var operationBusy = false
    @Published var operationStage = ""
    @Published var operationError: String?
    @Published var pullProgress: DockerPullProgress?
    @Published var containerLogsVisible = false
    @Published var containerLogsTitle = ""
    @Published var containerLogsText = ""
    @Published var containerLogsLoading = false
    @Published var containerLogsError: String?

    let paths: SteadPaths
    private let templates: GuestTemplates?
    private let assets: GuestAssets
    private let store: GoldenSnapshotStore
    private let localStore: LocalStore
    private let log: EngineLog
    /// QMP через Unix-сокет в коротком временном каталоге контейнера; nil —
    /// fallback на TCP loopback (путь не влез в `sun_path`).
    private let monitorSocketPath: String?
    private let handle = EngineHandle()
    private let clock = ActiveTimeClock()
    /// Приложение уходило в фон при живом движке: таймауты ожидания замирают.
    private var backgroundSuspended = false
    private var foregroundRefreshTask: Task<Void, Never>?
    private var restoreRefreshTask: Task<Void, Never>?
    private var containerLogsTask: Task<Void, Never>?
    private var containerLogsTarget: String?
    private var started = false
    private var monitorTask: Task<Void, Never>?
    /// Порты, которые приложение уже пробросило с телефона в гостя через QEMU.
    private var forwardedPorts: Set<Int> = []
    /// Последние подписи списков Docker: неизменившийся список не пишется в
    /// журнал повторно (опрос раз в 2 с иначе засыпал бы лог строками).
    private var lastLoggedImagesSignature: String?
    private var lastLoggedContainersSignature: String?
    private var warnedForwardPorts: Set<Int> = []
    /// Локальный id контейнера, который владелец попросил запустить при
    /// выключенной ВМ: запуск выполнится после готовности Docker и синхронизации.
    private var pendingStartContainerID: String?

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

        log.info("app", "\(SteadConfig.App.displayName) запущен")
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

    /// Приложение открылось: ВМ сама не стартует — только по кнопке.
    /// Локальные образы и контейнеры уже на iPhone; состояние ВМ — выключена.
    func startOnAppear() {
        guard !started else { return }
        started = true
        log.info("app", "ВМ сама не запускается: подготовка образов и контейнеров идёт на iPhone, запуск — по кнопке")
        let previousQEMU = LogTail.lastLines(at: paths.qemuLog, maxLines: 10)
        let previousWarnings = previousQEMU.filter { EngineRunner.qemuLogLineIsWarning($0) }
        if !previousWarnings.isEmpty {
            log.warn("qemu", "хвост qemu.log прошлого запуска (до аварийного выхода): " + previousWarnings.joined(separator: " | "))
        }
        try? FileManager.default.removeItem(at: paths.qemuLog)
        log.info("memory", "память приложения при запуске: \(Self.footprintMB()) МБ")
        loadLocalState()
        refreshLog()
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
    func canStartContainer(_ row: ContainerRow) -> Bool {
        canLocalOperate && !busy && !dockerSyncing && !row.isRunning
    }

    /// Кнопка остановки контейнера. Доступна только у запущенного контейнера
    /// при готовом Docker API.
    func canStopContainer(_ row: ContainerRow) -> Bool {
        canLocalOperate && !busy && !dockerSyncing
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

    /// Включить ВМ, если она ещё не запущена: восстановить golden в живом
    /// движке или выполнить холодный запуск. Контейнеры при этом не запускаются
    /// (если `containers.autoStart` выключен).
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
            guard store.isUsable(guestIdentity: identity, memoryMB: EngineRunner.memoryMB, cpus: EngineRunner.cpuCount) else {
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
        let ports = forwardedPorts
        forwardedPorts = []
        warnedForwardPorts.removeAll()
        lastLoggedImagesSignature = nil
        lastLoggedContainersSignature = nil
        pendingStartContainerID = nil
        // Указатель на C-объект QEMU неизменяем; доступ к нему сериализует
        // сам QEMUKit, поэтому его можно передать фоновой задаче.
        nonisolated(unsafe) let engine = instance
        log.info("engine", "выключение ВМ: \(reason)")
        refreshLog()
        Task.detached(priority: .userInitiated) { [weak self] in
            for port in ports.sorted() {
                _ = QEMU.removeForward(engine, rule: "tcp:0.0.0.0:\(port)")
            }
            let failure = await EngineRunner.suspendGuest(instance: engine, log: log)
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
        log.info("engine", "ресурсы ВМ: \(EngineRunner.memoryMB) МБ RAM, \(EngineRunner.cpuCount) vCPU, TCG (TCI), tb-size \(SteadConfig.VM.tbSizeMB) МБ")
        log.info("memory", "память приложения до восстановления ВМ: \(Self.footprintMB()) МБ")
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
        log.info("образы", "Docker (\(reason)): образов \(list.count)")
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
            log.info("контейнеры", "Docker (\(reason)): \(summary)")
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
        let reserved: Set<Int> = Set([
            Int(SteadConfig.Ports.hostDocker),
            Int(SteadConfig.Ports.hostMonitor),
            Int(SteadConfig.Ports.hostControl),
        ])
        var wanted: Set<Int> = []
        for container in containers where container.isRunning {
            for port in container.publicPorts where !reserved.contains(port) {
                wanted.insert(port)
            }
        }
        var added: [Int] = []
        for port in wanted.subtracting(forwardedPorts).sorted() {
            let rule = "tcp:0.0.0.0:\(port)-:\(port)"
            if QEMU.addForward(instance, rule: rule) == 0 {
                forwardedPorts.insert(port)
                warnedForwardPorts.remove(port)
                added.append(port)
            } else if warnedForwardPorts.insert(port).inserted {
                log.warn("порты", "проброс порта \(port) не добавлен: \(QEMU.lastError)")
            }
        }
        var removed: [Int] = []
        let stale = forwardedPorts.subtracting(wanted)
        for port in stale.sorted() {
            let rule = "tcp:0.0.0.0:\(port)"
            if QEMU.removeForward(instance, rule: rule) == 0 {
                removed.append(port)
            }
            forwardedPorts.remove(port)
            warnedForwardPorts.remove(port)
        }
        if !added.isEmpty || !removed.isEmpty {
            var parts: [String] = []
            if !added.isEmpty { parts.append("добавлены \(added.map(String.init).joined(separator: ", "))") }
            if !removed.isEmpty { parts.append("сняты \(removed.map(String.init).joined(separator: ", "))") }
            log.info("порты", "пробросы портов (\(parts.joined(separator: "; ")))")
            refreshLog()
        }
    }

    /// Скачать образ напрямую из реестра в OCI-хранилище на iPhone: это не
    /// требует Docker. При выключенной ВМ образ сразу раскладывается в
    /// containerd на images.img силами iPhone; гость для этого не запускается.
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
        let paths = self.paths
        let log = self.log
        let pendingRemovals = (try? localStore.pendingDeletes())?.imageReferences ?? []
        // ВМ выключена не потому, что handle.current == nil: с внутренним
        // снимком движок остаётся жив на паузе. Готовим images.img без гостя,
        // когда Docker не готов (ВМ выключена/на паузе).
        let vmOffline = !(status.isReady && handle.current != nil)
        log.info("образы", "скачивание образа напрямую из реестра (OCI, без Docker): \(reference)")
        log.info("memory", "память до скачивания \(reference): \(Self.footprintMB()) МБ")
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
                log.info(
                    "memory",
                    "память после скачивания \(reference) (OCI на iPhone): \(Self.footprintMB()) МБ"
                )
                if vmOffline {
                    await MainActor.run {
                        self?.operationStage = "готовлю образ в containerd на images.img"
                        self?.pullProgress = DockerPullProgress(statusText: "раскладываю образ на диске iPhone (containerd, без запуска ВМ)")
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
                    log.info("memory", "память после раскладки \(reference) в containerd: \(Self.footprintMB()) МБ")
                } else {
                    log.info("образы", "образ сохранён на iPhone; в containerd на images.img попадёт после выключения ВМ")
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
                    if self.status.isReady, self.handle.current != nil {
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
        shmSizeMB rawShmSizeMB: String = ""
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
            let reserved: Set<Int> = Set([
                Int(SteadConfig.Ports.hostDocker),
                Int(SteadConfig.Ports.hostMonitor),
                Int(SteadConfig.Ports.hostControl),
            ])
            if reserved.contains(hostPort) {
                operationError = "порт \(hostPort) занят служебными портами Docker (\(SteadConfig.Ports.reservedRange))"
                return
            }
        }
        if containerPort == nil && hostPort != nil {
            operationError = "для проброса порта укажите оба порта"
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
        let container = LocalContainer(
            name: displayName,
            imageReference: image,
            command: command,
            arguments: arguments,
            environment: environment,
            containerPort: containerPort,
            hostPort: hostPort,
            shmSizeBytes: shmSizeBytes,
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
            "контейнер создан на iPhone: \(displayName), образ \(image), команда \(command.isEmpty ? "по умолчанию" : command.joined(separator: " ")), аргументы \(arguments.isEmpty ? "—" : arguments.joined(separator: " ")), порт \(containerPort.map(String.init) ?? "—")→\(hostPort.map(String.init) ?? "—")"
        )
        refreshLog()
        if status.isReady, handle.current != nil {
            syncWithDocker(reason: "после создания контейнера")
        } else {
            log.info("контейнеры", "ВМ выключена — контейнер \(displayName) создастся в Docker при включении ВМ и останется остановленным")
        }
    }

    /// Запустить контейнер. Если движок выключен, сначала включить ВМ, затем
    /// создать недостающие контейнеры и запустить выбранный.
    func startContainer(_ row: ContainerRow) {
        guard canStartContainer(row) else { return }
        operationError = nil
        if status.isReady, handle.current != nil {
            if let dockerID = row.dockerID {
                performStartContainer(row: row, dockerID: dockerID)
            } else if let localID = row.localID {
                pendingStartContainerID = localID
                log.info("контейнеры", "запуск контейнера \(row.displayName): контейнер ещё не создан в Docker — синхронизирую")
                refreshLog()
                syncWithDocker(reason: "перед запуском контейнера", onlyContainerID: localID)
            } else {
                let message = "у контейнера \(row.displayName) нет идентификатора в Docker"
                operationError = message
                log.error("контейнеры", message)
                refreshLog()
            }
            return
        }
        guard let key = row.localID ?? row.dockerID else {
            let message = "у контейнера \(row.displayName) нет локальной записи — включите ВМ вручную"
            operationError = message
            log.error("контейнеры", message)
            refreshLog()
            return
        }
        pendingStartContainerID = key
        log.info("контейнеры", "запуск контейнера \(row.displayName): движок выключен — сначала включаю ВМ")
        refreshLog()
        startEngineIfNeeded()
    }

    /// Остановить контейнер; если после этого не осталось запущенных
    /// контейнеров — выключить ВМ.
    func stopContainer(_ row: ContainerRow) {
        guard canStopContainer(row) else { return }
        operationError = nil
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
        log.info("контейнеры", "остановка контейнера \(row.displayName)")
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
                    log.info("контейнеры", "контейнер \(row.displayName) остановлен")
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

    private func performStartContainer(row: ContainerRow, dockerID: String) {
        guard !operationBusy else { return }
        operationBusy = true
        operationStage = "запускаю контейнер \(row.displayName)"
        let client = dockerClient
        let log = self.log
        let store = localStore
        let localID = row.localID
        log.info("контейнеры", "запуск контейнера \(row.displayName) в Docker")
        refreshLog()
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                // Образ мог быть удалён, пока контейнер остался: тогда он
                // скачивается из реестра в guest заново до запуска.
                if !row.image.isEmpty {
                    try await Self.ensureImageInDocker(
                        reference: row.image,
                        client: client,
                        log: log
                    )
                }
                try await client.startContainer(id: dockerID)
                if let localID {
                    Self.updateLocalContainer(localID, in: store) { container in
                        container.dockerID = dockerID
                        container.state = .running
                        container.error = nil
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    self.operationBusy = false
                    self.operationStage = ""
                    self.loadLocalState()
                    log.info("контейнеры", "контейнер \(row.displayName) запущен")
                    self.refreshLog()
                    self.refreshDocker(reason: "после запуска контейнера")
                }
            } catch {
                let message = String(describing: error)
                var missing = false
                if let localID {
                    if case DockerClientError.unexpectedStatus(let code, _) = error, code == 404 {
                        missing = true
                    }
                    Self.updateLocalContainer(localID, in: store) { container in
                        container.error = message
                        if missing {
                            container.state = .pending
                            container.dockerID = nil
                        }
                    }
                }
                let retryMissing = missing
                await MainActor.run {
                    guard let self else { return }
                    self.operationBusy = false
                    self.operationStage = ""
                    self.operationError = message
                    if retryMissing, let localID {
                        self.pendingStartContainerID = localID
                    }
                    self.loadLocalState()
                    log.error("контейнеры", "контейнер \(row.displayName) не запустился: \(message)")
                    self.refreshLog()
                    if retryMissing, let localID {
                        self.syncWithDocker(
                            reason: "контейнер не найден в Docker — ищу по имени",
                            onlyContainerID: localID
                        )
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
        pendingStartContainerID = nil
        guard let row = containerRows.first(where: {
            $0.localID == key || $0.dockerID == key || $0.id == key
        }) else {
            let message = "контейнер для отложенного запуска не найден"
            operationError = message
            log.error("контейнеры", message)
            refreshLog()
            return
        }
        guard !row.isRunning else {
            log.info("контейнеры", "контейнер \(row.displayName) уже запущен")
            refreshLog()
            return
        }
        guard let dockerID = row.dockerID else {
            let message = row.error ?? "контейнер \(row.displayName) не создан в Docker"
            operationError = message
            log.error("контейнеры", "запуск контейнера \(row.displayName) не выполнен: \(message)")
            refreshLog()
            return
        }
        performStartContainer(row: row, dockerID: dockerID)
    }

    private func failPendingStart(_ reason: String) {
        guard let key = pendingStartContainerID else { return }
        pendingStartContainerID = nil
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
    func deleteImageRow(_ row: ImageRow) {
        guard !operationBusy else { return }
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
            Task.detached(priority: .userInitiated) { [weak self] in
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
                    await MainActor.run {
                        guard let self else { return }
                        self.loadLocalState()
                        self.operationBusy = false
                        self.operationStage = ""
                        self.log.info("образы", "образ удалён: \(name)")
                        self.refreshLog()
                        self.refreshDocker(reason: "после удаления образа")
                        self.syncWithDocker(reason: "после удаления образа")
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
        Task.detached(priority: .userInitiated) { [weak self] in
            var failure: String?
            if vmOffline {
                do {
                    let syncReport = try ContainerdStore.sync(
                        imagesDisk: paths.imagesDisk,
                        layout: layout,
                        removing: pendingRemovals,
                        log: { message in logRef.info("образы", message) }
                    )
                    logRef.info("образы", "образ убран и из containerd на images.img: удалено образов \(syncReport.removedImages.count), блобов \(syncReport.removedContent.count), снапшотов \(syncReport.removedSnapshots.count)")
                } catch {
                    failure = String(describing: error)
                }
            }
            await MainActor.run {
                guard let self else { return }
                self.operationBusy = false
                self.operationStage = ""
                if let failure {
                    self.operationError = failure
                    self.log.error("образы", "удаление \(name) с диска iPhone не удалось: \(failure)")
                }
                if let dockerID = row.dockerID {
                    self.dockerImages.removeAll { $0.id == dockerID }
                }
                self.dockerImages.removeAll { image in
                    image.references.contains { ImageName.same($0, row.reference) }
                }
                self.loadLocalState()
                self.refreshLog()
            }
        }
    }

    /// Удалить контейнер: локальную запись и/или контейнер Docker. Без Docker
    /// запись убирается сразу, а удаление в Docker ждёт включения ВМ.
    func deleteContainerRow(_ row: ContainerRow) {
        guard !operationBusy else { return }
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
        let dockerReady = status.isReady && handle.current != nil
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
                    self.syncWithDocker(reason: "после удаления контейнера")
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
        let handleRef = handle
        let only = onlyContainerID
        log.info("docker", "синхронизация с Docker (\(reason))")
        Task.detached(priority: .userInitiated) { [weak self] in
            var pending = (try? store.pendingDeletes()) ?? PendingDeletes()
            if !pending.isEmpty {
                var remainingContainers: [String] = []
                for id in pending.containerIDs {
                    do {
                        try await client.removeContainer(id: id, force: true)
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
                    log.info("контейнеры", "записи iPhone синхронизированы с Docker")
                }
            }

            let containers = (try? store.containers()) ?? []
            let selected: [LocalContainer]
            if let only {
                selected = containers.filter {
                    $0.id == only || $0.dockerID == only || $0.name == only
                }
            } else {
                selected = containers.filter { $0.isPending }
            }
            for var container in selected where container.isPending {
                do {
                    try await Self.ensureImageInDocker(
                        reference: container.imageReference,
                        client: client,
                        log: log
                    )
                    let request = Self.dockerCreateRequest(for: container)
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
                                log.info("контейнеры", "контейнер \(container.displayName) уже есть в Docker — подхватываю его")
                                id = match.id
                            } else {
                                throw error
                            }
                        }
                        container.dockerID = id
                    }
                    let createdID = id
                    let autoStart = SteadConfig.Containers.autoStart
                    if autoStart {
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
                        log.info("контейнеры", "контейнер \(container.displayName) создан и запущен в Docker (\(createdID.prefix(12))): containers.autoStart=true")
                    } else {
                        container.state = .created
                        container.error = nil
                        try Self.updateContainer(container, in: store)
                        log.info("контейнеры", "контейнер \(container.displayName) создан в Docker (\(createdID.prefix(12))) и остановлен: containers.autoStart=false")
                    }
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

    private nonisolated static func dockerCreateRequest(for container: LocalContainer) -> DockerCreateContainerRequest {
        let fullCommand = container.fullCommand
        var request = DockerCreateContainerRequest(
            image: container.imageReference,
            cmd: fullCommand.isEmpty ? nil : fullCommand,
            env: container.environment.isEmpty ? nil : container.environment,
            hostConfig: .init(
                restartPolicy: .init(name: "unless-stopped"),
                shmSize: container.shmSizeBytes
            )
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
        for port in old.sorted() {
            _ = QEMU.removeForward(instance, rule: "tcp:0.0.0.0:\(port)")
        }
        forwardedPorts.removeAll()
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
        warnedForwardPorts.removeAll()
        lastLoggedImagesSignature = nil
        lastLoggedContainersSignature = nil
        let log = self.log
        log.info("app", "запуск ВМ")
        log.info("engine", "ресурсы ВМ: \(EngineRunner.memoryMB) МБ RAM, \(EngineRunner.cpuCount) vCPU, TCG (TCI), tb-size \(SteadConfig.VM.tbSizeMB) МБ")
        log.info("memory", "память приложения до запуска ВМ: \(EngineController.footprintMB()) МБ")

        let paths = self.paths
        let assets = self.assets
        let store = self.store
        let layout = localStore.layout
        let handle = self.handle
        let clock = self.clock
        let monitorSocketPath = self.monitorSocketPath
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
            startRestoreRefresh()
            return
        }
        loadLocalState()
        if let local = localContainers.first(where: { $0.id == key || $0.dockerID == key }),
           let dockerID = local.dockerID, !dockerID.isEmpty, !local.isPending {
            log.info("контейнеры", "Docker готов — запускаю выбранный контейнер без ожидания остальных")
            refreshLog()
            continuePendingStartIfNeeded()
        } else {
            syncWithDocker(reason: "перед запуском контейнера", onlyContainerID: key)
        }
    }

    // Docker API отвечает сразу после запуска, а контейнеры дозапускаются в
    // фоне: несколько раз перечитываем список, чтобы их состояние обновилось
    // в интерфейсе без ручного обновления. При containers.autoStart=false
    // дозапуска нет — опрос не нужен и не засоряет журнал.
    private func startRestoreRefresh() {
        restoreRefreshTask?.cancel()
        restoreRefreshTask = nil
        guard SteadConfig.Containers.autoStart else { return }
        restoreRefreshTask = Task { [weak self] in
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard !self.backgroundSuspended, !self.busy, !self.operationBusy,
                      self.status.phase == .ready else { continue }
                self.refreshDocker(reason: "дозапуск контейнеров")
            }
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
                    self.pendingStartContainerID = nil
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
        } else {
            viewedText = logText
        }
    }

    func copyViewed() {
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
