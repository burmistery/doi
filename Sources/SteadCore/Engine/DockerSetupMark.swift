// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Отметка на диске «настройка Docker пройдена».
///
/// Зачем файл, если есть `UserDefaults`. Загрузка #118 (14.12): среда была
/// настроена, а при открытии приложения сверху висел баннер «Docker ещё не
/// настроен». Флаг в `UserDefaults` — не гарантия: его могло не быть (запись не
/// доехала до диска при убийстве процесса), а вторая опора — файл снимка
/// состояния — отсутствовала, потому что прошлая съёмка отказала
/// (`engine-not-ready`). Тогда оба подтверждения ложны, и баннер врёт на
/// настроенной среде.
///
/// Отметка — маленький файл рядом с дисками среды, который пишется при каждой
/// готовности демона и состоит из одной версии. Пишется атомарно: файл либо
/// есть целиком, либо его нет — огрызка от убийства посреди записи не бывает.
/// Читается на старте приложения до любых решений о баннере.
public enum DockerSetupMark {
    /// Имя файла в каталоге среды (`GuestImage.guestDirectory()`).
    public static let fileName = "docker-configured"

    /// Версия отметки: формат файла может смениться, и старая версия не должна
    /// читаться как новая.
    public static let version = "1"

    /// Путь отметки в каталоге среды.
    public static func url(in directory: URL) -> URL {
        directory.appendingPathComponent(fileName, isDirectory: false)
    }

    /// Есть ли отметка: файл на месте и его содержимое — известная версия.
    ///
    /// Битая или пустая отметка считается отсутствующей: на вопрос «настройка
    /// пройдена?» нельзя отвечать «да» по файлу, который не читается.
    public static func exists(in directory: URL) -> Bool {
        guard let data = try? Data(contentsOf: url(in: directory)),
              let text = String(data: data, encoding: .utf8) else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines) == version
    }

    /// Ставит отметку. `true` — она на диске; `false` — записать не удалось
    /// (нет каталога, нет места), и тогда остаются другие подтверждения.
    ///
    /// Атомарная запись (`Data.write(options: .atomic)`): файл появляется
    /// целиком, а не пустым на месте будущего содержимого.
    @discardableResult
    public static func write(in directory: URL) -> Bool {
        let data = Data((version + "\n").utf8)
        do {
            try data.write(to: url(in: directory), options: [.atomic])
        } catch {
            return false
        }
        return exists(in: directory)
    }
}
