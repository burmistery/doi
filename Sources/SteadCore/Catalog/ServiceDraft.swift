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
    /// Имя контейнера в docker; пусто — приложение придумает само.
    public var containerName: String
    /// У контейнера есть оболочка — покажем окно терминала.
    public var interactive: Bool
    /// Останавливать сразу SIGKILL.
    public var hardStop: Bool
    /// Оболочка терминала; пусто — `/bin/sh`.
    public var shell: String
    /// Расширенные параметры `docker run`: DNS, права, лимиты. Пусто — их нет.
    public var options: ContainerOptions?
    /// Запустить контейнер сразу после сохранения.
    public var startAfterCreate: Bool

    public init(
        image: String = "",
        title: String = "",
        registry: String = "",
        ports: [String] = [],
        volumes: [String] = [],
        environment: [String] = [],
        memoryMB: Int = 256,
        containerName: String = "",
        interactive: Bool = false,
        hardStop: Bool = false,
        shell: String = "",
        options: ContainerOptions? = nil,
        startAfterCreate: Bool = true
    ) {
        self.image = image
        self.title = title
        self.registry = registry
        self.ports = ports
        self.volumes = volumes
        self.environment = environment
        self.memoryMB = memoryMB
        self.containerName = containerName
        self.interactive = interactive
        self.hardStop = hardStop
        self.shell = shell
        self.options = options
        self.startAfterCreate = startAfterCreate
    }
}

public enum ServiceDraftError: Error, Equatable, CustomStringConvertible {
    case emptyImage
    case badPort(String, String)
    case badVolume(String)
    case badEnvironment(String)
    case badName(String)
    /// Имя контейнера занято другим сервисом: значение, название занявшего.
    case nameTaken(String, String)
    /// Образ собран для другой архитектуры: ссылка на образ, архитектура.
    case unsupportedArchitecture(String, String)
    /// Расширенный параметр не прошёл проверку: название параметра, причина.
    case badOption(String, String)

    public var description: String {
        switch self {
        case .emptyImage:
            return "укажи образ, например nginx:alpine"
        case .badPort(let value, let reason):
            return "порт «\(value)»: \(reason)"
        case .badVolume(let value):
            return "папка с данными «\(value)»: нужен вид имя:/путь внутри контейнера"
        case .badEnvironment(let value):
            return "переменная «\(value)»: нужен вид КЛЮЧ=значение"
        case .badName(let value):
            return "имя «\(value)»: только строчные латинские буквы, цифры и - _ . ; начинаться должно с буквы или цифры"
        case .nameTaken(let value, let owner):
            return "имя «\(value)» уже занято контейнером «\(owner)» — выбери другое"
        case .badOption(let option, let reason):
            // Имя параметра обязательно: без него «неверное значение» не найти.
            return "параметр «\(option)»: \(reason)"
        case .unsupportedArchitecture(let image, let architecture):
            // Коротко и без терминов Docker: что за образ, какая архитектура,
            // что делать. Эмуляции в продукте нет — это наше решение, и оно
            // называется вслух, чтобы отказ не выглядел поломкой.
            return "образ «\(image)» не запустится на iPhone: он собран для \(architecture). "
                + "Возьми arm64-вариант образа или подожди: эмуляцию мы ещё не добавили"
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
            do {
                _ = try PortMapping.parse(raw)
            } catch {
                throw ServiceDraftError.badPort(raw, "\(error)")
            }
            parsedPorts.append(raw.trimmingCharacters(in: .whitespaces))
        }

        var parsedVolumes: [String] = []
        for raw in volumes where !raw.trimmingCharacters(in: .whitespaces).isEmpty {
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
            parsedEnvironment[parts[0].trimmingCharacters(in: .whitespaces)] = String(parts[1])
        }

        let registry = registry.trimmingCharacters(in: .whitespaces)
        let nameText = containerName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !nameText.isEmpty {
            guard Self.isValidName(nameText) else { throw ServiceDraftError.badName(nameText) }
        }

        let titleText = title.trimmingCharacters(in: .whitespacesAndNewlines)

        // Параметры проверяются до демона: кривое значение — ошибка формы с
        // именем параметра, а не ответ Docker через полминуты.
        var validatedOptions: ContainerOptions?
        if let options {
            do {
                let value = try options.validated()
                validatedOptions = value.isEmpty ? nil : value
            } catch let error as ContainerOptionError {
                throw ServiceDraftError.badOption(error.optionName, error.detail)
            }
        }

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
            // Заявка, а не проверка: с образом это поле не сверяется, потому что
            // архитектура известна только реестру. Настоящая проверка — до
            // скачивания (`ImagePlatformInfo.verify`), здесь только метка.
            architectures: ["linux/arm64"],
            origin: .custom,
            registry: registry.isEmpty ? nil : registry,
            containerName: nameText.isEmpty ? nil : nameText,
            interactive: interactive,
            hardStop: hardStop,
            shell: shell.trimmingCharacters(in: .whitespaces).isEmpty
                ? nil
                : shell.trimmingCharacters(in: .whitespaces),
            options: validatedOptions,
            startAfterCreate: startAfterCreate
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

    /// Имя контейнера по правилам docker: `[a-z0-9][a-z0-9_.-]*`, до 63 символов.
    static func isValidName(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 63 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_.-")
        guard raw.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        guard let first = raw.unicodeScalars.first else { return false }
        return CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789").contains(first)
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