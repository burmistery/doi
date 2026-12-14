// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Том docker: именованное хранилище, которое переживает удаление контейнера.
public struct VolumeSummary: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var driver: String?
    public var mountpoint: String?
    public var createdAt: String?
    public var labels: [String: String]?
    /// Занятое место. Приходит только в ответе `GET /system/df` (`UsageData`):
    /// обычный список `/volumes` размеров не сообщает, и придумывать его нельзя.
    public var sizeBytes: Int64?

    public var id: String { name }

    public init(
        name: String,
        driver: String? = nil,
        mountpoint: String? = nil,
        createdAt: String? = nil,
        labels: [String: String]? = nil,
        sizeBytes: Int64? = nil
    ) {
        self.name = name
        self.driver = driver
        self.mountpoint = mountpoint
        self.createdAt = createdAt
        self.labels = labels
        self.sizeBytes = sizeBytes
    }

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case driver = "Driver"
        case mountpoint = "Mountpoint"
        case createdAt = "CreatedAt"
        case labels = "Labels"
        case usageData = "UsageData"
    }

    private struct UsageData: Codable {
        var size: Int64?

        enum CodingKeys: String, CodingKey {
            case size = "Size"
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        driver = try container.decodeIfPresent(String.self, forKey: .driver)
        mountpoint = try container.decodeIfPresent(String.self, forKey: .mountpoint)
        createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt)
        labels = try container.decodeIfPresent([String: String].self, forKey: .labels)
        sizeBytes = try container.decodeIfPresent(UsageData.self, forKey: .usageData)?.size
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(driver, forKey: .driver)
        try container.encodeIfPresent(mountpoint, forKey: .mountpoint)
        try container.encodeIfPresent(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(labels, forKey: .labels)
        try container.encodeIfPresent(sizeBytes, forKey: .usageData)
    }
}

/// Ответ `GET /volumes`.
public struct VolumeListResponse: Codable, Equatable, Sendable {
    public var volumes: [VolumeSummary]

    public init(volumes: [VolumeSummary]) {
        self.volumes = volumes
    }

    enum CodingKeys: String, CodingKey {
        case volumes = "Volumes"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        volumes = try container.decodeIfPresent([VolumeSummary].self, forKey: .volumes) ?? []
    }
}

/// Метки, которыми приложение объясняет происхождение папки с данными.
///
/// Без метки отличить «создал человек» от «создал образ» нечем: docker отдаёт
/// одинаковую запись, а `VOLUME` в образе рождает том с именем-хешем, который
/// человек никогда не создавал (`t_68dbd0bf`). Поэтому происхождение пишется в
/// метки при создании и читается потом — а не угадывается по имени.
public enum VolumeLabels {
    public static let origin = "stead.origin"
    public static let originUser = "user"
    public static let originAutomatic = "auto"
    /// Чей это том: id сервиса. По нему том находится снова при пересоздании
    /// контейнера — иначе каждый запуск плодил бы новую папку.
    public static let service = "stead.service"
    /// Имя контейнера на момент создания: подпись «создан автоматически для …»
    /// для случая, когда контейнера сейчас нет.
    public static let container = "stead.container"
    /// Куда том смонтирован: путь внутри контейнера.
    public static let mount = "stead.mount"
}
