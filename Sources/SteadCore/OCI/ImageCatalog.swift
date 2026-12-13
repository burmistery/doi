// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Откуда образ: хранилище iPhone, движок — или и оттуда, и оттуда.
public enum ImageOrigin: String, Sendable {
    case iphoneStore
    case engine
    case both
}

/// Строка списка образов: объединение хранилища и ответа движка.
///
/// Правило простое и честное: образ, скачанный на iPhone, виден **всегда** —
/// даже когда движок не запущен. Если тот же образ есть и в движке, строка одна,
/// и в ней видно оба источника: иначе удаление из одного места выглядело бы как
/// «образ пропал».
public struct ImageEntry: Equatable, Sendable, Identifiable {
    /// id движка (для строк из движка) или `store-<hex>` у скачанного на iPhone.
    public var id: String
    /// `<repo>:<tag>`.
    public var reference: String
    public var sizeBytes: Int64
    public var origin: ImageOrigin
    /// Digest манифеста, если образ скачан на iPhone.
    public var digest: String?

    public init(id: String, reference: String, sizeBytes: Int64, origin: ImageOrigin, digest: String? = nil) {
        self.id = id
        self.reference = reference
        self.sizeBytes = sizeBytes
        self.origin = origin
        self.digest = digest
    }

    public var inStore: Bool { origin != .engine }
    public var inEngine: Bool { origin != .iphoneStore }
}

public enum ImageCatalog {
    /// Сливает два списка: хранилище iPhone и ответ движка.
    ///
    /// Образы без тега (`<none>`) из движка остаются как есть — у них нет
    /// ссылки, с которой можно сверяться.
    public static func merge(stored: [StoredImage], engine: [ImageSummary]) -> [ImageEntry] {
        var entries: [ImageEntry] = []
        var storedByReference = Dictionary(
            stored.map { ($0.reference, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for image in engine {
            let reference = image.repoTags.first ?? image.id
            let match = storedByReference.removeValue(forKey: reference)
            entries.append(
                ImageEntry(
                    id: image.id,
                    reference: reference,
                    sizeBytes: max(image.sizeBytes, match?.sizeBytes ?? 0),
                    origin: match == nil ? .engine : .both,
                    digest: match?.digest
                )
            )
        }

        for image in stored where storedByReference[image.reference] != nil {
            let hex = image.digest.replacingOccurrences(of: "sha256:", with: "")
            entries.append(
                ImageEntry(
                    // В id и digest, и ссылка: два тега одного digest — разные
                    // строки списка, а `ForEach` требует уникальных id.
                    id: "store-\(hex.prefix(12))-\(image.reference)",
                    reference: image.reference,
                    sizeBytes: image.sizeBytes,
                    origin: .iphoneStore,
                    digest: image.digest
                )
            )
        }

        return entries.sorted {
            $0.reference.localizedCaseInsensitiveCompare($1.reference) == .orderedAscending
        }
    }
}
