// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Текст журнала для системного листа «Поделиться» и буфера обмена.
///
/// Отправляется одной строкой через штатный share sheet: получатель (LocalSend,
/// Telegram, почта) видит, откуда лог, с первой строки. Текст не обрезается —
/// ни многоточий, ни лимита строк: журнал уходит целиком.
public enum LogShareText {
    /// Шапка первой строкой и весь журнал через пустую строку.
    ///
    /// - Parameters:
    ///   - log: полный текст журнала (буфер, который показывает экран).
    ///   - build: сведения о сборке; пустые поля опускаются.
    ///   - model: модель устройства, например `iPhone15,2`.
    ///   - system: версия iOS, например `26.1`.
    public static func compose(
        log: String,
        build: BuildInfo,
        model: String,
        system: String
    ) -> String {
        let header = header(build: build, model: model, system: system)
        guard !log.isEmpty else { return header }
        return header + "\n\n" + log
    }

    /// Первая строка: `Stead 0.5 (214) @ abc1234 · iPhone15,2 · iOS 26.1`.
    public static func header(
        build: BuildInfo,
        model: String,
        system: String
    ) -> String {
        var parts: [String] = []
        if build.isKnown {
            parts.append(build.banner)
        } else {
            let sha = build.sha.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append(sha.isEmpty ? "Stead" : "Stead @ \(sha)")
        }
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isEmpty { parts.append(model) }
        let system = system.trimmingCharacters(in: .whitespacesAndNewlines)
        if !system.isEmpty { parts.append("iOS \(system)") }
        return parts.joined(separator: " · ")
    }
}
