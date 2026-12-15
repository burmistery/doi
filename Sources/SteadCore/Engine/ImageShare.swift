// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Общий каталог образов (`Store/oci`) в гостя через 9p (`-virtfs`).
///
/// QEMU запрещает `savevm`/`migrate`, пока в машине есть `fsdev/virtfs`.
/// Поэтому шару по умолчанию не подключаем: золотой и временные снимки, а
/// также разморозка работают только без неё. Флаг нужен, чтобы включить шару
/// осознанно (опыт, отладка) — тогда снимки недоступны, и это говорится
/// человеку, а не сырым ответом QEMU.
public enum ImageShare {
    /// Ключ `UserDefaults`: `true` — подключать `-virtfs` с `Store/oci`.
    /// По умолчанию выключено.
    public static let defaultsKey = "steadShareOCI"

    /// Включена ли шара в настройках. Нет ключа — выключена.
    public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }

    /// Превращает отказ движка в причину. Отказ `engine-refused` из-за VirtFS
    /// при включённой шаре становится отдельной причиной: человеку показывается
    /// понятный текст, а не ответ QEMU с `mount_tag` и путями.
    public static func snapshotFailure(
        token: String,
        detail: String?,
        shareEnabled: Bool
    ) -> SnapshotSaveFailure {
        let failure = SnapshotSaveFailure(token: token)
        guard shareEnabled, failure == .engineRefused,
              let detail, detail.range(of: "VirtFS", options: .caseInsensitive) != nil
        else {
            return failure
        }
        return .sharedDirectory
    }
}
