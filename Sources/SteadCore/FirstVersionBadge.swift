// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Отметка «был на первой версии» (иконка SteadFirst).
/// Правило владельца 19.12: отметка ставится один раз при первом запуске
/// сборки из App Store с мажорной версией 1.x и сохраняется навсегда; после
/// обновления на 2.x она остаётся, а установившие сразу 2.x иконку не
/// получают. Тестовые сборки (sandboxReceipt, отладка без чека) отметку не
/// ставят. Fail closed: если сборка не опознана как App Store или версия не
/// читается — отметка не ставится.
public enum FirstVersionBadge {
    /// Ключ в UserDefaults (локальная копия отметки).
    public static let localDefaultsKey = "stead.firstVersion"
    /// Ключ в iCloud key-value (NSUbiquitousKeyValueStore), чтобы отметка
    /// пережила удаление приложения и перешла на другое устройство Apple ID.
    public static let iCloudKey = "stead.firstVersion"

    /// Мажорная версия из строки `CFBundleShortVersionString` («1.2.3» → 1).
    /// Пустая или нечисловая строка — nil (fail closed).
    public static func majorVersion(_ marketingVersion: String) -> Int? {
        let trimmed = marketingVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == parts.count, let major = numbers.first, major >= 0 else { return nil }
        return major
    }

    /// Сборка из App Store: `appStoreReceiptURL` указывает на файл `receipt`
    /// (у TestFlight/песочницы — `sandboxReceipt`, у сборки из Xcode/xtool
    /// чека нет) и файл реально существует.
    public static func isAppStoreBuild(
        receiptURL: URL?,
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> Bool {
        guard let url = receiptURL,
              url.lastPathComponent == "receipt",
              fileExists(url) else { return false }
        return true
    }

    /// Нужно ли поставить отметку при первом запуске: сборка из App Store,
    /// мажорная версия ровно 1.x, отметки ещё нет.
    public static func shouldMark(
        appStoreBuild: Bool,
        marketingVersion: String,
        alreadyMarked: Bool = false
    ) -> Bool {
        if alreadyMarked { return false }
        guard appStoreBuild, majorVersion(marketingVersion) == 1 else { return false }
        return true
    }
}
