// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// A small YAML reader that covers what compose and the catalog actually use:
///
/// - block mappings and sequences, any consistent indentation
/// - flow sequences `[a, b]` and flow mappings `{a: 1, b: "x"}`
/// - single and double quoted scalars, comments
/// - anchors `&name`, aliases `*name` and merge keys `<<`
///
/// Deliberately missing: multi-line block scalars (`|`, `>`), explicit tags,
/// multi-document streams. Those are absent from the files the app loads; if one
/// shows up, parsing fails loudly instead of guessing.
public enum MiniYAML {
    public static func parse(_ text: String) throws -> YAMLValue {
        var parser = Parser(text: text)
        return try parser.parseDocument()
    }
}

public enum MiniYAMLError: Error, Equatable, CustomStringConvertible, LocalizedMessageError {
    case tabIndentation(line: Int)
    case badIndentation(line: Int)
    case syntax(line: Int, text: String)
    case unresolvedAlias(String)
    case unbalancedFlow(String)

    /// Текст для человека: ключ и аргументы, слова выбирает приложение.
    public var message: LocalizedMessage {
        switch self {
        case .tabIndentation(let line):
            return LocalizedMessage("yaml.error.tab.indentation", .number(line))
        case .badIndentation(let line):
            return LocalizedMessage("yaml.error.bad.indentation", .number(line))
        case .syntax(let line, let text):
            return LocalizedMessage("yaml.error.syntax", .number(line), .text(text))
        case .unresolvedAlias(let name):
            return LocalizedMessage("yaml.error.unknown.alias", .text(name))
        case .unbalancedFlow(let text):
            return LocalizedMessage("yaml.error.unbalanced", .text(text))
        }
    }

    /// Машинная запись для журнала и отладки.
    public var description: String { message.logText }
}

private struct YAMLLine {
    var indent: Int
    var text: String
    var number: Int
}

private struct Parser {
    private var lines: [YAMLLine] = []
    private var index = 0
    private var anchors: [String: YAMLValue] = [:]

    init(text: String) {
        lines = Self.scan(text)
    }

    mutating func parseDocument() throws -> YAMLValue {
        guard !lines.isEmpty else { return .null }
        guard lines[0].indent == 0 else { throw MiniYAMLError.badIndentation(line: lines[0].number) }
        return try parseBlock(indent: 0)
    }

    // MARK: - Blocks

    private mutating func parseBlock(indent: Int) throws -> YAMLValue {
        guard index < lines.count else { return .null }
        let line = lines[index]
        if Self.isSequenceLine(line.text) {
            return try parseSequence(indent: indent)
        }
        return try parseMapping(indent: indent)
    }

    private mutating func parseMapping(indent: Int) throws -> YAMLValue {
        var result: [String: YAMLValue] = [:]
        while index < lines.count {
            let line = lines[index]
            if line.indent < indent { break }
            if line.indent > indent { throw MiniYAMLError.badIndentation(line: line.number) }
            if Self.isSequenceLine(line.text) { break }

            guard let (key, rest) = Self.splitKey(line.text) else {
                throw MiniYAMLError.syntax(line: line.number, text: line.text)
            }
            index += 1

            var value: YAMLValue
            var anchorName: String?
            var remainder = rest

            if let anchor = Self.anchorPrefix(remainder) {
                anchorName = anchor
                remainder = String(remainder.dropFirst(anchor.count + 1)).trimmingCharacters(in: .whitespaces)
            }

            if remainder.isEmpty {
                if index < lines.count, lines[index].indent > indent {
                    value = try parseBlock(indent: lines[index].indent)
                } else if index < lines.count, lines[index].indent == indent, Self.isSequenceLine(lines[index].text) {
                    value = try parseSequence(indent: indent)
                } else {
                    value = .null
                }
            } else {
                value = try parseInline(remainder)
            }

            if let anchorName {
                anchors[anchorName] = value
            }
            if key == "<<" {
                Self.merge(value, into: &result)
            } else {
                result[key] = value
            }
        }
        return .object(result)
    }

