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

    public init(totalRAMBytes: Int64, osMajorVersion: Int, modelIdentifier: String) {
        self.totalRAMBytes = totalRAMBytes
        self.osMajorVersion = osMajorVersion
        self.modelIdentifier = modelIdentifier
    }

    /// v1 targets iOS 26+ and 6 GB of RAM or more; 8 GB is the recommended tier.
    public var isSupported: Bool {
        osMajorVersion >= 26 && totalRAMBytes >= 6_000_000_000
    }

    /// Guest RAM for a device, chosen so that the VM plus the app stays under the
    /// jetsam ceiling. The ratio is a starting point: it is confirmed by the
    /// memory measurement on hardware and stored with the snapshot.
    public static func defaultGuestMemoryMB(totalRAMBytes: Int64) -> Int {
        let gigabytes = Double(totalRAMBytes) / 1_000_000_000
        let suggested = Int(gigabytes * 256) // ~25% of RAM, rounded below
        return min(max(suggested, 1024), 3072) / 256 * 256
    }
}

public struct SectionBudget: Equatable, Sendable {
    public var guestMemoryMB: Int
    public var reservedForGuestSystemMB: Int

    public init(guestMemoryMB: Int, reservedForGuestSystemMB: Int = 256) {
        self.guestMemoryMB = guestMemoryMB
        self.reservedForGuestSystemMB = reservedForGuestSystemMB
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
