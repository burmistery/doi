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
                guard stead_qemu_flush_images_disk(instance) == 0 else {
                    let reason = String(cString: stead_qemu_last_error())
                    await resumeAfterFailure()
                    return await failed("сброс диска образов: \(reason)")
                }
                try? store.delete()
                log.info("golden", "золотой снапшот удалён")
                do {
                    // Диск образов отдельный и переживает сброс золотого
                    // снапшота: установленные образы не теряются.
                    try assets.resetDataDisk(templates: templates)
                } catch {
                    await resumeAfterFailure()
                    return await failed("сброс дисков: \(error)")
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
                // Диск образов отдельный и переживает сброс золотого снапшота.
                try assets.resetDataDisk(templates: templates)
            } catch {
                return await failed("сброс дисков: \(error)")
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

        if !golden {
            do {
                try assets.cleanupIncompleteTestInstall(templates: templates)
            } catch {
                log.warn("образы", "не удалось убрать незавершённую установку: \(error)")
            }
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

    /// Нативная установка тестового образа по кнопке: Dockerd/containerd
    /// останавливаются (freeze), iPhone пишет OCI-расклад и слои в ext4 (lwext4),
    /// затем Docker поднимается (thaw). Пока идёт распаковка слоёв, dockerd
    /// не запущен: образ регистрируется в containerd отдельным шагом `stage`.
    static func installTestImage(
        instance: OpaquePointer,
        paths: SteadPaths,
        templates: GuestTemplates,
        store: GoldenSnapshotStore,
        identity: String,
        log: EngineLog,
        progress: @escaping @Sendable (String) async -> Void = { _ in }
    ) async -> String? {
        guard let archive = templates.testImageArchive else { return "в сборке нет тестового образа" }
        let started = Date()
        let port = EngineStatus.defaultDockerPort

        var lastStatus: String?
        func waitGuestControl() async -> Bool {
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                if let reply = GuestControl.send(command: "status", timeout: 5) {
                    lastStatus = reply
                    if reply == "ready" || reply == "not-ready" { return true }
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            return false
        }
        guard await waitGuestControl() else {
            log.error("образы", "тест: служба управления гостем не отвечает (status: \(lastStatus ?? "нет ответа"))")
            return "служба stead-sync не отвечает"
        }

        await progress("замораживаю Docker в госте")
        log.info("образы", "тест: замораживаю Docker и containerd в госте (freeze)")
        let freezeReply = GuestControl.send(command: "freeze", timeout: 300)
        guard freezeReply == "ok" else {
            log.error("образы", "тест: гость не подтвердил freeze (ответ: \(freezeReply ?? "нет ответа"))")
            log.info("образы", "тест: пробую вернуть Docker через thaw")
            _ = GuestControl.send(command: "thaw", timeout: 480)
            _ = await waitForDocker(
                instance: instance,
                port: port,
                timeout: 240,
                log: log,
                console: paths.consoleLog
            )
            return "гость не подтвердил freeze"
        }
        log.info("образы", "тест: Docker остановлен, диск образов размонтирован")
        // Старый золотой снапшот помнит containerd до правки диска образов:
        // после записи слоёв он уже не согласован с vdc. Удаляем до первой
        // записи и снимаем заново в конце успешной установки.
        try? store.delete()
        log.info("golden", "золотой снапшот удалён — установка изменит диск образов")

        var paused = false
        func pauseGuest() -> String? {
            guard stead_qemu_pause(instance) == 0 else {
                return "пауза ВМ: \(String(cString: stead_qemu_last_error()))"
            }
            paused = true
            return nil
        }
        func resumeGuest() -> String? {
            guard paused else { return nil }
            guard stead_qemu_resume(instance) == 0 else {
                return "снятие паузы ВМ: \(String(cString: stead_qemu_last_error()))"
            }
            paused = false
            return nil
        }
        func rollback(_ reason: String) async -> String? {
            if let resumeError = resumeGuest() {
                log.error("образы", "тест: \(resumeError)")
            }
            log.warn("образы", "тест: откат: \(reason)")
            if GuestControl.send(command: "thaw", timeout: 480) != "ok" {
                log.error("образы", "тест: thaw после ошибки не удался")
            } else {
                _ = await waitForDocker(
                    instance: instance,
                    port: port,
                    timeout: 240,
                    log: log,
                    console: paths.consoleLog
                )
            }
            return reason
        }

        // 1. OCI-расклад на ext4 (силами iPhone, без Docker).
        if let error = pauseGuest() { return await rollback(error) }
        guard stead_qemu_flush_images_disk(instance) == 0 else {
            let reason = String(cString: stead_qemu_last_error())
            return await rollback("сброс кэша диска образов: \(reason)")
        }
        await progress("раскладываю OCI-образ в ext4")
        do {
            let changed = try TestImageInstaller.ensureLayout(
                imagesDisk: paths.imagesDisk,
                archive: archive,
                log: { log.info("образы", "тест: \($0)") }
            )
            if !changed {
                log.info("образы", "тест: OCI-расклад уже лежит на диске образов")
            }
        } catch {
            return await rollback("расклад OCI в ext4: \(error)")
        }
        if let error = resumeGuest() { return await rollback(error) }

        // 2. Регистрация в containerd без запуска dockerd + карта снапшотов.
        await progress("регистрирую образ в containerd (Docker остановлен)")
        log.info("образы", "тест: регистрирую образ в containerd без dockerd (stage)")
        guard GuestControl.send(command: "stage", timeout: 480) == "ok" else {
            return await rollback("гость не подтвердил stage (регистрация образа)")
        }
        log.info("образы", "тест: образ зарегистрирован, карта снапшотов готова")

        // 3. Нативная распаковка слоёв в fs снапшотов (lwext4).
        if let error = pauseGuest() { return await rollback(error) }
        guard stead_qemu_flush_images_disk(instance) == 0 else {
            let reason = String(cString: stead_qemu_last_error())
            return await rollback("сброс кэша диска образов: \(reason)")
        }
        await progress("распаковываю слои образа в ext4 (lwext4)")
        log.info("образы", "тест: распаковываю слои OCI в ext4 силами iPhone")
        do {
            let layers = try TestImageInstaller.apply(
                imagesDisk: paths.imagesDisk,
                archive: archive,
                log: { log.info("образы", "тест: \($0)") }
            )
            log.info("образы", "тест: распаковано слоёв \(layers)")
        } catch {
            return await rollback("распаковка в ext4: \(error)")
        }
        if let error = resumeGuest() { return await rollback(error) }

        // 4. Включаем Docker: монтирование диска, containerd, dockerd, API.
        await progress("включаю Docker в госте (thaw)")
        log.info("образы", "тест: включаю Docker в госте (thaw)")
        guard GuestControl.send(command: "thaw", timeout: 480) == "ok" else {
            return await rollback("гость не подтвердил thaw")
        }
        switch await waitForDocker(
            instance: instance,
            port: port,
            timeout: coldTimeout,
            log: log,
            console: paths.consoleLog
        ) {
        case .failed(let reason):
            log.error("образы", "тест: Docker после thaw: \(reason)")
            return "Docker после thaw: \(reason)"
        case .ready:
            break
        }
        var visible = true
        var expectedReference = "образ"
        if let images = DockerProbe.imageList(port: port) {
            let names = images.isEmpty
                ? "пусто"
                : images.map { $0.displayName }.joined(separator: ", ")
            log.info("образы", "тест: docker image list после установки: \(names)")
            do {
                let oci = try OCIArchive.load(url: archive)
                expectedReference = oci.reference
                let short = oci.reference.split(separator: "/").last.map(String.init) ?? oci.reference
                visible = images.contains { image in
                    image.references.contains { ref in
                        ref == oci.reference || ref == short || ref.hasSuffix("/" + short)
                    }
                }
                log.info(
                    "образы",
                    visible
                        ? "тест: Docker видит образ \(oci.reference)"
                        : "тест: Docker НЕ показывает образ \(oci.reference)"
                )
            } catch {
                log.warn("образы", "тест: не проверил образ: \(error)")
            }
        } else {
            log.warn("образы", "тест: не удалось получить docker image list после установки")
        }
        if !visible {
            return "Docker не показывает образ \(expectedReference)"
        }

        await progress("сохраняю золотой снапшот с новым образом")
        let goldenStart = Date()
        let goldenError = await saveGolden(
            instance: instance,
            paths: paths,
            store: store,
            identity: identity,
            log: log
        ) { stage in
            await progress("снимаю снапшот: \(stage)")
        }
        if let goldenError {
            log.warn("golden", "снапшот после установки не снят: \(goldenError)")
        } else {
            let goldenSeconds = String(format: "%.1f", Date().timeIntervalSince(goldenStart))
            log.info("golden", "золотой снапшот обновлён после установки за \(goldenSeconds) с")
        }

        let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
        log.info("образы", "тест: установка завершена за \(seconds) с")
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

    /// Живой ответ `docker image list` (Docker API `/images/json`).
    @Published var dockerImages: [DockerImage] = []
    @Published var dockerImagesKnown = false
    /// Состояние кнопки теста ext4-диска: заморозка → распаковка → запуск Docker.
    @Published var imageTestBusy = false
    @Published var imageTestStage = ""
    @Published var imageTestError: String?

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

    var hasTestImage: Bool {
        templates?.testImageArchive != nil
    }

    var canInstallTestImage: Bool {
        !busy && !imageTestBusy && status.isReady && hasTestImage && handle.current != nil
    }

    /// Перечитать `docker image list` у живого Docker API.
    func refreshDockerImages(reason: String = "текущий список") {
        guard status.isReady, handle.current != nil else { return }
        let port = EngineStatus.defaultDockerPort
        Task.detached(priority: .utility) { [weak self] in
            let images = DockerProbe.imageList(port: port, timeout: 5)
            await MainActor.run {
                self?.applyDockerImages(images, reason: reason)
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

    /// Кнопка честной проверки: Docker с голым ext4 → freeze → распаковка
    /// образа силами iPhone в ext4 → thaw → живой `docker image list`.
    func installTestImage() {
        guard canInstallTestImage,
              let templates,
              let instance = handle.current else { return }
        imageTestBusy = true
        imageTestError = nil
        imageTestStage = "готовлюсь"
        let paths = self.paths
        let log = self.log
        let port = EngineStatus.defaultDockerPort
        log.info("образы", "тест: кнопка нажата")
        let store = self.store
        let identity = assets.guestIdentity(templates: templates)

        Task.detached(priority: .userInitiated) { [weak self] in
            // Показываем и записываем в лог реальный список ДО установки.
            let before = DockerProbe.imageList(port: port, timeout: 8)
            await MainActor.run {
                self?.applyDockerImages(before, reason: "до установки")
            }
            let progress: @Sendable (String) async -> Void = { stage in
                await MainActor.run {
                    self?.imageTestStage = stage
                }
            }
            let error = await EngineRunner.installTestImage(
                instance: instance,
                paths: paths,
                templates: templates,
                store: store,
                identity: identity,
                log: log,
                progress: progress
            )
            var after: [DockerImage]?
            if error == nil {
                after = DockerProbe.imageList(port: port, timeout: 8)
            }
            var afterRollback: [DockerImage]?
            if error != nil {
                afterRollback = DockerProbe.imageList(port: port, timeout: 5)
            }
            await MainActor.run {
                guard let self else { return }
                self.imageTestBusy = false
                self.imageTestStage = ""
                self.imageTestError = error
                if let error {
                    self.log.warn("образы", "тест: не выполнено: \(error)")
                }
                if error == nil {
                    if let after {
                        self.applyDockerImages(after, reason: "после установки")
                    } else {
                        self.dockerImagesKnown = false
                        self.log.warn("образы", "docker image list (после установки): Docker API не ответил")
                    }
                } else if let afterRollback {
                    self.applyDockerImages(afterRollback, reason: "после отката")
                }
                self.refreshLog()
            }
        }
    }

    func enterBackground() {
        guard !imageTestBusy else { return }
        guard let instance = handle.current else { return }
        let log = log
        Task.detached {
            if stead_qemu_pause(instance) == 0 {
                log.info("engine", "пауза (приложение в фоне)")
            }
        }
    }

    func enterForeground() {
        guard !imageTestBusy else { return }
        guard let instance = handle.current else { return }
        let log = log
        Task.detached {
            if stead_qemu_resume(instance) == 0 {
                log.info("engine", "работа продолжена")
            }
        }
    }

    private func launch(reset: Bool, automatic: Bool = false) {
        guard !busy, !imageTestBusy else { return }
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
        imageTestError = nil
        imageTestStage = ""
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
                    self.refreshDockerImages(reason: "после запуска")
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
                guard !self.busy, !self.imageTestBusy, self.status.phase == .ready else { continue }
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