    private mutating func parseSequence(indent: Int) throws -> YAMLValue {
        var items: [YAMLValue] = []
        while index < lines.count, lines[index].indent == indent, Self.isSequenceLine(lines[index].text) {
            let line = lines[index]
            var rest = String(line.text.dropFirst(1))
            if rest.hasPrefix(" ") { rest = String(rest.dropFirst()) }
            rest = rest.trimmingCharacters(in: .whitespaces)
            index += 1

            if rest.isEmpty {
                if index < lines.count, lines[index].indent > indent {
                    items.append(try parseBlock(indent: lines[index].indent))
                } else {
                    items.append(.null)
                }
                continue
            }

            if let (key, rawValue) = Self.splitKey(rest) {
                var map: [String: YAMLValue] = [:]
                var value: YAMLValue
                if rawValue.isEmpty {
                    if index < lines.count, lines[index].indent > indent {
                        value = try parseBlock(indent: lines[index].indent)
                    } else {
                        value = .null
                    }
                } else {
                    value = try parseInline(rawValue)
                }
                map[key] = value
                if index < lines.count, lines[index].indent > indent, !Self.isSequenceLine(lines[index].text) {
                    let nested = try parseMapping(indent: lines[index].indent)
                    if case .object(let more) = nested {
                        for (key, value) in more { map[key] = value }
                    }
                }
                items.append(.object(map))
                continue
            }

            items.append(try parseInline(rest))
        }
        return .array(items)
    }

    // MARK: - Inline values

    private mutating func parseInline(_ raw: String) throws -> YAMLValue {
        let text = raw.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return .null }

        if let anchor = Self.anchorPrefix(text) {
            let rest = String(text.dropFirst(anchor.count + 1)).trimmingCharacters(in: .whitespaces)
            let node = rest.isEmpty ? YAMLValue.null : try parseInline(rest)
            anchors[anchor] = node
            return node
        }

        if text.hasPrefix("*") {
            let name = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
            guard let node = anchors[name] else { throw MiniYAMLError.unresolvedAlias(name) }
            return node
        }

        if text.hasPrefix("[") {
            guard text.hasSuffix("]") else { throw MiniYAMLError.unbalancedFlow(text) }
            let inner = String(text.dropFirst().dropLast())
            let parts = try Self.splitFlow(inner)
            return .array(try parts.map { try parseInline($0) })
        }

        if text.hasPrefix("{") {
            guard text.hasSuffix("}") else { throw MiniYAMLError.unbalancedFlow(text) }
            let inner = String(text.dropFirst().dropLast())
            var map: [String: YAMLValue] = [:]
            for part in try Self.splitFlow(inner) {
                guard let (key, value) = Self.splitKey(part) else {
                    throw MiniYAMLError.syntax(line: 0, text: part)
                }
                map[Self.unquote(key)] = try parseInline(value)
            }
            return .object(map)
        }

