// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// What the app knows about the phone it runs on.
///
/// `totalRAMBytes` is the device specification; the memory the app may actually
/// use is lower (jetsam) and is measured on hardware, not read from a spec sheet.
public struct DeviceProfile: Equatable, Sendable {
    public var totalRAMBytes: Int64
    public var osMajorVersion: Int
    public var modelIdentifier: String
    /// Потолок памяти приложения до jetsam: сколько система готова отдать
    /// процессу (`os_proc_available_memory` плюс уже занятое им). `nil` — API не
    /// ответил (Linux-тесты, симулятор): тогда бюджет считается консервативно
    /// от объёма ОЗУ.
    public var appMemoryLimitBytes: Int64?

    public init(
        totalRAMBytes: Int64,
        osMajorVersion: Int,
        modelIdentifier: String,
        appMemoryLimitBytes: Int64? = nil
    ) {
        self.totalRAMBytes = totalRAMBytes
        self.osMajorVersion = osMajorVersion
        self.modelIdentifier = modelIdentifier
        self.appMemoryLimitBytes = appMemoryLimitBytes
    }

    /// v1 targets iOS 26+ and 6 GB of RAM or more; 8 GB is the recommended tier.
    public var isSupported: Bool {
        osMajorVersion >= 26 && totalRAMBytes >= 6_000_000_000
    }

    /// Бюджет памяти этого устройства: предел приложения, резерв на QEMU и
    /// приложение, запас до jetsam и максимально допустимый размер RAM гостя.
    public var memoryBudget: MemoryBudget {
        MemoryBudget.forDevice(totalRAMBytes: totalRAMBytes, appMemoryLimitBytes: appMemoryLimitBytes)
    }

    /// Guest RAM for a device, chosen so that the VM plus the app stays under the
    /// jetsam ceiling. The ratio is a starting point: it is confirmed by the
    /// memory measurement on hardware and stored with the snapshot.
    ///
    /// Раньше здесь отдавалась четверть ОЗУ (8 ГБ → 2048 МБ), то есть весь
    /// предел приложения отдавался гостю без резерва на QEMU: на устройстве
    /// гость 1536 МБ был убит jetsam ещё до первого вывода в консоль, а 1024 МБ
    /// доживал до конца подъёма и упирался в тот же предел. Теперь бюджет
    /// вычитает резерв приложения и запас (``MemoryBudget``).
    public static func defaultGuestMemoryMB(totalRAMBytes: Int64) -> Int {
        MemoryBudget.forDevice(totalRAMBytes: totalRAMBytes, appMemoryLimitBytes: nil)
            .recommendedGuestMemoryMB
    }
}

/// Бюджет памяти приложения и гостя до jetsam.
///
/// iOS не отдаёт приложению «сколько можно» по документации, но даёт
/// `os_proc_available_memory()` — остаток до jetsam на сейчас. К этому остатку
/// добавляется уже занятое приложением, и получается потолок. Из потолка
/// вычитаются:
///
/// * `hostReserveMB` — QEMU под TCI (кэш трансляции, загруженные dylib'ы),
///   SwiftUI, буферы логов;
/// * `safetyMarginMB` — запас, чтобы остановиться до предела, а не на нём.
///
/// Без ответа системы берётся консервативная оценка: на целевом iPhone без
/// расширенного entitlement гость 1536 МБ убивался jetsam до консоли, поэтому
/// потолок оценивается не выше 1536 МБ и масштабируется от ОЗУ.
public struct MemoryBudget: Equatable, Sendable {
    /// Меньше 512 МБ `dockerd` с `containerd` под TCI не поднимается.
    public static let minimumGuestMemoryMB = 512
    /// Шаг изменения RAM гостя — 256 МБ.
    public static let memoryStepMB = 256
    /// Что приложение обязано оставить себе сверх RAM гостя.
    public static let hostReserveMB = 384
    /// Запас до предела iOS: приложение не должно подходить к нему вплотную.
    public static let safetyMarginMB = 256
    /// Потолок приложения, если система не ответила (замер: 1536 МБ гостя —
    /// jetsam, 1024 МБ — доживал до готовности).
    public static let estimatedAppLimitMB = 1536

    public var appLimitMB: Int
    public var hostReserveMB: Int
    public var safetyMarginMB: Int

    public init(
        appLimitMB: Int,
        hostReserveMB: Int = MemoryBudget.hostReserveMB,
        safetyMarginMB: Int = MemoryBudget.safetyMarginMB
    ) {
        self.appLimitMB = appLimitMB
        self.hostReserveMB = hostReserveMB
        self.safetyMarginMB = safetyMarginMB
    }

    /// Бюджет по фактам устройства.
    public static func forDevice(
        totalRAMBytes: Int64,
        appMemoryLimitBytes: Int64? = nil
    ) -> MemoryBudget {
        let totalMB = max(Int(totalRAMBytes / 1_000_000), 0)
        // Оценка без API: не больше 20% ОЗУ и не больше 1,5 ГБ; но всегда хотя
        // бы минимум гостя плюс резерв и запас, иначе даже 512 МБ не влезут.
        let floor = minimumGuestMemoryMB + hostReserveMB + safetyMarginMB
        let estimated = min(
            estimatedAppLimitMB,
            max(totalMB / 5, floor)
        )
        let measured = appMemoryLimitBytes.flatMap { $0 > 0 ? Int($0 / 1_000_000) : nil }
        return MemoryBudget(appLimitMB: measured ?? estimated)
    }

