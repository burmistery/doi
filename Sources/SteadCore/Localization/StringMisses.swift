// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Промахи каталога: ключи, для которых нет перевода на запрошенный язык.
///
/// Нужны как след отсутствующего перевода. Раньше на месте перевода молча
/// вставал русский текст — владелец видел «часть текста на русском, хотя выбран
/// английский» и не мог сказать, откуда это. Теперь промах виден трижды:
///
/// - на экране — плейсхолдером `[ключ]` вместо русского;
/// - в журнале (DEBUG) — строкой `строки: нет перевода …`;
/// - в страж-тесте — из этого списка.
///
/// Хранилище потокобезопасное: строку просит и главный актор (вьюхи), и
/// фоновые слои (журнал запусков, загрузка образа).
public final class StringMisses: @unchecked Sendable {
    public static let shared = StringMisses()

    private let lock = NSLock()
    private var byLanguage: [String: Set<String>] = [:]

    public init() {}

    /// Записать промах. Повторный промах того же ключа ничего не меняет.
    public func record(_ key: String, language: String) {
        lock.lock()
        let isNew = byLanguage[language, default: []].insert(key).inserted
        lock.unlock()
        #if DEBUG
        if isNew {
            // `print`, а не `os.Logger`: ядро собирается и под Linux, где `os`
            // нет, а увидеть промах нужно в обоих местах.
            print("строки: нет перевода «\(key)» на «\(language)» — на экране плейсхолдер")
        }
        #endif
    }

    /// Ключи без перевода на язык, по алфавиту.
    public func keys(for language: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return byLanguage[language, default: []].sorted()
    }

    /// Все промахи одной строкой на язык: `en: a, b` — для сообщения теста.
    public var summary: [String] {
        lock.lock(); defer { lock.unlock() }
        return byLanguage
            .filter { !$0.value.isEmpty }
            .sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value.sorted().joined(separator: ", "))" }
    }

    /// Забыть записанное: нужен тестам, чтобы промах одного не влиял на другой.
    public func reset() {
        lock.lock(); defer { lock.unlock() }
        byLanguage.removeAll()
    }
}
