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
    /// Имя, которое будет видно пользователю; пусто — название из образа.
    /// Docker-имя выдаётся приложением и здесь не задаётся.
    public var displayName: String
    /// У контейнера есть оболочка — покажем окно терминала.
    public var interactive: Bool
    /// Останавливать сразу SIGKILL.
    public var hardStop: Bool
    /// Оболочка терминала; пусто — `/bin/sh`.
    public var shell: String
    /// Расширенные параметры `docker run`: DNS, права, лимиты. Пусто — их нет.
    public var options: ContainerOptions?

    public init(
        image: String = "",
        title: String = "",
        registry: String = "",
        ports: [String] = [],
        volumes: [String] = [],
        environment: [String] = [],
        memoryMB: Int = 256,
        displayName: String = "",
        interactive: Bool = false,
        hardStop: Bool = false,
        shell: String = "",
        options: ContainerOptions? = nil
    ) {
        self.image = image
        self.title = title
        self.registry = registry
        self.ports = ports
        self.volumes = volumes
        self.environment = environment
        self.memoryMB = memoryMB
        self.displayName = displayName
        self.interactive = interactive
        self.hardStop = hardStop
        self.shell = shell
        self.options = options
    }
}

public enum ServiceDraftError: Error, Equatable, CustomStringConvertible {
    case emptyImage
    case badPort(String, String)
    case badVolume(String)
    case badEnvironment(String)
    /// Имя на экране длиннее предела: сколько символов ввёл человек.
    case displayNameTooLong(Int)
    /// В имени перенос строки или другой невидимый символ.
    case displayNameNotPrintable
    /// Образ собран для другой архитектуры: ссылка на образ, архитектура.
    case unsupportedArchitecture(String, String)
    /// Расширенный параметр не прошёл проверку: название параметра, причина.
    ///
    /// Оба значения — ``LocalizedMessage``: значение не прошло проверку в ядре,
    /// а слова выбирает приложение (`message` в `coreText`). Остальные отказы
    /// формы пока строки — их переезд в каталог отдельная карточка.
    case badOption(option: LocalizedMessage, reason: LocalizedMessage)
    /// Сохранение не удалось по причине, которая не относится к полю формы:
    /// имя поля здесь было бы враньём (диск, состояние контейнера).
    case couldNotSave(String)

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
        case .displayNameTooLong(let length):
            // Текст у поля, не внизу: что не так и что сделать.
            return "имя длиннее \(CatalogService.maxDisplayNameLength) символов (сейчас \(length)). "
                + "Сократи его — остальное не влезет в карточку"
        case .displayNameNotPrintable:
            return "в имени есть перенос строки или невидимый символ. Убери его: имя в карточке идёт одной строкой"
        case .badOption(let option, let reason):
            // Имя параметра обязательно: без него «неверное значение» не найти.
            // Приложение рендерит `message` на своём языке; здесь — русский,
            // потому что `description` не знает языка приложения.
            return Self.render(Self.badOptionMessage(option: option, reason: reason))
        case .couldNotSave(let reason):
            return reason
        case .unsupportedArchitecture(let image, let architecture):
            // Коротко и без терминов Docker: что за образ, какая архитектура,
            // что делать. Эмуляции в продукте нет — это наше решение, и оно
            // называется вслух, чтобы отказ не выглядел поломкой.
            return "образ «\(image)» не запустится на iPhone: он собран для \(architecture). "
                + "Возьми arm64-вариант образа или подожди: эмуляцию мы ещё не добавили"
        }
    }

    /// Готовое сообщение для экрана на языке приложения: `nil` — случай ещё не
    /// переведён и остаётся строкой в `description`.
    ///
    /// Пока переведён только отказ параметра: остальные случаи переезжают в
    /// каталог отдельной карточкой, и до тех пор приложение показывает
    /// `description`.
    public var message: LocalizedMessage? {
        guard case .badOption(let option, let reason) = self else { return nil }
        return Self.badOptionMessage(option: option, reason: reason)
    }

    private static func badOptionMessage(
        option: LocalizedMessage,
        reason: LocalizedMessage
    ) -> LocalizedMessage {
        LocalizedMessage("service.draft.badOption", .message(option), .message(reason))
    }

    /// Текст на языке-источнике: `description` языка приложения не знает.
    private static func render(_ message: LocalizedMessage) -> String {
        message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }
}

extension ServiceDraft {
    /// Проверяет ввод и превращает его в сервис, который умеет запускать движок.
    ///
    /// Проверка идёт до обращения к демону: иначе кривой порт всплывал бы
    /// отказом Docker через полминуты, и было бы непонятно, что виноват ввод.
    ///
    /// `dockerName` передаётся при правке: docker-имя выдаётся один раз и не
    /// меняется, поэтому правка формы не может его переписать. `taken` —
    /// docker-имена остальных сервисов: новое имя проверяется только на
    /// уникальность, а совпадение пользовательских имён — предупреждение, не
    /// отказ.
    public func makeService(
        id: String,
        dockerName: String? = nil,
        taken: Set<String> = []
    ) throws -> CatalogService {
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

        // Пользовательское имя: формат свободный — это подпись на экране, а не
        // имя в docker. Занятость не проверяем вовсе: docker-имена всё равно
        // разные, а совпадение на экране только предупредим.
        let nameText = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !nameText.isEmpty { try CatalogService.validateDisplayName(nameText) }

        let titleText = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = titleText.isEmpty ? Self.title(from: trimmedImage) : titleText
        let trimmedRegistry = registry.trimmingCharacters(in: .whitespaces)

        // Параметры проверяются до демона: кривое значение — ошибка формы с
        // именем параметра, а не ответ Docker через полминуты.
        var validatedOptions: ContainerOptions?
        if let options {
            do {
                let value = try options.validated()
                validatedOptions = value.isEmpty ? nil : value
            } catch let error as ContainerOptionError {
                throw ServiceDraftError.badOption(option: error.optionName, reason: error.detail)
            }
        }

        return CatalogService(
            id: id,
            title: resolvedTitle,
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
            registry: trimmedRegistry.isEmpty ? nil : trimmedRegistry,
            // Имя на экране — то, что ввёл человек; docker-имя выдаётся один раз
            // (при создании) и дальше не меняется.
            displayName: nameText.isEmpty ? nil : nameText,
            dockerName: dockerName ?? ContainerName.dockerName(
                base: ContainerName.baseName(preferred: nameText, fallback: resolvedTitle),
                id: id,
                taken: taken
            ),
            interactive: interactive,
            hardStop: hardStop,
            shell: shell.trimmingCharacters(in: .whitespaces).isEmpty
                ? nil
                : shell.trimmingCharacters(in: .whitespaces),
            options: validatedOptions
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