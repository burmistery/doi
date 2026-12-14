// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Darwin
import Foundation
import os
import SteadCore

/// Нагрузка движка на телефоне: доля ёмкости процессора и занятая память.
///
/// QEMU крутится внутри процесса приложения (интерпретатор TCI), поэтому
/// «сколько ест гость» — это процессорное время процесса. Счёт, окно замера и
/// сглаживание живут в `SteadCore` (`CpuLoadSampler`), здесь — только два
/// отсчёта у системы: Mach без телефона не проверить.
struct GuestLoad {
    /// Потолок — все ядра телефона: «900 %» означало девять занятых ядер из
    /// десяти и не помещалось в подпись «занято столько-то».
    private var sampler = CpuLoadSampler(cores: ProcessInfo.processInfo.processorCount)

    /// Замер: окно в секунду, короткие окна не считаются (см. `CpuLoadSampler`).
    /// `nil` — данных ещё нет: экран показывает «—», а не 0 %.
    mutating func sample() -> CpuLoad? {
        sampler.sample(cpuSeconds: Self.cpuSeconds(), at: ProcessInfo.processInfo.systemUptime)
    }

    /// Сколько занимает приложение в мегабайтах — это и есть занятая память:
    /// гостевая RAM выделяется внутри того же процесса, лениво, по мере
    /// обращения, и попадает в `phys_footprint` вместе с самим приложением.
    /// Отсюда «использовано / всего»: знаменатель — бюджет гостя.
    static func residentMemoryMB() -> Int? {
        residentMemoryBytes().map { Int($0 / 1_000_000) }
    }

    /// Занятая приложением память в байтах (`phys_footprint`): учитывает и
    /// самого гостя, потому что RAM QEMU выделяется внутри процесса.
    static func residentMemoryBytes() -> Int64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard status == KERN_SUCCESS else { return nil }
        return Int64(info.phys_footprint)
    }

    /// Потолок памяти приложения до jetsam в байтах.
    ///
    /// `os_proc_available_memory()` отдаёт остаток бюджета на сейчас; прибавляем
    /// уже занятое процессом и получаем предел, из которого считается RAM гостя.
    /// `nil` — API не ответил (симулятор/старая ОС): тогда бюджет оценивается
    /// консервативно от объёма ОЗУ.
    static func appMemoryLimitBytes() -> Int64? {
        let available = Int64(os_proc_available_memory())
        guard available > 0 else { return nil }
        return available + (residentMemoryBytes() ?? 0)
    }

    /// Сколько секунд процессора израсходовал процесс: user + system.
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
        case .nominal: return L("thermal.nominal")
        case .fair: return L("thermal.fair")
        case .serious: return L("thermal.serious")
        case .critical: return L("thermal.critical")
        @unknown default: return L("thermal.unknown")
        }
    }
}
