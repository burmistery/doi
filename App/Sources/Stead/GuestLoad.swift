// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Darwin
import Foundation

/// Загрузка эмулятора в процентах от одного ядра.
///
/// QEMU крутится внутри процесса приложения (интерпретатор TCI), поэтому
/// «сколько ест гость» — это CPU процесса. На диагностике это единственное
/// число, по которому видно, что среда не просто стоит, а работает; больше
/// 100 % нормально: гость занимает несколько ядер.
struct GuestLoad {
    private var lastCPUSeconds: Double?
    private var lastSampleAt: TimeInterval?

    /// Замер с прошлого вызова. `nil` — первый вызов (сравнивать не с чем) или
    /// систему не удалось спросить.
    mutating func sample() -> Double? {
        guard let cpu = Self.cpuSeconds() else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        defer {
            lastCPUSeconds = cpu
            lastSampleAt = now
        }
        guard let previousCPU = lastCPUSeconds, let previousAt = lastSampleAt else { return nil }
        let wall = now - previousAt
        guard wall > 0.05 else { return nil }
        let busy = max(0, cpu - previousCPU)
        return busy / wall * 100
    }

    /// Сколько секунд CPU израсходовал процесс: user + system.
    private static func cpuSeconds() -> Double? {
        var info = task_basic_info_64()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_basic_info_64_data_t>.size / MemoryLayout<integer_t>.size
        )
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_BASIC_INFO_64), rebound, &count)
            }
        }
        guard status == KERN_SUCCESS else { return nil }
        let user = Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
        let system = Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
        return user + system
    }
}

/// Термальное состояние системы словами: по нему решают, ждать или закрыть
/// приложение, чтобы телефон остыл.
enum ThermalText {
    static func label(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "нормальный"
        case .fair: return "тёплый"
        case .serious: return "горячий"
        case .critical: return "перегрев"
        @unknown default: return "неизвестно"
        }
    }
}
