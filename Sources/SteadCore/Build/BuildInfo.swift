// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Сведения о сборке: версия продукта, номер сборки, коммит, дата, ветка и
/// версия Alpine в гостевом образе.
///
/// Значения не хардкодятся в исходниках: их пишет `scripts/gen-build-info.sh`
/// в `App/Resources/build-info.json` до компиляции. Версия продукта
/// (`version`) — `MARKETING_VERSION` из `project.yml`, меняется руками при
/// значимых изменениях; номер сборки (`build`) растёт сам на каждой сборке,
/// включая пересборку того же коммита. `alpine` приходит из отметки гостевого
/// образа (`/etc/alpine-release`, пишет `scripts/prepare-guest.sh`).
public struct BuildInfo: Codable, Sendable, Equatable {
    /// Версия продукта `MAJOR.MINOR`.
    public var version: String
    /// Номер сборки: строка, потому что номер может быть большим.
    public var build: String
    /// Короткий sha коммита (7 символов).
    public var sha: String
    /// Дата сборки `YYYY-MM-DD`.
    public var date: String
    /// Ветка, из которой собрано (или `HEAD` на detached-коммите).
    public var branch: String
    /// Версия Alpine в гостевом образе, например `3.25.0`. `nil` — старый
    /// образ без отметки сборки.
    public var alpine: String?

    public init(
        version: String,
        build: String,
        sha: String,
        date: String,
        branch: String,
        alpine: String? = nil
    ) {
        self.version = version
        self.build = build
        self.sha = sha
        self.date = date
        self.branch = branch
        self.alpine = alpine
    }

    public init(data: Data) throws {
        self = try JSONDecoder().decode(BuildInfo.self, from: data)
    }

    /// Пустые сведения: файла сборки нет (например, в тестах ядра).
    public static let empty = BuildInfo(version: "", build: "", sha: "", date: "", branch: "")

    /// Есть ли настоящие значения сборки, а не заглушка.
    public var isKnown: Bool {
        !version.isEmpty && !build.isEmpty
    }

    /// Одной строкой: `Stead 0.5 (214) @ abc1234`.
    ///
    /// Этой строкой начинается журнал запусков и `install.sh` печатает её после
    /// установки, поэтому формат стабилен и разбирается глазами.
    public var banner: String {
        "Stead \(version) (\(build)) @ \(sha)"
    }

    /// Строка для копирования в баг-репорт: версия программы, sha и версии
    /// Docker, Alpine и QEMU — всё в одну строку.
    public func summaryLine(docker: String, alpine: String, qemu: String) -> String {
        "\(banner) · Docker \(docker) · Alpine \(alpine) · QEMU \(qemu)"
    }
}
