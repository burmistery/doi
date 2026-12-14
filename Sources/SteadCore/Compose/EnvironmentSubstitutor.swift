// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Expands `${VAR}` forms the way compose does, using a fixed environment.
///
/// Supported: `$VAR`, `${VAR}`, `${VAR:-default}`, `${VAR-default}`,
/// `${VAR:?error}`, `${VAR?error}`, `${VAR:+alt}`, `${VAR+alt}` and `$$` as an
/// escaped dollar. Anything else inside braces is an error rather than a silent
/// pass-through — a mis-typed variable should fail loudly at import time.
public struct EnvironmentSubstitutor: Sendable {
    public let environment: [String: String]

    public init(environment: [String: String]) {
        self.environment = environment
    }

    public func expand(_ input: String) throws -> String {
        if !input.contains("$") { return input }

        var result = ""
        var index = input.startIndex
        while index < input.endIndex {
            let character = input[index]
            guard character == "$" else {
                result.append(character)
                index = input.index(after: index)
                continue
            }

            let next = input.index(after: index)
            guard next < input.endIndex else {
                result.append(character)
                break
            }

            if input[next] == "$" {
                result.append("$")
                index = input.index(after: next)
                continue
            }

            if input[next] == "{" {
                let start = next
                var depth = 0
                var cursor = start
                var closing: String.Index?
                while cursor < input.endIndex {
                    if input[cursor] == "{" { depth += 1 }
                    if input[cursor] == "}" {
                        depth -= 1
                        if depth == 0 {
                            closing = cursor
                            break
                        }
                    }
                    cursor = input.index(after: cursor)
                }
                guard let end = closing else {
                    throw EnvironmentExpansionError.unterminated(input)
                }
                let expression = String(input[input.index(after: start)..<end])
                result += try evaluate(expression)
                index = input.index(after: end)
                continue
            }

            // Bare $NAME
            var cursor = next
            var name = ""
            while cursor < input.endIndex, isNameCharacter(input[cursor]) {
                name.append(input[cursor])
                cursor = input.index(after: cursor)
            }
            if name.isEmpty {
                result.append("$")
                index = next
                continue
            }
            result += environment[name] ?? ""
            index = cursor
        }
        return result
    }

    /// Expands every string in a dictionary's values.
    public func expand(_ input: [String: String]) throws -> [String: String] {
        var output: [String: String] = [:]
        for (key, value) in input {
            output[key] = try expand(value)
        }
        return output
    }

    private func isNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    private func evaluate(_ expression: String) throws -> String {
        // Split at the first operator: `:-`, `-`, `:?`, `?`, `:+`, `+`
        let operators = [":-", ":?", ":+", "-", "?", "+"]
        for op in operators {
            if let range = expression.range(of: op) {
                let name = String(expression[expression.startIndex..<range.lowerBound])
                let argument = String(expression[range.upperBound...])
                guard isName(name) else {
                    throw EnvironmentExpansionError.badExpression(expression)
                }
                let value = environment[name]
                let isEmpty = value == nil || value == ""
                switch op {
                case ":-": return isEmpty ? try expand(argument) : (value ?? "")
                case "-":
                    if let value { return value }
                    return try expand(argument)
                case ":?": if isEmpty { throw EnvironmentExpansionError.required(name) }
                    return value ?? ""
                case "?": if value == nil { throw EnvironmentExpansionError.required(name) }
                    return value ?? ""
                case ":+": return isEmpty ? "" : (try expand(argument))
                case "+":
                    guard value != nil else { return "" }
                    return try expand(argument)
                default: break
                }
            }
        }
        guard isName(expression) else {
            throw EnvironmentExpansionError.badExpression(expression)
        }
        return environment[expression] ?? ""
    }

    private func isName(_ value: String) -> Bool {
        guard let first = value.first, first.isLetter || first == "_" else { return false }
        return value.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
}

public enum EnvironmentExpansionError: Error, Equatable, CustomStringConvertible, LocalizedMessageError {
    case unterminated(String)
    case badExpression(String)
    case required(String)

    /// Текст для человека: ключ и аргументы, слова выбирает приложение.
    public var message: LocalizedMessage {
        switch self {
        case .unterminated(let text):
            return LocalizedMessage("compose.substitution.unterminated", .text(text))
        case .badExpression(let expression):
            return LocalizedMessage("compose.substitution.bad.expression", .text(expression))
        case .required(let name):
            return LocalizedMessage("compose.substitution.required", .text(name))
        }
    }

    /// Машинная запись для журнала и отладки.
    public var description: String { message.logText }
}

public enum DotEnv {
    /// Reads `KEY=VALUE` lines, ignoring comments and blank lines.
    /// Quotes around a value are stripped; no further escaping rules apply.
    public static func parse(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") {
                line = String(line.dropFirst("export ".count))
            }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = String(line[line.startIndex..<equals]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            } else if value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") {
                value = String(value.dropFirst().dropLast())
            } else if let hash = value.firstIndex(of: "#"), !value.hasPrefix("\"") {
                value = String(value[value.startIndex..<hash]).trimmingCharacters(in: .whitespaces)
            }
            guard !key.isEmpty else { continue }
            result[key] = value
        }
        return result
    }
}
