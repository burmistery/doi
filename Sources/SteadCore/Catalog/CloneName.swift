// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Имя для копии контейнера: `<имя>-<id источника>-copy`.
///
/// Из имени видно, **из какого** контейнера сделана копия: хвост —
/// последний сегмент `CatalogService.id` источника (`custom-a3f1abcd` →
/// `a3f1`). Первые четыре символа целого id не годятся: у всех
/// пользовательских сервисов общий префикс `custom-`.
///
/// Если первые четыре символа уже заняты другим именем, токен продлевается до
/// пяти, шести, семи и восьми символов — так второй клон того же сервиса
/// остаётся узнаваемым (`nginx-a3f1a-copy`). Число `-2` — только резерв, когда
/// занят весь токен, и тогда оно идёт после `-copy`: `nginx-a3f1abcd-copy-2`,
/// никогда `nginx-2`.
///
/// Правила чистые: ни SwiftUI, ни состояния — только строки. Поэтому генератор
/// целиком проверяется тестами.
public enum CloneName {
    /// Допустимые в docker символы для токена: токен — часть имени контейнера.
    private static let tokenCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789")
    /// Первые символы имени по правилам docker: с них не может начинаться `-`.
    private static let leadingCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789")

    /// Токен имени из id источника: последний сегмент после `-`.
    ///
    /// `idToken("custom-a3f1abcd") == "a3f1abcd"`. Весь id не годится: префикс
    /// `custom-` общий у всех пользовательских сервисов.
    public static func idToken(_ sourceID: String) -> String {
        let cleaned = sourceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let segment = cleaned.split(separator: "-").last.map(String.init) ?? cleaned
        let token = segment.filter { tokenCharacters.contains($0) }
        // id без пригодных символов — крайний случай: имя всё равно должно
        // оставаться читаемым и проходить проверку docker.
        return token.isEmpty ? "clone" : token
    }

    /// Имя клона: свободный вариант `<корень>-<токен id источника>-copy`.
    ///
    /// `root` — имя контейнера клонируемого сервиса, `sourceID` — его
    /// `CatalogService.id`, `taken` — имена сервисов и чужих контейнеров.
    public static func propose(root: String, sourceID: String, taken: Set<String>) -> String {
        let base = rootWithoutCloneSuffix(root, sourceID: sourceID)
        let token = idToken(sourceID)
        let first = min(4, token.count)
        let last = min(8, token.count)

        var length = first
        while length <= last {
            let candidate = composed(root: base, token: String(token.prefix(length)))
            // Своё имя не считаем занятым — это забота вызывающего.
            if !taken.contains(candidate) { return candidate }
            length += 1
        }

        // Резерв: весь токен занят — нумеруем после `-copy`, а не вместо него.
        let full = String(token.prefix(last))
        var index = 2
        while true {
            let candidate = fitted(root: base, tail: "-\(full)-copy-\(index)")
            if !taken.contains(candidate) { return candidate }
            index += 1
        }
    }

    /// Корень имени без хвоста прошлого клона: `nginx-a3f1-copy` → `nginx`.
    ///
    /// Клон клона не накапливает `-copy` и не тянет за собой чужой токен:
    /// снимаем `-copy`, числовой резерв после него и токен перед ним, если он —
    /// префикс id самого источника (значит, это наш же токен от прошлого клона).
    public static func rootWithoutCloneSuffix(_ root: String, sourceID: String) -> String {
        let token = idToken(sourceID)
        var base = ContainerName.sanitized(root)

        var changed = true
        while changed {
            changed = false
            if let cut = withoutNumericSuffix(base) {
                base = cut
                changed = true
                continue
            }
            guard base.hasSuffix("-copy") else { break }
            let stripped = String(base.dropLast("-copy".count))
            guard !stripped.isEmpty, stripped != base else { break }
            base = stripped
            changed = true
            if let dash = base.lastIndex(of: "-") {
                let segment = String(base[base.index(after: dash)...])
                if !segment.isEmpty, token.hasPrefix(segment) {
                    let cut = String(base[..<dash])
                    if !cut.isEmpty { base = cut }
                }
            }
        }

        // Имя контейнера обязано начинаться с буквы или цифры: `-`, `_` и `.`
        // допустимы только внутри.
        base = String(base.drop(while: { !leadingCharacters.contains($0) }))
        while base.hasSuffix("-") || base.hasSuffix("_") || base.hasSuffix(".") {
            base.removeLast()
        }
        return base.isEmpty ? "container" : base
    }

    /// Имя с хвостом `-<токен>-copy` под лимитом docker.
    ///
    /// Хвост неприкосновенен. Длинный корень режется в середине: голова
    /// (`2/3` бюджета) сохраняет узнаваемое начало, хвост корня — узнаваемый
    /// id из `resolvedName` (`nginx-8e11dc`). Результат всегда проходит
    /// `ServiceDraft.isValidName`.
    private static func composed(root: String, token: String) -> String {
        fitted(root: root, tail: "-\(token)-copy")
    }

    private static func fitted(root: String, tail: String) -> String {
        let budget = ContainerName.maxLength - tail.count
        guard budget > 0 else { return "c" + tail }
        if root.count <= budget { return root + tail }

        let headBudget = max(1, budget * 2 / 3)
        let restBudget = budget - headBudget - 1
        guard restBudget >= 1 else {
            return String(trimmed(root.prefix(budget))) + tail
        }
        let head = trimmed(root.prefix(headBudget))
        let rest = trimmed(root.suffix(restBudget), leading: true)

        var result = head.isEmpty ? "c" : head
        if !rest.isEmpty { result += "-" + rest }
        return result + tail
    }

    /// Числовой хвост старой нумерации (`nginx-2`) — минус сам хвост.
    private static func withoutNumericSuffix(_ name: String) -> String? {
        guard let dash = name.lastIndex(of: "-") else { return nil }
        let tail = name[name.index(after: dash)...]
        guard !tail.isEmpty, tail.count <= 2, tail.allSatisfy(\.isNumber) else { return nil }
        let cut = String(name[..<dash])
        return cut.isEmpty ? nil : cut
    }

    private static func trimmed(_ text: Substring, leading: Bool = false) -> String {
        var parts = Array(text)
        if leading {
            while let first = parts.first, first == "-" || first == "_" || first == "." {
                parts.removeFirst()
            }
        }
        while let last = parts.last, last == "-" || last == "_" || last == "." {
            parts.removeLast()
        }
        return String(parts)
    }
}