    /// Сколько остаётся гостю после резерва приложения и запаса.
    public var guestCeilingMB: Int {
        max(appLimitMB - hostReserveMB - safetyMarginMB, 0)
    }

    /// Максимальный размер RAM гостя по шагу 256 МБ.
    public var maxGuestMemoryMB: Int {
        let rounded = (guestCeilingMB / Self.memoryStepMB) * Self.memoryStepMB
        return max(rounded, Self.minimumGuestMemoryMB)
    }

    /// Значение по умолчанию: 1024 МБ, если бюджет позволяет; максимум
    /// устройства автоматически не выбирается никогда — он упирается в jetsam.
    public var recommendedGuestMemoryMB: Int {
        min(maxGuestMemoryMB, Self.defaultGuestMemoryMB)
    }

    /// Размер RAM гостя по умолчанию, если человек не задавал своё значение.
    public static let defaultGuestMemoryMB = 1024

    /// Помещается ли гость с такой RAM в бюджет приложения.
    public func fits(guestMemoryMB: Int) -> Bool {
        guard guestMemoryMB >= Self.minimumGuestMemoryMB else { return false }
        guard guestMemoryMB <= maxGuestMemoryMB else { return false }
        return guestMemoryMB + hostReserveMB + safetyMarginMB <= appLimitMB
    }

    /// Следующий меньший шаг памяти для повтора после jetsam. `nil` — меньше
    /// уже некуда, честнее сказать человеку про нехватку памяти.
    ///
    /// Шаг вниз не медленнее движения к рабочему значению по умолчанию:
    /// 1536 → 1024 → 768, а не 1536 → 1280, и никогда не вверх к максимуму
    /// устройства. Максимум при неудачном подъёме не выбирается: именно он
    /// упирается в jetsam.
    public func nextSmallerGuestMemoryMB(from current: Int) -> Int? {
        let stepped = current - Self.memoryStepMB
        var candidate = min(stepped, recommendedGuestMemoryMB)
        guard candidate >= Self.minimumGuestMemoryMB, candidate < current else { return nil }
        candidate = min(candidate, maxGuestMemoryMB)
        guard candidate < current, fits(guestMemoryMB: candidate) else { return nil }
        return candidate
    }
}

public struct SectionBudget: Equatable, Sendable {
    public var guestMemoryMB: Int
    public var cpuCount: Int
    public var reservedForGuestSystemMB: Int

    public init(
        guestMemoryMB: Int,
        cpuCount: Int = GuestResources.defaultCPUCount,
        reservedForGuestSystemMB: Int = 256
    ) {
        self.guestMemoryMB = guestMemoryMB
        self.cpuCount = cpuCount
        self.reservedForGuestSystemMB = reservedForGuestSystemMB
    }

    /// Ресурсы как одно значение: их пишет снимок и сверяет `SnapshotPolicy`.
    public var resources: GuestResources {
        GuestResources(memoryMB: guestMemoryMB, cpuCount: cpuCount)
    }

    /// Memory that containers may actually use inside the guest.
    public var availableForContainersMB: Int {
        max(guestMemoryMB - reservedForGuestSystemMB, 0)
    }
}

public enum BudgetVerdict: Equatable, Sendable {
    case fits(usedMB: Int, availableMB: Int)
    case exceeds(neededMB: Int, availableMB: Int, offenders: [String])

    public var isFitting: Bool {
        if case .fits = self { return true }
        return false
    }

    /// Текст для экрана: ключ и числа, слова выбирает приложение.
    ///
    /// Имена сервисов, которые не помещаются, остаются как есть — это данные
    /// человека, а не интерфейс.
    public var message: LocalizedMessage {
        switch self {
        case .fits(let used, let available):
            return LocalizedMessage("budget.fits", .number(used), .number(available))
        case .exceeds(let needed, let available, let offenders):
            let names = offenders.joined(separator: ", ")
            return LocalizedMessage(
                "budget.exceeds",
                .number(needed),
                .number(available),
                .text(names)
            )
        }
    }
}

public enum BudgetCalculator {
    /// Sums the declared memory limits of the services and checks them against
    /// the guest budget. Services without a limit get the default share, so a
    /// forgotten `--memory` does not look free.
    public static func evaluate(
        services: [String: ComposeService],
        budget: SectionBudget,
        defaultLimitMB: Int = 128
    ) -> BudgetVerdict {
        let available = budget.availableForContainersMB
        var needed = 0
        var offenders: [String] = []
        for name in services.keys.sorted() {
            guard let service = services[name] else { continue }
            let limitMB = service.memoryLimitBytes.map { Int($0 / 1_000_000) } ?? defaultLimitMB
            needed += limitMB
            if limitMB > available {
                offenders.append(name)
            }
        }
        if needed > available {
            if offenders.isEmpty {
                offenders = services.keys.sorted()
            }
            return .exceeds(neededMB: needed, availableMB: available, offenders: offenders)
        }
        return .fits(usedMB: needed, availableMB: available)
    }
}
