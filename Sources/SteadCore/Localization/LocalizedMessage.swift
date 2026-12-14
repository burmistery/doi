// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Текст интерфейса, собранный ядром, но ещё не показанный.
///
/// Ядро (`SteadCore`) не знает, на каком языке говорит приложение, и не читает
/// каталог строк: оно возвращает значение — ключ и аргументы, — а приложение
/// подставляет текст на текущем языке:
///
/// ```swift
/// failure.headline.text(using: catalog, language: language)
/// ```
///
/// Так ядро остаётся языконезависимым: одна и та же причина отказа годится и для
/// русского, и для английского экрана, а тест ядра сравнивает ключи и
/// аргументы, а не формулировку (иначе тест закреплял бы перевод).
///
/// Что сообщением **не** становится: сырые ответы Docker API, коды (`errno`,
/// HTTP-статусы), имена сервисов и путей. Они остаются текстом как есть и
/// попадают в «Подробности» — переводить их нечего и незачем.
public struct LocalizedMessage: Equatable, Hashable, Sendable, Codable {
    /// Значение подстановки: `%@` — текст, `%d` — число.
    ///
    /// Вложенное сообщение (`case message`) нужно для составных текстов вроде
    /// «Docker не запустился: <причина>. <совет>»: перевод решает, где стоят
    /// части, а собирает их один и тот же механизм подстановки.
    public indirect enum Value: Equatable, Hashable, Sendable, Codable {
        case text(String)
        case number(Int)
        case message(LocalizedMessage)

        /// Как значение выглядит в подстановке-заглушке (см. ``LocalizedMessage/placeholders``).
        public var placeholder: String {
            switch self {
            case .text(let value): return value
            case .number(let value): return String(value)
            case .message(let message): return message.logText
            }
        }
    }

    /// Ключ каталога (`boot.failure.image.missing`). Он же — признак вынесенной
    /// строки: кириллицы в ключах нет, `scripts/l10n-audit.py` их не считает.
    public let key: String
    /// Аргументы подстановки в порядке ключа (`%@`, `%d`, `%2$@`).
    public let values: [Value]
    /// Число для выбора формы множественного числа (`<key>.one/.few/.many/.other`).
    /// `nil` — обычная строка. Подставляется первым аргументом.
    public let pluralCount: Int?

    public init(_ key: String, _ values: Value...) {
        self.init(key: key, values: values)
    }

    public init(key: String, values: [Value] = [], plural: Int? = nil) {
        self.key = key
        self.values = values
        self.pluralCount = plural
    }

    /// Простая строка без подстановок.
    public static func text(_ key: String) -> LocalizedMessage {
        LocalizedMessage(key)
    }

    /// Строка с числом в подстановке: `LocalizedMessage("boot.exit.code", .number(7))`.
    public static func number(_ key: String, _ value: Int) -> LocalizedMessage {
        LocalizedMessage(key, .number(value))
    }

    /// Сообщение с формой множественного числа: `plural("boot.duration.minutes", count: 3)`.
    public static func plural(_ key: String, count: Int) -> LocalizedMessage {
        LocalizedMessage(key: key, plural: count)
    }

    /// Готовый текст, который не переводится: код выхода, путь, строка лога,
    /// ответ Docker API.
    ///
    /// Ключа в каталоге у такого значения нет, поэтому рендер возвращает его
    /// как есть (``StringsCatalog/text(_:language:)`` отдаёт сам ключ, если
    /// строки не нашёл). Нужно там, где рядом с сообщением лежит техническая
    /// деталь: журнал хранит и то, и другое одним значением — но переводить
    /// деталь нечего.
    public static func untranslated(_ text: String) -> LocalizedMessage {
        LocalizedMessage(key: text)
    }

    /// Значения подстановок словами — то, что сравнивает тест ядра.
    ///
    /// Для сообщения с числом (`plural`) первым идёт само число: оно подставляется
    /// первым аргументом шаблона.
    public var placeholders: [String] {
        var result: [String] = []
        if let pluralCount { result.append(String(pluralCount)) }
        result.append(contentsOf: values.map(\.placeholder))
        return result
    }

    /// Готовая строка на языке `language`. Язык выбирает приложение, не ядро.
    ///
    /// Запасной путь у каталога свой: нет перевода — русский текст, нет строки —
    /// сам ключ (видно на экране и в тесте, а не пустая кнопка).
    public func text(using catalog: StringsCatalog, language: String) -> String {
        var arguments: [Any] = values.map { value in
            switch value {
            case .text(let text): return text
            case .number(let number): return number
            case .message(let message): return message.text(using: catalog, language: language)
            }
        }
        if let pluralCount {
            let template = catalog.plural(key, count: pluralCount, language: language)
            arguments.insert(pluralCount, at: 0)
            return StringsCatalog.substitute(template, arguments: arguments)
        }
        return catalog.format(key, language: language, arguments: arguments)
    }

    /// Машинная запись сообщения для журнала и тестов: `key(значение, 3)`.
    ///
    /// Нужна там, где текст ещё не показан человеку (передача по журналу,
    /// сравнение в тесте). На экран она не попадает: там ``text(using:language:)``.
    public var logText: String {
        guard !values.isEmpty || pluralCount != nil else { return key }
        return "\(key)(\(placeholders.joined(separator: ", ")))"
    }
}

/// Ошибка ядра, у которой есть человеческий текст: ключ и аргументы.
///
/// Приложение приводит такую ошибку к строке тем же путём, что и остальные
/// сообщения ядра (`coreText`), а `CustomStringConvertible` остаётся для журнала
/// и отладки — на экран машинная запись не попадает.
public protocol LocalizedMessageError: Error {
    var message: LocalizedMessage { get }
}

public extension LocalizedMessage {
    /// Сообщение из ошибки: у ошибки ядра — её текст, у чужой — как есть.
    ///
    /// Нужно там, где причина приходит как `Error`, а уходит в журнал или в
    /// «Подробности»: у `RestoreStall` и `SnapshotCommitError` есть ключи, у
    /// брошенного движком текста — нет, и переводить его нечего.
    static func of(_ error: Error) -> LocalizedMessage {
        (error as? any LocalizedMessageError)?.message ?? .untranslated("\(error)")
    }

    /// Строка, у которой нет каталога под рукой: ключ вместо текста.
    ///
    /// Так ядро отдаёт сообщение для тех, кто не умеет его рендерить (сырой
    /// журнал, отладочная печать). Осознанно не `CustomStringConvertible`:
    /// случайная интерполяция `\(message)` должна быть видна на ревью, а не
    /// молча показывать ключ вместо перевода.
    var unresolved: String { logText }
}
