// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Lifecycle of the guest environment.
///
/// The UI is driven by this state, not by QEMU callbacks: every transition is
/// validated here so a stray callback cannot show "ready" on a dead VM.
public enum EngineState: String, Equatable, Sendable {
    /// Nothing allocated, no VM running.
    case stopped
    /// Unpacking the bundled image or restoring a snapshot.
    case preparing
    /// Cold boot: kernel and `dockerd` are starting.
    case booting
    /// `dockerd` answered `/_ping`; containers can be managed.
    case ready
    /// Snapshot saved or VM paused; resumable without a cold boot.
    case paused
    case failed
}

public enum EngineEvent: Equatable, Sendable {
    case prepare
    case booted
    case pause
    case resume
    case stop
    case fail(String)
}

public enum EngineStateError: Error, Equatable, CustomStringConvertible {
    case invalidTransition(from: EngineState, event: EngineEvent)

    public var description: String {
        switch self {
        case .invalidTransition(let state, let event):
            return "переход \(event) невозможен из состояния \(state.rawValue)"
        }
    }
}

public struct EngineStateMachine: Equatable, Sendable {
    public private(set) var state: EngineState
    public private(set) var lastError: String?

    public init(state: EngineState = .stopped) {
        self.state = state
        self.lastError = nil
    }

    public mutating func apply(_ event: EngineEvent) throws {
        switch (state, event) {
        case (.stopped, .prepare), (.failed, .prepare), (.paused, .prepare):
            state = .preparing
            lastError = nil
        case (.preparing, .booted):
            state = .booting
        case (.booting, .booted):
            state = .ready
        case (.ready, .pause), (.booting, .pause):
            state = .paused
        case (.paused, .resume):
            state = .ready
        case (_, .stop):
            state = .stopped
        case (_, .fail(let message)):
            state = .failed
            lastError = message
        default:
            throw EngineStateError.invalidTransition(from: state, event: event)
        }
    }

    public var isRunning: Bool {
        state == .ready || state == .booting || state == .paused
    }
}
