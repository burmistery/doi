// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import Observation
import os
import SteadCore

/// os.Logger, а не NSLog: при запуске через `developer dvt launch` NSLog пишет
/// в stderr и в syslog не попадает — по логам видно только системные фреймворки.
private let guestLog = Logger(subsystem: "dev.stead.app", category: "guest")

/// App-level state: what the screen shows and what the engine is doing.
///
/// The engine itself is provided by the platform layer (QEMU inside the app).
/// This type talks to it through ``EngineHosting`` so the UI compiles and runs
/// against a stub in previews and tests.
@MainActor
@Observable
final class AppModel {
    var engineState: EngineState = .stopped
    var catalog: Catalog = Catalog(services: [])
    /// Состояние подготовки гостевой среды (распаковка образа).
    var guestStatus: String = "не подготовлена"
    var isPreparingGuest = false
    /// Строки экрана диагностики: ресурсы бандла, проба декодера, файлы среды.
    var diagnostics: [String] = []
    /// Ход запуска: его видно на главном экране, а не только в логах.
    var launchLog: [String] = []
    private var launchStarted = false
    var loadError: String?
    var budget: SectionBudget
    var device: DeviceProfile
    private let host: EngineHosting

    init(host: EngineHosting = QEMUEngineHost(), device: DeviceProfile = .current) {
        self.host = host
        self.device = device
        // Пока движок не проверен на устройстве, гостевая память держится
        // маленькой: QEMU выделяет её сразу, и при 1,5 ГБ iOS убивает процесс
        // по jetsam ещё до первого вывода в консоль.
        self.budget = SectionBudget(guestMemoryMB: 512)
    }

    func loadCatalog() {
        do {
            catalog = try Catalog.bundled()
            loadError = nil
        } catch {
            loadError = "\(error)"
        }
    }

    /// Весь путь запуска без нажатий: каталог, распаковка среды, движок.
    /// Каждый шаг попадает в `launchLog`, поэтому результат виден на экране,
    /// а не только в syslog.
    func startIfNeeded() async {
        guard !launchStarted else { return }
        launchStarted = true
        loadCatalog()
        note("каталог: \(catalog.services.count) сервис(ов)")

        if GuestImage.isPrepared() {
            note("среда: уже распакована")
        } else {
            note("среда: распаковка…")
            await prepareGuest()
        }
        note("среда: \(guestStatus)")

        guard device.isSupported else {
            engineState = .failed
            note("движок: устройство не поддерживается")
            return
        }

        // Движок падал через exit(), поэтому лог прошлого запуска показываем
        // до попытки старта: иначе узнать причину неоткуда.
        if let log = engineLogURL, fileSize(log) > 0 {
            note("движок: прошлый запуск оставил qemu.log")
            appendEngineLog()
            // Даём время прочитать лог на экране, затем пробуем снова.
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            try? FileManager.default.removeItem(at: log)
            note("движок: повторная попытка")
        }

        engineState = .preparing
        note("движок: запуск…")
        do {
            try await host.start(budget: budget)
            engineState = .ready
            note("движок: запущен")
            await checkDocker()
        } catch {
            engineState = .failed
            loadError = "\(error)"
            note("движок: \(error)")
            appendEngineLog()
        }
    }

    /// Повторный прогон запуска после ошибки.
    func restart() async {
        if let log = engineLogURL { try? FileManager.default.removeItem(at: log) }
        launchStarted = false
        engineState = .stopped
        launchLog.removeAll()
        await startIfNeeded()
    }

    /// Порт, который QEMU пробрасывает на Docker API гостя.
    private let dockerPort = 23750

