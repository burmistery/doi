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

    public var id: String { name }

    public init(
        name: String,
        driver: String? = nil,
        mountpoint: String? = nil,
        createdAt: String? = nil,
        labels: [String: String]? = nil
    ) {
        self.name = name
        self.driver = driver
        self.mountpoint = mountpoint
        self.createdAt = createdAt
        self.labels = labels
    }

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case driver = "Driver"
        case mountpoint = "Mountpoint"
        case createdAt = "CreatedAt"
        case labels = "Labels"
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
