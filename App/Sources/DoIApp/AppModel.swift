// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 DoI contributors

import Foundation
import Observation
import DoICore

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
    var loadError: String?
    var budget: SectionBudget
    var device: DeviceProfile
    private let host: EngineHosting

    init(host: EngineHosting = QEMUEngineHost(), device: DeviceProfile = .current) {
        self.host = host
        self.device = device
        self.budget = SectionBudget(
            guestMemoryMB: DeviceProfile.defaultGuestMemoryMB(totalRAMBytes: device.totalRAMBytes)
        )
    }

    func loadCatalog() {
        do {
            catalog = try Catalog.bundled()
            loadError = nil
        } catch {
            loadError = "\(error)"
        }
    }

    func startIfNeeded() async {
        guard engineState == .stopped else { return }
        loadCatalog()
        guard device.isSupported else {
            engineState = .failed
            return
        }
        do {
            engineState = .preparing
            try await host.start(budget: budget)
            engineState = .ready
        } catch {
            engineState = .failed
            loadError = "\(error)"
        }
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

        lines.append("— каталог среды —")
        lines.append(contentsOf: GuestImage.describeContents())

        diagnostics = lines
        for line in lines { NSLog("DoI: %@", line) }
    }

    /// Сброс: удаляет распакованное, чтобы распаковка прошла заново.
    func resetGuest() {
        guard let directory = GuestImage.guestDirectory() else { return }
        try? FileManager.default.removeItem(at: directory)
        guestStatus = "сброшена"
        NSLog("DoI: каталог среды удалён")
        runDiagnostics()
    }

    /// Первый запуск: раскладываем среду сама, без нажатия кнопки.
    /// Пользователь не должен знать, что там что-то распаковывается,
    /// но должен видеть прогресс, если это занимает время.
    func prepareGuestIfNeeded() async {
        if GuestImage.isPrepared() {
            guestStatus = "готова"
            return
        }
        await prepareGuest()
    }

    /// Разворачивает гостевой образ в Application Support и сообщает,
    /// сколько это заняло. Полезно и без движка: проверяет, что артефакты
    /// в бандле целы и что распаковка укладывается во время и место.
    func prepareGuest() async {
        guard !isPreparingGuest else { return }
        isPreparingGuest = true
        guestStatus = "подготовка…"
        NSLog("DoI: подготовка среды начата")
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
        NSLog("DoI: среда — %@", guestStatus)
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
