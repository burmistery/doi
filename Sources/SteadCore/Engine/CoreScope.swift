// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Граница минимального ядра (карточка t_88a51acf).
///
/// В активной логике приложения остаётся только:
/// 1. запуск QEMU + Alpine + Docker по требованию (один запуск на процесс);
/// 2. создание золотого образа чистого состояния при первом запуске;
/// 3. восстановление на золотой образ (ручное и автоматическое) и остановка.
///
/// Остальные части не удалены: они остаются в проекте за флагами ниже и в
/// прежних файлах/вьюхах (`LegacyTabRootView`, `ContainersView`, `ImagesView`,
/// `VolumesView`, `SettingsView`, вьюхи импорта и реестра). Чтобы вернуть
/// возможность по шагам, достаточно переключить соответствующий флаг и
/// вернуть нужный экран в `CoreRootView` / `LegacyTabRootView`.
///
/// Карта:
/// - `imagesAndContainersEnabled`: импорт/скачивание/удаление образов,
///   offline-fill/LayerFill, каталог и сервисы, контейнеры, кэши UI,
///   подготовка `oci.iso` и очередь импорта при старте движка.
/// - `temporarySnapshotsEnabled`: временные снимки (`temp-*`), фоновое
///   сохранение состояния (`snapshot.save`), восстановление не-золотого
///   снимка, кнопка «сбросить временные снимки» (в ядре она означает возврат
///   к существующему золотому без временных).
/// - `goldenRecreationEnabled`: кнопка «сбросить всё и создать новый золотой»
///   (в ядре золотой не пересоздаётся и не перезаписывается).
public enum CoreScope {
    public static let imagesAndContainersEnabled = false
    public static let temporarySnapshotsEnabled = false
    public static let goldenRecreationEnabled = false

    /// Можно ли восстанавливаться из снимка этого вида.
    public static func allowsRestore(kind: SnapshotKind) -> Bool {
        temporarySnapshotsEnabled || kind == .golden
    }

    /// Штамп гостя: в ядре без `images:` — золотой не зависит от набора образов.
    public static func guestStamp(guest: String, images: String?) -> String {
        guard imagesAndContainersEnabled,
              let images, !images.isEmpty else { return guest }
        return "\(guest)|images:\(images)"
    }
}
