// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что пользователь ввёл в форме «свой сервис», до проверки.
///
/// Строки держим строками: человек вводит их текстом (`8082:80`, `data:/var/lib`),
/// а разбор и ошибки — здесь, в ядре, чтобы это можно было проверить тестами на
/// Linux без сборки приложения.
public struct ServiceDraft: Equatable, Sendable {
    public var image: String
    public var title: String
    public var registry: String
    public var ports: [String]
    public var volumes: [String]
    public var environment: [String]
    public var memoryMB: Int

    public init(
        image: String = "",
        title: String = "",
        registry: String = "",
        ports: [String] = [],
        volumes: [String] = [],
        environment: [String] = [],
        memoryMB: Int = 256
    ) {
        self.image = image
        self.title = title
        self.registry = registry
        self.ports = ports
        self.volumes = volumes
        self.environment = environment
        self.memoryMB = memoryMB
    }
}

public enum ServiceDraftError: Error, Equatable, CustomStringConvertible {
    case emptyImage
    case badPort(String, String)
    case badVolume(String)
    case badEnvironment(String)
    case unsafeValue(String)

    public var description: String {
        switch self {
        case .emptyImage:
            return "укажи образ, например nginx:alpine"
        case .badPort(let value, let reason):
            return "порт «\(value)»: \(reason)"
        case .badVolume(let value):
            return "том «\(value)»: нужен вид имя:/путь внутри контейнера"
        case .badEnvironment(let value):
            return "переменная «\(value)»: нужен вид КЛЮЧ=значение"
        case .unsafeValue(let value):
            return "значение «\(value)» содержит символы оболочки ($(...), обратные кавычки, ;, |, &&, <, >). Они не нужны: контейнер получает строку как есть"
        }
    }
}

extension ServiceDraft {
    /// Проверяет ввод и превращает его в сервис, который умеет запускать движок.
    ///
    /// Проверка идёт до обращения к демону: иначе кривой порт всплывал бы
    /// отказом Docker через полминуты, и было бы непонятно, что виноват ввод.
    public func makeService(id: String) throws -> CatalogService {
        let trimmedImage = image.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedImage.isEmpty else { throw ServiceDraftError.emptyImage }

        var parsedPorts: [String] = []
        for raw in ports where !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            guard Self.isSafe(raw) else { throw ServiceDraftError.unsafeValue(raw) }
            do {
                _ = try PortMapping.parse(raw)
            } catch {
                throw ServiceDraftError.badPort(raw, "\(error)")
            }
            parsedPorts.append(raw.trimmingCharacters(in: .whitespaces))
        }

        var parsedVolumes: [String] = []
        for raw in volumes where !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            guard Self.isSafe(raw) else { throw ServiceDraftError.unsafeValue(raw) }
            guard Self.isValidVolume(raw) else { throw ServiceDraftError.badVolume(raw) }
            parsedVolumes.append(raw.trimmingCharacters(in: .whitespaces))
        }

        var parsedEnvironment: [String: String] = [:]
        for raw in environment where !raw.trimmingCharacters(in: .whitespaces).isEmpty {
            let parts = raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  !parts[0].trimmingCharacters(in: .whitespaces).isEmpty else {
                throw ServiceDraftError.badEnvironment(raw)
            }
            guard Self.isSafe(raw) else { throw ServiceDraftError.unsafeValue(raw) }
            parsedEnvironment[parts[0].trimmingCharacters(in: .whitespaces)] = String(parts[1])
        }

        let registry = registry.trimmingCharacters(in: .whitespaces)
        guard Self.isSafe(registry), Self.isSafe(trimmedImage) else {
            throw ServiceDraftError.unsafeValue(registry.isEmpty ? trimmedImage : registry)
        }
        let titleText = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return CatalogService(
            id: id,
            title: titleText.isEmpty ? Self.title(from: trimmedImage) : titleText,
            summary: trimmedImage,
            image: trimmedImage,
            category: .app,
            ports: parsedPorts,
            volumes: parsedVolumes,
            environment: parsedEnvironment,
            memoryLimitMB: max(memoryMB, 16),
            architectures: ["linux/arm64"],
            origin: .custom,
            registry: registry.isEmpty ? nil : registry
        )
    }

    /// Имя по умолчанию из образа: `nginx:alpine` → `nginx`, `ghcr.io/a/b` → `b`.
    static func title(from image: String) -> String {
        var name = image
        if let slash = name.lastIndex(of: "/") {
            name = String(name[name.index(after: slash)...])
        }
        if let colon = name.lastIndex(of: ":") {
            name = String(name[..<colon])
        }
        return name.isEmpty ? image : name
    }

    /// Отсекает символы оболочки.
    ///
    /// Docker получает переменные массивом строк и ничего не подставляет, но
    /// значение с `$(...)` или обратными кавычками в чужом коде (и в нашем
    /// собственном отладочном шелле) выглядит как команда — такую строку лучше
    /// не принимать вовсе, чем потом объяснять, почему она «сработала».
    static func isSafe(_ raw: String) -> Bool {
        let forbidden = ["$(", "`", ";", "|", "&&", "<", ">", "\n", "\r", "$(( "]
        if forbidden.contains(where: { raw.contains($0) }) { return false }
        return true
    }

    /// Том в виде `имя:/путь` или `/хост:/путь`; обе части непустые.
    static func isValidVolume(_ raw: String) -> Bool {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        let source = parts[0].trimmingCharacters(in: .whitespaces)
        let target = parts[1].trimmingCharacters(in: .whitespaces)
        return !source.isEmpty && target.hasPrefix("/")
    }
}