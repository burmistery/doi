// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Считает прогресс скачивания образа из потока Docker.
///
/// `POST /images/create` отвечает NDJSON-строками вида
/// `{"status":"Downloading","progressDetail":{"current":1024,"total":4096},"id":"layer"}`.
/// Складываем `current` и `total` по слоям: сумма даёт «сколько всего скачано»
/// и «сколько всего качать», а не прогресс одного слоя.
final class PullProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var current: [String: Double] = [:]
    private var total: [String: Double] = [:]

    /// Доля от 0 до 1, если размеры слоёв уже известны.
    var fraction: Double? {
        lock.lock()
        defer { lock.unlock() }
        let downloaded = current.values.reduce(0, +)
        let expected = total.values.reduce(0, +)
        guard expected > 0 else { return nil }
        return min(downloaded / expected, 0.99)
    }

    func consume(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer = buffer[buffer.index(after: newline)...]
            handle(line: Data(line))
        }
    }

    private func handle(line: Data) {
        guard !line.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let detail = object["progressDetail"] as? [String: Any] else { return }
        let key = (object["id"] as? String) ?? "all"
        if let value = detail["current"] as? Double { current[key] = value }
        if let value = detail["total"] as? Double, value > 0 { total[key] = value }
    }
}
