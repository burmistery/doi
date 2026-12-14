// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что нужно приложению из `GET /images/{name}/json` (`docker image inspect`).
public enum ImageInspect {
    /// Пути, объявленные в образе как `VOLUME`.
    ///
    /// Ответ приходит объектом (один образ), но старые сборки и обёртки отдают
    /// массив — разбираем оба вида, а не падаем на первом. Ключи `Config.Volumes`
    /// — пути внутри контейнера; значения (пустой объект или `null`) не нужны.
    public static func volumes(from data: Data) -> [String] {
        guard let parsed = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let object: [String: Any]?
        if let single = parsed as? [String: Any] {
            object = single
        } else if let list = parsed as? [[String: Any]] {
            object = list.first
        } else {
            object = nil
        }
        guard let object,
              let config = object["Config"] as? [String: Any],
              let volumes = config["Volumes"] as? [String: Any]
        else { return [] }
        return volumes.keys.sorted()
    }
}
