// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Образ, который лежит в песочнице приложения: то, что видит вкладка «Образы»,
/// когда движок выключен.
public struct StoredImage: Codable, Equatable, Sendable {
    /// Ссылка на образ в одном написании (`nginx:latest`). Ключ сравнения и
    /// поиска — ``canonical``: одно и то же написание для одного образа, чем бы
    /// его ни назвали при скачивании (`t_322a4e89`).
    public var reference: String
    /// Каноническая ссылка (`docker.io/library/nginx:latest`) — тот же ключ, что
    /// у движка: по нему сводятся строки списка, ищется архив и строится кэш.
    public var canonical: String { ImageName.key(reference) }
    /// Digest манифеста: по нему же блоб в `Store/oci/blobs/sha256/`.
    public var digest: String
    /// Сколько сжатых блобов образа занимает на диске.
    public var sizeBytes: Int64
    /// `linux/arm64`.
    public var platform: String
    public var downloadedAt: Date
    /// Откуда скачали: `registry-1.docker.io`, `mirror.gcr.io`, свой адрес.
    public var sourceRegistry: String

    public init(
        reference: String,
        digest: String,
        sizeBytes: Int64,
        platform: String,
        downloadedAt: Date,
        sourceRegistry: String
    ) {
        self.reference = reference
        self.digest = digest
        self.sizeBytes = sizeBytes
        self.platform = platform
        self.downloadedAt = downloadedAt
        self.sourceRegistry = sourceRegistry
    }
}

