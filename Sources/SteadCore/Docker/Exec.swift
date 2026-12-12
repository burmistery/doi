// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Тело запроса `POST /containers/{id}/exec`.
public struct ExecCreateRequest: Codable, Equatable, Sendable {
    public var cmd: [String]
    public var attachStdout: Bool
    public var attachStderr: Bool

    public init(cmd: [String], attachStdout: Bool = true, attachStderr: Bool = true) {
        self.cmd = cmd
        self.attachStdout = attachStdout
        self.attachStderr = attachStderr
    }

    enum CodingKeys: String, CodingKey {
        case cmd = "Cmd"
        case attachStdout = "AttachStdout"
        case attachStderr = "AttachStderr"
    }
}

/// Ответ на создание exec: нужен только идентификатор.
public struct ExecCreated: Codable, Equatable, Sendable {
    public var id: String

    public init(id: String) {
        self.id = id
    }

    enum CodingKeys: String, CodingKey {
        case id = "Id"
    }
}

/// Тело запроса `POST /exec/{id}/start`.
public struct ExecStartRequest: Codable, Equatable, Sendable {
    public var detach: Bool
    public var tty: Bool

    public init(detach: Bool = false, tty: Bool = false) {
        self.detach = detach
        self.tty = tty
    }

    enum CodingKeys: String, CodingKey {
        case detach = "Detach"
        case tty = "Tty"
    }
}

/// `GET /exec/{id}/json`: код возврата нужен, чтобы отличить ошибку от вывода.
public struct ExecInspect: Codable, Equatable, Sendable {
    public var exitCode: Int?
    public var running: Bool?

    public init(exitCode: Int? = nil, running: Bool? = nil) {
        self.exitCode = exitCode
        self.running = running
    }

    enum CodingKeys: String, CodingKey {
        case exitCode = "ExitCode"
        case running = "Running"
    }
}
