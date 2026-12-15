// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Отложенное удаление образа из движка: хранилище iPhone уже очищено, а
/// движок был не готов или соединение оборвалось (-1005). Запись переживает
/// перезапуск и выполняется, когда движок снова готов (`t_71caa17a`).
public struct PendingImageDeletion: Codable, Equatable, Sendable {
    /// Ссылка на образ в написании хранилища (`nginx:alpine`).
    public var reference: String
    /// id образа в движке (`sha256:…`), если он был известен на момент удаления.
    public var engineID: String?
    /// Теги строки движка — чтобы скрыть её и найти по имени.
    public var repoTags: [String]

    public init(reference: String, engineID: String? = nil, repoTags: [String] = []) {
        self.reference = reference
        self.engineID = engineID
        self.repoTags = repoTags
    }

    public var canonical: String { ImageName.key(reference) }
}

/// Сохраняемая очередь отложенных удалений образов: `Store/pending-deletions.json`.
///
/// Файл читается без движка, поэтому очередь не теряется, если приложение
/// закрыли до готовности среды.
public struct PendingImageDeletions: Sendable {
    public let storeRoot: URL

    public init(storeRoot: URL) {
        self.storeRoot = storeRoot
    }

    public var fileURL: URL {
        storeRoot.appendingPathComponent("pending-deletions.json")
    }

    /// Пустой или битый файл — пустая очередь: удаление не должно ронять запуск.
    public func load() -> [PendingImageDeletion] {
        guard let data = try? Data(contentsOf: fileURL),
              let items = try? JSONDecoder().decode([PendingImageDeletion].self, from: data) else {
            return []
        }
        return items
    }

    public func save(_ items: [PendingImageDeletion]) throws {
        let data = try JSONEncoder().encode(items)
        try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }

    /// Добавляет удаление, не двоя одну и ту же каноническую ссылку.
    @discardableResult
    public func add(_ deletion: PendingImageDeletion) throws -> [PendingImageDeletion] {
        var items = load().filter { $0.canonical != deletion.canonical }
        items.append(deletion)
        try save(items)
        return items
    }

    @discardableResult
    public func remove(reference: String) throws -> [PendingImageDeletion] {
        let key = ImageName.key(reference)
        let items = load().filter { $0.canonical != key }
        try save(items)
        return items
    }
}

/// План сверки «docker ↔ хранилище iPhone»: iPhone — источник правды.
public struct ImageReconcilePlan: Equatable, Sendable {
    /// Образы в движке, которых нет в хранилище iPhone, — удалить из движка.
    public var imagesToRemove: [ImageSummary]
    /// Образы из хранилища, которых нет в движке целиком, — импортировать.
    public var referencesToImport: [String]

    public init(imagesToRemove: [ImageSummary] = [], referencesToImport: [String] = []) {
        self.imagesToRemove = imagesToRemove
        self.referencesToImport = referencesToImport
    }

    public var isEmpty: Bool {
        imagesToRemove.isEmpty && referencesToImport.isEmpty
    }
}

/// Чистые правила сверки и удаления — проверяются тестами на Linux.
public enum ImageReconcile {
    /// Считает расхождения между строками движка и хранилищем iPhone.
    ///
    /// - удалить из движка: строки движка, ни один тег которых не принадлежит
    ///   образу из хранилища (лечит образ, оставшийся только в docker);
    /// - импортировать: образы хранилища, которых нет в движке полностью
    ///   (имя/digest/неполнота — как в `ImageImport.isFullyPresent`), кроме
    ///   отложенно удаляемых и уже импортируемых.
    public static func plan(
        stored: [StoredImage],
        engine: [ImageSummary],
        pendingDeletions: Set<String> = [],
        busy: Set<String> = [],
        liveDigests: [String: Set<String>] = [:],
        incomplete: Set<String> = []
    ) -> ImageReconcilePlan {
        let storedKeys = Set(stored.map(\.canonical))
        let pendingKeys = Set(pendingDeletions.map(ImageName.key))
        let busyKeys = Set(busy.map(ImageName.key))
        let engineRows = engine.filter { !ImageCatalog.isStoredID($0.id) }

        var toRemove: [ImageSummary] = []
        for row in engineRows {
            let tags = row.repoTags.filter { !$0.isEmpty }
            // Безымянные (dangling) строки не трогаем: их нельзя сопоставить с
            // хранилищем по тегу.
            guard !tags.isEmpty else { continue }
            let keys = tags.map(ImageName.key)
            if keys.contains(where: { storedKeys.contains($0) }) { continue }
            toRemove.append(row)
        }

        let engineTags = Set(engineRows.flatMap { $0.repoTags }.map(ImageName.key))
        var seen = Set<String>()
        var toImport: [String] = []
        for image in stored {
            let key = image.canonical
            guard seen.insert(key).inserted else { continue }
            if pendingKeys.contains(key) || busyKeys.contains(key) { continue }
            let digest = image.digest.isEmpty ? nil : image.digest
            if !ImageImport.isFullyPresent(
                reference: image.reference,
                storedDigest: digest,
                engine: engineTags,
                liveDigests: liveDigests,
                incomplete: incomplete
            ) {
                toImport.append(image.reference)
            }
        }
        return ImageReconcilePlan(imagesToRemove: toRemove, referencesToImport: toImport)
    }
}

/// Когда удаление из движка откладывается и когда пишется журнал
/// «removed from the iPhone» (`t_71caa17a`).
public enum ImageDeletionRules {
    /// Соединение с движком потеряно или его нет: -1005 (оборвано), -1004
    /// (не удалось подключиться), -1001 (таймаут), -1009 (нет сети).
    public static func isEngineUnavailable(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        return ns.code == NSURLErrorNetworkConnectionLost
            || ns.code == NSURLErrorCannotConnectToHost
            || ns.code == NSURLErrorCannotFindHost
            || ns.code == NSURLErrorTimedOut
            || ns.code == NSURLErrorNotConnectedToInternet
    }

    /// Ставим ли удаление из движка в очередь вместо ошибки.
    public static func shouldQueue(engineReady: Bool, error: Error?) -> Bool {
        if !engineReady { return true }
        guard let error else { return false }
        return isEngineUnavailable(error)
    }

    /// «removed from the iPhone» пишется только после фактического удаления из
    /// обоих мест: хранилище очищено и движок подтвердил удаление (или образа
    /// в движке не было вовсе).
    public static func logsRemovedFromPhone(storeRemoved: Bool, engineRemoved: Bool) -> Bool {
        storeRemoved && engineRemoved
    }
}
