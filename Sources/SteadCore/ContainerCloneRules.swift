// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Правила клонирования контейнера, не зависящие от UI и Docker.
public enum ContainerCloneRules {
    /// Пользовательская метка с человеческим именем приложения.
    public static let humanNameLabel = "stead.name"

    /// Метки копии: `stead.name` оригинала заменяется на `<имя>-<суффикс>`
    /// по суффиксу имени копии (`nginx-1` → `Web server-1`). Если метки не
    /// было — не добавляется; остальные метки копируются как есть.
    public static func clonedLabels(
        _ labels: [String: String],
        sourceName: String,
        cloneName: String
    ) -> [String: String] {
        var result = labels
        guard let sourceLabel = labels[humanNameLabel], !sourceLabel.isEmpty else {
            return result
        }
        let suffix = cloneSuffix(sourceName: sourceName, cloneName: cloneName)
        result[humanNameLabel] = suffix.isEmpty ? sourceLabel : sourceLabel + suffix
        return result
    }

    private static func cloneSuffix(sourceName: String, cloneName: String) -> String {
        if !sourceName.isEmpty, cloneName.hasPrefix(sourceName) {
            let tail = String(cloneName.dropFirst(sourceName.count))
            if !tail.isEmpty { return tail }
        }
        if let range = cloneName.range(
            of: #"(-[0-9]+|-copy[0-9]*)$"#,
            options: .regularExpression
        ) {
            return String(cloneName[range])
        }
        return ""
    }
}
