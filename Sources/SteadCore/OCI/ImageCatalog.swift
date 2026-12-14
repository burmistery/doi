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

/// Список образов для интерфейса: `Store/oci/index.json` — источник правды,
/// `Store/images.json` — его плоская копия, чтобы вкладка «Образы» не разбирала
/// OCI-индекс ради двух строк.
///
/// Читается **без движка**: это и есть смысл этапа — образ, скачанный на iPhone,
/// виден до запуска среды.
public struct ImageCatalog: Sendable {
    public let storeRoot: URL
    public let layout: ImageLayout

    public init(storeRoot: URL) {
        self.storeRoot = storeRoot
        self.layout = ImageLayout(root: storeRoot.appendingPathComponent("oci", isDirectory: true))
    }

    public var catalogURL: URL {
        storeRoot.appendingPathComponent("images.json")
    }

    /// Образы из индекса, в порядке индекса.
    ///
    /// Пустой каталог (файла нет, индекс пуст) — это пусто, а не ошибка. Битый
    /// `index.json` — ошибка: пустой список здесь соврал бы «образов нет», и
    /// приложение предложило бы качать заново то, что уже на диске.
    public func load() throws -> [StoredImage] {
        let descriptors = try layout.images()
        let images = descriptors.compactMap { descriptor -> StoredImage? in
            guard let reference = descriptor.reference else { return nil }
            let downloadedAt = descriptor.annotations?[ImageLayout.downloadedAtAnnotation]
                .flatMap(RegistryClient.date(fromISO8601:)) ?? Date(timeIntervalSince1970: 0)
            let registry = descriptor.annotations?[ImageLayout.registryAnnotation]
                ?? RegistryReference.parse(reference)?.registry
                ?? RegistryReference.defaultRegistry
            return StoredImage(
                reference: reference,
                digest: descriptor.digest,
                sizeBytes: layout.imageSize(digest: descriptor.digest),
                platform: descriptor.platform?.text ?? "linux/arm64",
                downloadedAt: downloadedAt,
                sourceRegistry: registry
            )
        }
        saveIfChanged(images)
        return images
    }

    /// Пересобирает `images.json`. Пишет только когда содержимое изменилось:
    /// список читается по таймеру, и переписывать файл на каждый опрос незачем.
    public func saveIfChanged(_ images: [StoredImage]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(images) else { return }
        if let existing = try? Data(contentsOf: catalogURL), existing == data { return }
        do {
            try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
            try data.write(to: catalogURL, options: .atomic)
        } catch {
            // Кэш для интерфейса не стоит падения скачивания: индекс уже записан.
        }
    }

    /// Объединяет хранилище с ответом движка.
    ///
    /// Строка — одна на образ, даже если он лежит в двух местах: сводим по
    /// digest манифеста (`RepoDigests` движка против digest'а хранилища), при
    /// совпадении — строка движка с двумя признаками «в хранилище» и «в Docker».
    /// По тегу сводим только там, где digest'а нет вовсе.
    ///
    /// Образ, который есть только в Docker (`docker build`, `docker load`,
    /// прошлые версии), обязан быть в списке: это ровно случай `memos`, который
    /// «контейнером принят и работает, а в разделе образов его нет».
    ///
    /// Строка только из хранилища получает id `oci:<digest>`: по нему видно,
    /// что удалять её нужно из хранилища, а не из движка.
    public static func merge(stored: [StoredImage], engine: [ImageSummary]) -> [ImageSummary] {
        var result = engine.map { image -> ImageSummary in
            var row = image
            // Движок — источник правды про «есть в Docker»; признак хранилища
            // выставит проход по индексу.
            row.inDocker = true
            row.inStore = false
            return row
        }

        // Индексы: digest манифеста и **каноническая** ссылка на образ. Номер
        // строки, а не сама строка: признак «в хранилище» дописывается в тот же
        // элемент. Ключ канонический, потому что `nginx`, `nginx:latest` и
        // `docker.io/library/nginx:latest` — один образ (`t_322a4e89`).
        var byDigest: [String: Int] = [:]
        var byTag: [String: Int] = [:]
        for (index, row) in result.enumerated() {
            for digest in row.manifestDigests where byDigest[digest] == nil {
                byDigest[digest] = index
            }
            for tag in row.repoTags where byTag[ImageName.key(tag)] == nil {
                byTag[ImageName.key(tag)] = index
            }
        }

        for image in stored {
            let digest = image.digest.trimmingCharacters(in: .whitespaces)
            if let index = byDigest[digest] ?? byTag[image.canonical] {
                result[index].inStore = true
                // Одна строка — одно написание: второй тег того же образа
                // (`nginx` рядом с `nginx:latest`) не добавляем (`t_322a4e89`).
                if !result[index].repoTags.contains(where: { ImageName.key($0) == image.canonical }) {
                    result[index].repoTags.append(image.reference)
                }
                if !result[index].repoDigests.contains(digest) {
                    result[index].repoDigests.append(digest)
                }
                continue
            }
            // Только в хранилище: движок об этом образе до `docker load` не знает.
            result.append(
                ImageSummary(
                    id: "oci:\(digest)",
                    repoTags: [image.reference],
                    sizeBytes: image.sizeBytes,
                    repoDigests: digest.isEmpty ? [] : [digest],
                    inStore: true,
                    inDocker: false
                )
            )
            if !digest.isEmpty { byDigest[digest] = result.count - 1 }
            byTag[image.canonical] = result.count - 1
        }
        return result
    }

    /// Все ли блобы образа (манифест, конфиг, слои) есть в хранилище. Запись
    /// в индексе без части слоёв — неполный образ: импортировать его рано,
    /// он должен доимпортироваться.
    public func isComplete(_ image: StoredImage) -> Bool {
        guard !image.digest.isEmpty, layout.blobSize(image.digest) != nil else { return false }
        let descriptor = OCIDescriptor(mediaType: "", digest: image.digest, size: 0)
        return layout.reachableDigests(from: descriptor).allSatisfy { layout.hasBlob($0) }
    }

    /// Строка списка пришла из хранилища, а не от движка.
    public static func isStoredID(_ id: String) -> Bool {
        id.hasPrefix("oci:")
    }
}
