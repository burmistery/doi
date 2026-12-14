// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Диагностика зависшего `docker create` (`t_d1bb4b19`): что ответил (или не
/// ответил) демон, сколько места на диске данных и что в консоли гостя.
///
/// Данные, а не готовый текст: слова интерфейса — в каталоге строк
/// (`journal.create.hang.*`), здесь только факты.
public struct CreateDiagnosticReport: Equatable, Sendable {
    public var seconds: TimeInterval
    public var dockerInfo: String
    public var disk: String
    public var processes: String
    public var kernel: String

    public init(
        seconds: TimeInterval,
        dockerInfo: String,
        disk: String,
        processes: String,
        kernel: String
    ) {
        self.seconds = seconds
        self.dockerInfo = dockerInfo
        self.disk = disk
        self.processes = processes
        self.kernel = kernel
    }

    /// Строки журнала по фактам: одна на каждый собранный факт (`t_d90b115c`).
    /// Текст выбирает приложение по ключу, здесь только ключ и значения.
    public var journalMessages: [LocalizedMessage] {
        [
            LocalizedMessage("journal.create.hang.timeout", .number(Int(seconds.rounded()))),
            LocalizedMessage("journal.create.hang.info", .text(dockerInfo)),
            LocalizedMessage("journal.create.hang.disk", .text(disk)),
            LocalizedMessage("journal.create.hang.processes", .text(processes)),
            LocalizedMessage("journal.create.hang.kernel", .text(kernel)),
        ]
    }
}

public enum CreateHangDiagnostics {
    /// Столько строк консоли гостя показываем в каждой сводке.
    public static let consoleLines = 6
    /// Сколько ждём каждый диагностический запрос, чтобы не висеть на том же
    /// демоне ещё минутами.
    public static let probeTimeout: TimeInterval = 5

    /// Короткая сводка `GET /info` (`docker info`).
    public static func infoSummary(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var parts: [String] = []
        if let version = object["ServerVersion"] as? String { parts.append("ServerVersion=\(version)") }
        if let driver = object["Driver"] as? String { parts.append("Driver=\(driver)") }
        if let containers = (object["Containers"] as? NSNumber)?.intValue { parts.append("Containers=\(containers)") }
        if let running = (object["ContainersRunning"] as? NSNumber)?.intValue { parts.append("Running=\(running)") }
        if let images = (object["Images"] as? NSNumber)?.intValue { parts.append("Images=\(images)") }
        if let cpus = (object["NCPU"] as? NSNumber)?.intValue { parts.append("NCPU=\(cpus)") }
        if let memory = (object["MemTotal"] as? NSNumber)?.int64Value {
            parts.append("MemTotal=\(memory / 1_000_000)MB")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Сводка `GET /system/df`: размер слоёв, число образов, контейнеров, томов.
    public static func diskSummary(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var parts: [String] = []
        if let layers = (object["LayersSize"] as? NSNumber)?.int64Value {
            parts.append("LayersSize=\(layers / 1_000_000)MB")
        }
        if let images = (object["Images"] as? [Any]) { parts.append("Images=\(images.count)") }
        if let containers = (object["Containers"] as? [Any]) { parts.append("Containers=\(containers.count)") }
        if let volumes = (object["Volumes"] as? [Any]) { parts.append("Volumes=\(volumes.count)") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Что даёт консоль гостя (`console.log`): процессы docker и следы ядра/диска.
    public static func guestSections(
        from console: String,
        maxLines: Int = 50
    ) -> (processes: String, kernel: String) {
        let lines = console.split(separator: "\n").map(String.init)
        let processLines = lines.filter { line in
            let lower = line.lowercased()
            return lower.contains("dockerd") || lower.contains("containerd")
                || lower.contains("stead-agent") || lower.contains("pid")
        }.suffix(maxLines).joined(separator: " | ")
        let kernelLines = lines.filter { line in
            let lower = line.lowercased()
            return lower.contains("ext4") || lower.contains("i/o error")
                || lower.contains("vdb") || lower.contains("soft lockup")
                || lower.contains("out of memory") || lower.contains("oom")
                || lower.contains("killed process") || lower.contains("blk_update")
        }.suffix(maxLines).joined(separator: " | ")
        return (
            processLines.isEmpty ? "no dockerd/containerd lines in guest console" : processLines,
            kernelLines.isEmpty ? "no disk/kernel lines in guest console" : kernelLines
        )
    }

    /// Собирает пакет после таймаута `create`: `docker info` и `/system/df`
    /// спрашиваются параллельно, каждый со своим коротким сроком — молчащий
    /// демон не должен задерживать журнал ещё на два срока подряд (`t_d1bb4b19`).
    public static func collect(
        seconds: TimeInterval,
        client: DockerClient,
        probe: TimeInterval = probeTimeout,
        console: @Sendable () -> String = { "" }
    ) async -> CreateDiagnosticReport {
        async let info = probeResult { try await client.info(deadline: probe) }
        async let disk = probeResult { try await client.systemDF(deadline: probe) }
        let (infoResult, diskResult) = await (info, disk)
        return report(seconds: seconds, info: infoResult, disk: diskResult, console: console())
    }

    private static func probeResult(
        _ body: @escaping @Sendable () async throws -> DockerResponse
    ) async -> Result<DockerResponse, Error> {
        do {
            return .success(try await body())
        } catch {
            return .failure(error)
        }
    }

    /// Собирает отчёт из того, что успели спросить после таймаута `create`.
    /// Ответ, которого нет, не выбрасывается, а называется словами — иначе по
    /// журналу не понять, демон молчит или упал уже на пробе.
    public static func report(
        seconds: TimeInterval,
        info: Result<DockerResponse, Error>,
        disk: Result<DockerResponse, Error>,
        console: String
    ) -> CreateDiagnosticReport {
        let infoText: String
        switch info {
        case .success(let response):
            guard (200..<300).contains(response.status) else {
                infoText = "docker info answered \(response.status)"
                break
            }
            infoText = infoSummary(from: response.body) ?? "docker info answer not parsed"
        case .failure(let error):
            infoText = "docker info: \(Self.failureText(error))"
        }
        let diskText: String
        switch disk {
        case .success(let response):
            guard (200..<300).contains(response.status) else {
                diskText = "df answered \(response.status)"
                break
            }
            diskText = diskSummary(from: response.body) ?? "/system/df answer not parsed"
        case .failure(let error):
            diskText = "df: \(Self.failureText(error))"
        }
        let sections = guestSections(from: console)
        return CreateDiagnosticReport(
            seconds: seconds,
            dockerInfo: infoText,
            disk: diskText,
            processes: sections.processes,
            kernel: sections.kernel
        )
    }

    private static func failureText(_ error: Error) -> String {
        if let timeout = error as? CallTimeout {
            return "daemon did not answer within \(Int(timeout.seconds.rounded())) s"
        }
        return "\(error)"
    }
}