        if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2 {
            return .string(Self.unescapeDouble(String(text.dropFirst().dropLast())))
        }
        if text.hasPrefix("'"), text.hasSuffix("'"), text.count >= 2 {
            return .string(String(text.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'"))
        }
        return Self.inferScalar(text)
    }

    private static func inferScalar(_ text: String) -> YAMLValue {
        switch text {
        case "null", "~", "Null", "NULL": return .null
        case "true", "True", "TRUE", "yes", "on": return .bool(true)
        case "false", "False", "FALSE", "no", "off": return .bool(false)
        default: break
        }
        if let int = Int(text) { return .int(int) }
        if let double = Double(text), text.contains(".") { return .double(double) }
        return .string(text)
    }

    // MARK: - Scanning

    private static func scan(_ text: String) -> [YAMLLine] {
        var result: [YAMLLine] = []
        var number = 0
        for rawLine in text.components(separatedBy: "\n") {
            number += 1
            let line = rawLine.replacingOccurrences(of: "\r", with: "")
            var indent = 0
            var cursor = line.startIndex
            while cursor < line.endIndex, line[cursor] == " " {
                indent += 1
                cursor = line.index(after: cursor)
            }
            if cursor < line.endIndex, line[cursor] == "\t" { continue }
            let content = stripComment(String(line[cursor...])).trimmingCharacters(in: .whitespaces)
            if content.isEmpty { continue }
            result.append(YAMLLine(indent: indent, text: content, number: number))
        }
        return result
    }

    private static func stripComment(_ text: String) -> String {
        var inSingle = false
        var inDouble = false
        var result = ""
        var previous: Character = " "
        for character in text {
            if character == "'", !inDouble { inSingle.toggle() }
            if character == "\"", !inSingle { inDouble.toggle() }
            if character == "#", !inSingle, !inDouble, previous == " " {
                return result
            }
            result.append(character)
            previous = character
        }
        return result
    }

    private static func isSequenceLine(_ text: String) -> Bool {
        text == "-" || text.hasPrefix("- ")
    }

    /// Splits `key: value` at the first colon outside quotes and flow brackets.
    static func splitKey(_ text: String) -> (String, String)? {
        var inSingle = false
        var inDouble = false
        var depth = 0
        for index in text.indices {
            let character = text[index]
            if character == "'", !inDouble { inSingle.toggle() }
            if character == "\"", !inSingle { inDouble.toggle() }
            if inSingle || inDouble { continue }
            if character == "[" || character == "{" { depth += 1 }
            if character == "]" || character == "}" { depth -= 1 }
            if character == ":", depth == 0 {
                let after = text.index(after: index)
                if after == text.endIndex || text[after] == " " {
                    let key = String(text[text.startIndex..<index]).trimmingCharacters(in: .whitespaces)
                    let value = String(text[after...]).trimmingCharacters(in: .whitespaces)
                    guard !key.isEmpty else { return nil }
                    return (unquote(key), value)
                }
            }
        }
        return nil
    }

    private static func splitFlow(_ text: String) throws -> [String] {
        var parts: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var depth = 0
        for character in text {
            if character == "'", !inDouble { inSingle.toggle() }
            if character == "\"", !inSingle { inDouble.toggle() }
            if !inSingle, !inDouble {
                if character == "[" || character == "{" { depth += 1 }
                if character == "]" || character == "}" { depth -= 1 }
                if character == ",", depth == 0 {
                    parts.append(current)
                    current = ""
                    continue
                }
            }
            current.append(character)
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            parts.append(current)
        }
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func anchorPrefix(_ text: String) -> String? {
        guard text.hasPrefix("&"), text.count > 1 else { return nil }
        var name = ""
        for character in text.dropFirst() {
            if character == " " { break }
            name.append(character)
        }
        return name.isEmpty ? nil : name
    }

    static func unquote(_ text: String) -> String {
        if text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") {
            return unescapeDouble(String(text.dropFirst().dropLast()))
        }
        if text.count >= 2, text.hasPrefix("'"), text.hasSuffix("'") {
            return String(text.dropFirst().dropLast())
        }
        return text
    }

    private static func unescapeDouble(_ text: String) -> String {
        var result = ""
        var escaping = false
        for character in text {
            if escaping {
                switch character {
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                default: result.append(character)
                }
                escaping = false
                continue
            }
            if character == "\\" { escaping = true; continue }
            result.append(character)
        }
        return result
    }

    static func merge(_ node: YAMLValue, into map: inout [String: YAMLValue]) {
        let sources: [YAMLValue]
        switch node {
        case .object: sources = [node]
        case .array(let items): sources = items
        default: sources = []
        }
        for source in sources {
            guard case .object(let base) = source else { continue }
            for (key, value) in base where map[key] == nil {
                map[key] = value
            }
        }
    }
}

extension YAMLValue {
    /// Applies variable substitution to every scalar value, leaving keys alone.
    public func substituting(_ substitutor: EnvironmentSubstitutor) throws -> YAMLValue {
        switch self {
        case .string(let value):
            return .string(try substitutor.expand(value))
        case .array(let items):
            return .array(try items.map { try $0.substituting(substitutor) })
        case .object(let map):
            var result: [String: YAMLValue] = [:]
            for (key, value) in map {
                result[key] = try value.substituting(substitutor)
            }
            return .object(result)
        default:
            return self
        }
    }
}
