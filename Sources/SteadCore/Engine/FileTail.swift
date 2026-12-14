// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Хвост файла, не поднимая его целиком в память.
///
/// Журналы QEMU и консоли гостя растут на диске и могут быть больше окна:
/// `String(contentsOf:)` читает весь файл и на телефоне даёт пик памяти ровно
/// в тот момент, когда подъём и без того близок к jetsam. Поэтому читаем
/// последнее окно, отбрасываем обрезанную первую строку и берём нужное число
/// последних строк.
public enum FileTail {
    /// Сколько байт обычно достаточно на 100–200 строк журнала.
    public static let defaultWindow: UInt64 = 128 * 1024

    public static func lines(
        of url: URL,
        lines: Int,
        window: UInt64 = defaultWindow
    ) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return [] }
        let window = max(window, 1)
        let start = size > window ? size - window : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd(),
              let text = String(data: data, encoding: .utf8) else { return [] }
        var result = text
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\u{0}", with: "")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        if start > 0 && !result.isEmpty {
            result.removeFirst()
        }
        if lines > 0 && result.count > lines {
            result = Array(result.suffix(lines))
        }
        return result
    }

    /// Размер файла в байтах. `nil` — файла нет или размер не прочитался.
    public static func size(of url: URL) -> UInt64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize, size >= 0 else { return nil }
        return UInt64(size)
    }

    /// Ограничивает файл хвостом `keepBytes`, если он больше `limitBytes`.
    /// Возвращает новый размер, если файл переписан; `nil` — трогать не нужно.
    @discardableResult
    public static func trim(
        _ url: URL,
        limitBytes: UInt64,
        keepBytes: UInt64 = defaultWindow
    ) -> UInt64? {
        guard let size = size(of: url), size > limitBytes else { return nil }
        let keep = min(max(keepBytes, 1), size)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        try? handle.seek(toOffset: size - keep)
        guard var data = try? handle.readToEnd() else { return nil }
        if keep < size, let text = String(data: data, encoding: .utf8),
           let newline = text.firstIndex(of: "\n") {
            data = Data(text[text.index(after: newline)...].utf8)
        }
        guard let writer = try? FileHandle(forWritingTo: url) else { return nil }
        defer { try? writer.close() }
        try? writer.truncate(atOffset: 0)
        try? writer.write(contentsOf: data)
        return UInt64(data.count)
    }
}
