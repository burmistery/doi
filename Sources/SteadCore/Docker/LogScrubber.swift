// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Чистка накопленного журнала запросов к Docker API.
///
/// Зачем: `LogMasking` прячет значения переменных среды в момент записи, но
/// журнал дописывается с конца и никогда не переписывается. Всё, что попало в
/// него до этой правки, лежит в файле открытым текстом (`"Env":["K=secret"]`),
/// тот же файл показывает экран «Логи» — то есть секрет виден и в интерфейсе,
/// и при `apps pull` с телефона. Поэтому накопленное чистится построчно и файл
/// переписывается целиком: это единственный способ убрать уже записанное.
///
/// Правило одно и то же для старых и новых строк — ``LogMasking``, поэтому
/// чистка идемпотентна: повторный прогон по уже очищенному файлу ничего не
/// меняет и файл не трогает.
public enum LogScrubber {
    /// Что получилось из текста журнала.
    public struct Result: Equatable, Sendable {
        public let text: String
        /// Сколько строк пришлось изменить. Ноль — файл чистый.
        public let changedLines: Int

        public var isClean: Bool { changedLines == 0 }
    }

    /// Прячет значения переменных среды в каждой строке журнала.
    ///
    /// `marker` — то, чем заменяется значение (приложение передаёт
    /// `L("log.masked")`): без него чистка и запись дали бы разные слова.
    ///
    /// Построчно, а не по всему тексту сразу: в строке журнала тело запроса уже
    /// сплющено (`⏎` вместо переводов строк), а разбор по строкам не даёт
    /// одной битой строке испортить соседние. Перевод строки в конце файла
    /// сохраняется как был.
    public static func scrub(_ text: String, marker: String) -> Result {
        // Быстрый выход: в чистом журнале ключа нет, разбирать нечего.
        guard text.contains("\"Env\"") else { return Result(text: text, changedLines: 0) }
        var changed = 0
        let lines = text.components(separatedBy: "\n").map { line -> String in
            let masked = LogMasking.maskEnvironment(in: line, marker: marker)
            if masked != line { changed += 1 }
            return masked
        }
        return Result(text: lines.joined(separator: "\n"), changedLines: changed)
    }

    /// Чистит файл журнала на диске. Возвращает число изменённых строк.
    ///
    /// Переписывание атомарное: рядом пишется временный файл, потом он
    /// подменяет журнал (`replaceItem`). Так сбой посреди записи не оставляет
    /// обрезанный журнал — а журнал по этой задаче и есть доказательство.
    ///
    /// Чистый файл не переписывается вовсе: лишняя запись на старте приложения
    /// дёргала бы mtime и мешала отличать «журнал писался» от «журнал открыли».
    @discardableResult
    public static func scrubFile(at url: URL, marker: String) throws -> Int {
        let data = try Data(contentsOf: url)
        guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return 0 }
        let result = scrub(text, marker: marker)
        guard !result.isClean, let cleaned = result.text.data(using: .utf8) else { return 0 }
        try replaceContents(of: url, with: cleaned)
        return result.changedLines
    }

    private static func replaceContents(of url: URL, with data: Data) throws {
        let folder = url.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(".\(url.lastPathComponent).scrub")
        try? FileManager.default.removeItem(at: temporary)
        try data.write(to: temporary, options: .atomic)
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } catch {
            // `replaceItemAt` требует существующей цели и поддержки обмена в
            // файловой системе. Если её нет — атомарная запись поверх: она
            // делает то же самое (временный файл + переименование).
            try? FileManager.default.removeItem(at: temporary)
            try data.write(to: url, options: .atomic)
        }
    }
}
