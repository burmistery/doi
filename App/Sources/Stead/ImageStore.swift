// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import SteadCore
import os

private let storeLog = Logger(subsystem: "dev.stead.app", category: "store")

/// Хранилище данных на самом iPhone: `Application Support/Store`.
///
///     Store/oci/       OCI image layout: oci-layout, index.json, blobs/sha256/*
///     Store/volumes/   данные томов каталогами (этап 3)
///     Store/images.json плоский список образов для вкладки «Образы»
///
/// Лежит рядом с каталогом среды (`Application Support/Guest`), но отдельно от
/// него: сброс распакованного гостя (`GuestDisk.resetUnpacked`) не должен
/// трогать скачанные образы, и наоборот.
enum ImageStore {
    static let directoryName = "Store"

    static func root() -> URL? {
        try? workingDirectory()
    }

    static func layout() -> ImageLayout? {
        root().map { ImageLayout(root: $0.appendingPathComponent("oci", isDirectory: true)) }
    }

    static func catalog() -> ImageCatalog? {
        root().map(ImageCatalog.init(storeRoot:))
    }

    /// `Store/oci.iso` — образы для гостя как ro virtio-blk.
    static func imageISO() -> ImageISO? {
        layout().map(ImageISO.init(layout:))
    }

    /// Собирает `Store/oci.iso`, если набор блобов изменился. Ошибка сборки
    /// не валит запуск среды: гость поднимется без диска образов.
    static func prepareImageISO() -> URL? {
        guard let iso = imageISO() else { return nil }
        do {
            return try iso.buildIfNeeded()
        } catch {
            storeLog.error("образы: сборка oci.iso не удалась: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Готовит `Store/oci.iso` для движка и **всегда** возвращает путь к
    /// существующему файлу: если образов нет — пустой ISO-заглушку. Диск `vdc`
    /// тогда есть при любом наборе образов, и топология устройств QEMU
    /// совпадает при снятии и восстановлении снимка.
    static func imageISOForEngine() -> URL? {
        if let real = prepareImageISO() { return real }
        guard let iso = imageISO() else { return nil }
        do {
            return try iso.buildPlaceholder()
        } catch {
            storeLog.error("images: empty oci.iso build failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Хеш текущего набора образов — часть отпечатка снимка.
    static func imageSetStamp() -> String? {
        imageISO()?.currentStamp()
    }

    static func volumesDirectory() -> URL? {
        root()?.appendingPathComponent("volumes", isDirectory: true)
    }

    /// Готовит каталоги и убирает недокачанные хвосты прошлого запуска.
    ///
    /// Чистка `tmp/` при старте обязательна: приложение на телефоне убивают
    /// когда угодно, и недокачанный слой иначе лежит мёртвым грузом до
    /// следующего скачивания. Скачанные блобы и индекс не трогаются.
    @discardableResult
    static func prepare() -> Bool {
        guard let root = root() else { return false }
        do {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("volumes", isDirectory: true),
                withIntermediateDirectories: true
            )
            if let layout = layout() {
                try layout.prepare()
                layout.cleanTemporaryFiles()
            }
            // Из резервной копии iCloud эти мегабайты исключаем: образ
            // восстанавливается скачиванием, а бэкап телефона — нет.
            var directory = root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
            return true
        } catch {
            storeLog.error("хранилище: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Сколько ещё можно записать. `nil` — спросить не удалось, тогда проверку
    /// места пропускаем: отказ на пустом месте хуже, чем поздняя ошибка записи.
    static func availableBytes() -> Int64? {
        guard let root = root(),
              let values = try? root.resourceValues(forKeys: [
                  .volumeAvailableCapacityForImportantUsageKey,
                  .volumeAvailableCapacityKey,
              ]) else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage {
            return important
        }
        return values.volumeAvailableCapacity.map(Int64.init)
    }

    private static func workingDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = base.appendingPathComponent(directoryName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory
    }
}
