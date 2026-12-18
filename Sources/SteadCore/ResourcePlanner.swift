// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Выбранные автоматически ресурсы ВМ: память гостя, число vCPU и swap в госте.
public struct ResourcePlan: Equatable, Sendable {
    public var memoryMB: Int
    public var cpus: Int
    public var swapMB: Int

    public init(memoryMB: Int, cpus: Int, swapMB: Int) {
        self.memoryMB = memoryMB
        self.cpus = cpus
        self.swapMB = swapMB
    }
}

/// Подбор памяти, vCPU и swap под устройство.
///
/// Память гостя ограничена доступной процессу памятью (`os_proc_available_memory`
/// на iOS) с запасом под TCI-кэш QEMU и служебные буферы; шаг — 512 МБ,
/// минимум — 1 ГБ, максимум — конфигурация ВМ. vCPU — по активным ядрам,
/// 2…8. Swap включается на `data.img`, чтобы контейнеры переживали нехватку ОЗУ.
public enum ResourcePlanner {
    public static let memoryStepMB = 512
    public static let minMemoryMB = 1024
    public static let minCPUs = 2
    public static let maxCPUs = 8
    public static let maxSwapMB = 8192
    /// Запас под таблицы трансляции TCI (`tbSizeMB`) и накладные расходы
    /// процесса/раскладки образов.
    public static let overheadReserveMB = 512

    public static func plan(
        availableMemoryBytes: Int64?,
        totalMemoryBytes: Int64,
        processorCount: Int,
        maxMemoryMB: Int = SteadConfig.VM.memoryMB,
        swapMB: Int = SteadConfig.Guest.swapMB,
        tbSizeMB: Int = SteadConfig.VM.tbSizeMB
    ) -> ResourcePlan {
        let availableMB = (availableMemoryBytes ?? (totalMemoryBytes * 6 / 10)) / (1024 * 1024)
        let reserveMB = Int64(overheadReserveMB + max(0, tbSizeMB))
        let budgetMB = max(0, availableMB - reserveMB)
        let maxClamped = max(minMemoryMB, maxMemoryMB)
        let capped = min(budgetMB, Int64(maxClamped))
        let stepped = (capped / Int64(memoryStepMB)) * Int64(memoryStepMB)
        let memoryMB = Int(max(Int64(minMemoryMB), stepped))
        let cpus = max(minCPUs, min(maxCPUs, processorCount))
        let swap = max(0, min(maxSwapMB, swapMB))
        return ResourcePlan(memoryMB: memoryMB, cpus: cpus, swapMB: swap)
    }

    /// План для текущего устройства.
    public static func current(
        maxMemoryMB: Int = SteadConfig.VM.memoryMB,
        swapMB: Int = SteadConfig.Guest.swapMB
    ) -> ResourcePlan {
        #if canImport(Darwin)
        let available = Int64(os_proc_available_memory())
        #else
        let available: Int64? = nil
        #endif
        let total = Int64(ProcessInfo.processInfo.physicalMemory)
        return plan(
            availableMemoryBytes: available,
            totalMemoryBytes: total,
            processorCount: ProcessInfo.processInfo.activeProcessorCount,
            maxMemoryMB: maxMemoryMB,
            swapMB: swapMB
        )
    }
}