    /// Спрашивает у гостя версию Docker API: это единственный честный признак
    /// того, что Alpine загрузился и `dockerd` действительно слушает порт.
    func checkDocker() async {
        guard let url = URL(string: "http://127.0.0.1:\(dockerPort)/version") else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let text = String(decoding: data, as: UTF8.self)
            if let range = text.range(of: "\"Version\":\"[^\"]*\"", options: .regularExpression) {
                note("docker: \(text[range])")
            } else {
                note("docker: ответ без версии (\(text.prefix(60))…)")
            }
        } catch {
            note("docker: не отвечает — \(error.localizedDescription)")
        }
    }

    private var engineLogURL: URL? {
        GuestImage.guestDirectory()?.appendingPathComponent("qemu.log")
    }

    private func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    /// Хвост `qemu.log`: QEMU пишет туда свои причины отказа, а сам при этом
    /// вызывает exit() без крэш-лога.
    func appendEngineLog() {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("qemu.log"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        for line in text.split(separator: "\n").suffix(10) where !line.isEmpty {
            note("qemu: " + line)
        }
    }

    /// Записывает шаг запуска в экранный журнал и в syslog.
    func note(_ line: String) {
        launchLog.append(line)
        NSLog("Stead: %@", line)
    }

    /// Собирает цифры о том, что реально лежит в бандле и на диске,
    /// и проверяет декодер на первых мегабайтах образа.
    func runDiagnostics() {
        var lines: [String] = []
        lines.append("— бандл —")
        for name in [GuestImage.kernelAsset, GuestImage.compressedAsset,
                     GuestImage.dataStreamAsset, GuestImage.dataMapAsset] {
            if let url = Bundle.main.url(forResource: name, withExtension: nil) {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                lines.append("\(name): \(size / 1_000_000) МБ")
            } else {
                lines.append("\(name): НЕТ В БАНДЛЕ")
            }
        }

        lines.append("— декодер —")
        if let url = Bundle.main.url(forResource: GuestImage.compressedAsset, withExtension: nil) {
            do {
                let reader = try InflateReader(url: url)
                var produced = 0
                for _ in 0..<4 {
                    guard let piece = try reader.read(upTo: 1 << 20) else { break }
                    produced += piece.count
                }
                reader.close()
                lines.append("первые \(produced) байт из потока")
            } catch {
                lines.append("ошибка: \(error)")
            }
        } else {
            lines.append("пропущено: нет образа")
        }

        if let log = GuestImage.guestDirectory()?.appendingPathComponent("qemu.log"),
           let text = try? String(contentsOf: log, encoding: .utf8), !text.isEmpty {
            lines.append("— qemu.log —")
            lines.append(contentsOf: text.split(separator: "\n").suffix(6).map(String.init))
        }

        lines.append("— каталог среды —")
        lines.append(contentsOf: GuestImage.describeContents())

        diagnostics = lines
        for line in lines { guestLog.notice("\(line, privacy: .public)") }
    }

    /// Сброс: удаляет распакованное, чтобы распаковка прошла заново.
    func resetGuest() {
        guard let directory = GuestImage.guestDirectory() else { return }
        try? FileManager.default.removeItem(at: directory)
        guestStatus = "сброшена"
        guestLog.notice("каталог среды удалён")
        runDiagnostics()
    }

    /// Разворачивает гостевой образ в Application Support и сообщает,
    /// сколько это заняло. Полезно и без движка: проверяет, что артефакты
    /// в бандле целы и что распаковка укладывается во время и место.
    func prepareGuest() async {
        guard !isPreparingGuest else { return }
        isPreparingGuest = true
        guestStatus = "подготовка…"
        guestLog.notice("подготовка среды начата")
        let started = Date()
        do {
            _ = try GuestImage.kernelURL()
            let system = try GuestImage.diskURL()
            let data = try GuestImage.dataDiskURL()
            let systemMB = Double((try? FileManager.default.attributesOfItem(atPath: system.path)[.size] as? NSNumber)??.int64Value ?? 0) / 1_000_000
            let dataMB = Double((try? data.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize) ?? 0) / 1_000_000
            let seconds = Date().timeIntervalSince(started)
            guestStatus = String(
                format: "готова за %.1f с: система %.0f МБ, данные %.0f МБ",
                seconds, systemMB, dataMB
            )
        } catch {
            guestStatus = "\(error)"
        }
        guestLog.notice("среда: \(self.guestStatus, privacy: .public)")
        isPreparingGuest = false
    }

    func stop() async {
        try? await host.stop()
        engineState = .stopped
    }

    func changeResources(memoryMB: Int, cpus: Int) {
        budget = SectionBudget(guestMemoryMB: memoryMB)
        engineState = .preparing
        Task {
            try? await host.restart(budget: budget, cpus: cpus)
            engineState = .ready
        }
    }
}

extension DeviceProfile {
    static var current: DeviceProfile {
        let memory = ProcessInfo.processInfo.physicalMemory
        let version = Int(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        return DeviceProfile(
            totalRAMBytes: Int64(memory),
            osMajorVersion: version,
            modelIdentifier: "unknown"
        )
    }
}
