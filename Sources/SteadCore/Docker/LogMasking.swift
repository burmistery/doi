// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Прячет значения переменных среды в теле запроса и ответа Docker API.
///
/// Зачем: `POST /containers/create` несёт `Env` целиком, а через переменные
/// среды передают пароли и токены. Журнал запросов (`docker-api.log`, syslog)
/// читают при разборе проблем — имена переменных там полезны, значения нет.
/// Поэтому в записанном теле остаётся `"Env":["STEAD_PROBE=<скрыто>"]`.
public enum LogMasking {
    /// Заменяет значение каждой переменной среды на `marker`.
    ///
    /// `marker` передаёт тот, кто знает язык: приложение — `L("log.masked")`
    /// (на экране «Логи» это видимая человеку подпись), тест — свой образец.
    /// По умолчанию маркера нет намеренно: слово на русском в ядре означало бы
    /// «выбрано за приложение».
    ///
    /// Трогает только массивы под ключом `"Env"`: остальное тело (имя образа,
    /// порты, команда) остаётся как было, иначе журнал перестал бы отвечать на
    /// вопрос «что приложение попросило у демона».
    public static func maskEnvironment(in text: String, marker: String) -> String {
        var result = ""
        var rest = Substring(text)
        while let key = rest.range(of: "\"Env\"") {
            result += rest[rest.startIndex..<key.upperBound]
            rest = rest[key.upperBound...]
            guard let open = rest.firstIndex(of: "[") else { break }
            result += rest[rest.startIndex...open]
            rest = rest[rest.index(after: open)...]
            // Тело в журнале обрезано по длине: незакрытый массив тоже прячем,
            // иначе в файле остаётся половина секрета.
            guard let close = closingBracket(in: rest) else {
                result += maskElements(String(rest), marker: marker)
                return result
            }
            result += maskElements(String(rest[rest.startIndex..<close]), marker: marker)
            result += "]"
            rest = rest[rest.index(after: close)...]
        }
        result += rest
        return result
    }

    /// Индекс закрывающей скобки массива: кавычки внутри строк не считаются.
    private static func closingBracket(in text: Substring) -> Substring.Index? {
        var inString = false
        var escaped = false
        for index in text.indices {
            let character = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else if character == "\"" {
                inString = true
            } else if character == "]" {
                return index
            }
        }
        return nil
    }

    /// Содержимое массива: у каждого строкового литерала значение после первого
    /// `=` заменяется на `marker`.
    private static func maskElements(_ inside: String, marker: String) -> String {
        var result = ""
        var element = ""
        var inString = false
        var escaped = false
        for character in inside {
            if inString {
                if escaped {
                    escaped = false
                    element.append(character)
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                    result += "\"" + masked(element, marker: marker) + "\""
                    element = ""
                } else {
                    element.append(character)
                }
            } else if character == "\"" {
                inString = true
                element = ""
            } else {
                result.append(character)
            }
        }
        // Обрезанный хвост (тело в журнале ограничено по длине) закрываем сами:
        // иначе видно половину секрета.
        if inString {
            result += "\"" + masked(element, marker: marker)
        }
        return result
    }

    private static func masked(_ element: String, marker: String) -> String {
        guard let equals = element.firstIndex(of: "=") else { return element }
        return element[...equals] + marker
    }
}
