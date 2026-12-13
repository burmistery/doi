// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import SteadCore

/// Хранилище образов на iPhone: каталог `Store/` в песочнице приложения.
///
/// Скачанные образы лежат здесь, а не в `docker-data.img`: ext4 внутри гостя
/// приложение читать не умеет, а этот каталог — обычные файлы, доступные и без
/// движка. Движок получит образы отдельным этапом (`POST /images/load`).
enum ImageStore {
    /// `Library/Application Support/Store`.
    static func rootDirectory() -> URL? {
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) else { return nil }
        let directory = base.appendingPathComponent("Store", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                return nil
            }
        }
        return directory
    }

    /// Один layout на все образы. static let — один экземпляр с одним замком на
    /// процесс: два `ImageLayout` на тот же каталог разошлись бы по индексу.
    private static let sharedLayout: ImageLayout? = {
        guard let directory = rootDirectory() else { return nil }
        let layout = ImageLayout(directory: directory.appendingPathComponent("oci", isDirectory: true))
        try? layout.prepare()
        return layout
    }()

    static func layout() -> ImageLayout? { sharedLayout }

    /// Клиент реестра: сеть — `URLSession`, хранилище — тот же layout.
    static func registryClient() -> RegistryClient? {
        guard let layout = sharedLayout else { return nil }
        return RegistryClient(transport: URLSessionRegistryTransport(), layout: layout)
    }

    /// Свободное место на устройстве (важное для системы значение).
    static func freeSpaceBytes() -> Int64? {
        guard let directory = rootDirectory(),
              let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let capacity = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return capacity
    }

    /// Подчищает недокачанные `.part`-файлы после убийства процесса.
    static func cleanupTemporaryFiles() {
        sharedLayout?.cleanupTemporaryFiles()
    }
}
