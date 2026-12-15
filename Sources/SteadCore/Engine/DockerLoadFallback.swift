// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Аварийный возврат к загрузке образов через `docker load`.
///
/// Рабочий путь — `Store/oci.iso` как read-only virtio-blk: гость сам
/// монтирует ISO и импортирует метаданные через `ctr images import
/// --no-unpack`. Поэтому `docker load` из приложения по умолчанию выключен:
/// он собирает сотни мегабайт архива и грузит их по HTTP. Флаг нужен только
/// как аварийный обход, если ISO-путь сломан (отладка, старый QEMU).
public enum DockerLoadFallback {
    /// Ключ `UserDefaults`: `true` — разрешить `docker load` из приложения.
    /// По умолчанию выключено.
    public static let defaultsKey = "steadDockerLoadFallback"

    /// Включён ли аварийный `docker load`. Нет ключа — выключен.
    public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }
}
