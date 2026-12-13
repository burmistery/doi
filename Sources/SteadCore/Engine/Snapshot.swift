// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Everything that has to match for a snapshot to be restorable.
///
/// QEMU saves the whole machine: a snapshot taken by a different build, with a
/// different amount of RAM or a different guest image, either fails to load or
/// loads into a subtly broken guest. Checking this before starting is cheaper
/// than debugging a hang.
public struct RuntimeFingerprint: Equatable, Sendable, Codable {
    public var appVersion: String
    public var qemuVersion: String
    public var guestImageDigest: String

    public init(appVersion: String, qemuVersion: String, guestImageDigest: String) {
        self.appVersion = appVersion
        self.qemuVersion = qemuVersion
        self.guestImageDigest = guestImageDigest
    }
}

public struct SnapshotManifest: Equatable, Sendable, Codable {
    public var fingerprint: RuntimeFingerprint
    public var memoryMB: Int
    public var cpuCount: Int
    public var diskSizeGB: Int
    public var createdAt: Date

    public init(
        fingerprint: RuntimeFingerprint,
        memoryMB: Int,
        cpuCount: Int,
        diskSizeGB: Int,
        createdAt: Date = Date()
    ) {
        self.fingerprint = fingerprint
        self.memoryMB = memoryMB
        self.cpuCount = cpuCount
        self.diskSizeGB = diskSizeGB
        self.createdAt = createdAt
    }
}

public enum StartDecision: Equatable, Sendable {
    case restoreSnapshot
    case coldBoot(reason: ColdBootReason)

    public var isRestore: Bool {
        if case .restoreSnapshot = self { return true }
        return false
    }
}

public enum ColdBootReason: String, Equatable, Sendable, CustomStringConvertible {
    case noSnapshot
    case appUpdated
    case qemuChanged
    case guestImageChanged
    case resourcesChanged

    public var description: String {
        switch self {
        case .noSnapshot: return "сохранённого состояния ещё нет"
        case .appUpdated: return "приложение обновилось"
        case .qemuChanged: return "изменился Docker"
        case .guestImageChanged: return "изменился гостевой образ"
        case .resourcesChanged: return "изменились ресурсы Docker"
        }
    }
}

public enum SnapshotPolicy {
    /// Decides whether to restore or to boot cold, with a reason the UI can show
    /// before the user waits two minutes.
    public static func decide(
        snapshot: SnapshotManifest?,
        currentFingerprint: RuntimeFingerprint,
        requestedMemoryMB: Int,
        requestedCPUCount: Int,
        requestedDiskSizeGB: Int
    ) -> StartDecision {
        guard let snapshot else { return .coldBoot(reason: .noSnapshot) }
        if snapshot.fingerprint.appVersion != currentFingerprint.appVersion {
            return .coldBoot(reason: .appUpdated)
        }
        if snapshot.fingerprint.qemuVersion != currentFingerprint.qemuVersion {
            return .coldBoot(reason: .qemuChanged)
        }
        if snapshot.fingerprint.guestImageDigest != currentFingerprint.guestImageDigest {
            return .coldBoot(reason: .guestImageChanged)
        }
        if snapshot.memoryMB != requestedMemoryMB
            || snapshot.cpuCount != requestedCPUCount
            || snapshot.diskSizeGB != requestedDiskSizeGB {
            return .coldBoot(reason: .resourcesChanged)
        }
        return .restoreSnapshot
    }
}
