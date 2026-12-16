// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Ссылка на образ по правилам docker: **одна** нормализация на всё приложение.
///
/// Один и тот же образ можно набрать по-разному — `nginx`, `nginx:latest`,
/// `docker.io/library/nginx:latest` — и docker считает это одним образом. До
/// `t_322a4e89` сравнение шло сырой строкой, поэтому контейнер с
/// `codercom/code-server` «не видел» скачанный `codercom/code-server:latest` и
/// качал его второй раз.
///
/// Здесь два написания, и оба нужны:
/// - ``canonical`` — `docker.io/library/nginx:latest`: **единственное** значение,
///   по которому идёт сравнение, поиск в хранилище, проверка в docker и ключи
///   записей;
/// - ``display`` — `nginx:latest`: одно согласованное написание для экрана,
///   чтобы у одного образа не было двух разных строк.
///
/// `display` — производная от `canonical`, а не то, что набрал человек: иначе
/// `nginx` и `nginx:latest` дали бы разные подписи у одного образа, а это та же
/// ошибка, только в интерфейсе.
public struct ImageName: Hashable, Sendable {
    /// Реестр docker по умолчанию. В запросах к демону его подменяет
    /// `registry-1.docker.io` (`RegistryReference.defaultRegistry`), но имя
    /// образа в docker — всегда `docker.io`.
    public static let dockerRegistry = "docker.io"
    /// Владелец официальных образов: `nginx` живёт в `library/nginx`.
    public static let officialOwner = "library"

    public var registry: String
    /// Репозиторий вместе с владельцем: `library/nginx`, `codercom/code-server`.
    public var repository: String
    public var tag: String
    /// Образ тянут по digest (`name@sha256:…`), а не по тегу.
    public var digest: String?

    public init(registry: String, repository: String, tag: String, digest: String? = nil) {
        self.registry = registry
        self.repository = repository
        self.tag = tag
        self.digest = digest
    }

    // MARK: - Разбор

    /// Разбирает ссылку по правилам docker. `nil` — это не имя образа (пусто
    /// или пробелы внутри).
    ///
    /// Правила ровно те, что у docker:
    /// - нет реестра → `docker.io`;
    /// - официальный образ без владельца → префикс `library/`;
    /// - нет тега → `latest`.
    public static func parse(_ raw: String) -> ImageName? {
        var rest = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rest.isEmpty, !rest.contains(where: { $0.isWhitespace }) else { return nil }

        // Digest: `name@sha256:…` — тег в такой ссылке не участвует.
        var digest: String?
        if let at = rest.firstIndex(of: "@") {
            let tail = String(rest[rest.index(after: at)...])
            guard tail.contains(":"), !tail.isEmpty else { return nil }
            digest = tail.lowercased()
            rest = String(rest[rest.startIndex..<at])
        }

        var registry = dockerRegistry
        if let slash = rest.firstIndex(of: "/") {
            let first = String(rest[rest.startIndex..<slash])
            // Реестр — первый компонент с точкой, двоеточием или `localhost`:
            // `docker.io/library/nginx`, `ghcr.io/foo/bar`, `127.0.0.1:5000/app`.
            if first.contains(".") || first.contains(":") || first == "localhost" {
                registry = normalRegistry(first)
                rest = String(rest[rest.index(after: slash)...])
            }
        }

        var tag = "latest"
        let slash = rest.lastIndex(of: "/") ?? rest.startIndex
        if let colon = rest.lastIndex(of: ":"), colon > slash {
            let parsed = String(rest[rest.index(after: colon)...])
            rest = String(rest[rest.startIndex..<colon])
            if !parsed.isEmpty { tag = parsed }
        }
        // Репозиторий в docker — только нижний регистр; тег регистр сохраняет
        // (`alpine` и `ALPINE` — разные теги, а `Nginx` и `nginx` — нет).
        rest = rest.lowercased()
        guard !rest.isEmpty else { return nil }

        var repository = rest
        if registry == dockerRegistry, !repository.contains("/") {
            repository = "\(officialOwner)/\(repository)"
        }
        return ImageName(registry: registry, repository: repository, tag: tag, digest: digest)
    }

    /// Имя реестра в одном написании: `index.docker.io` и `registry-1.docker.io` —
    /// тот же Docker Hub.
    private static func normalRegistry(_ raw: String) -> String {
        let name = raw.lowercased()
        switch name {
        case "index.docker.io", "registry-1.docker.io", "registry.hub.docker.com":
            return dockerRegistry
        default:
            return name
        }
    }

    // MARK: - Написания

    /// Как образ называется в docker целиком: `docker.io/library/nginx:latest`.
    /// По этому значению сравнивают, ищут и кэшируют — но не показывают.
    public var canonical: String {
        let name = "\(registry)/\(repository)"
        if let digest { return "\(name)@\(digest)" }
        return "\(name):\(tag)"
    }

    /// Как образ называется на экране: `nginx:latest`, `codercom/code-server:latest`,
    /// `ghcr.io/owner/app:latest`.
    ///
    /// Без `docker.io` и без `library/` — ровно так его называют и docker, и
    /// человек; тег показывается всегда, чтобы `code-server` и `code-server:latest`
    /// не выглядели разными строками.
    public var display: String {
        let short = registry == Self.dockerRegistry && repository.hasPrefix("\(Self.officialOwner)/")
            ? String(repository.dropFirst(Self.officialOwner.count + 1))
            : repository
        let name = registry == Self.dockerRegistry ? short : "\(registry)/\(repository)"
        if let digest { return "\(name)@\(digest)" }
        return "\(name):\(tag)"
    }

    /// Имя без тега так, как его понимает docker: `nginx`,
    /// `ghcr.io/owner/app`. Для `POST /images/create` (`fromImage`).
    public var name: String {
        registry == Self.dockerRegistry && repository.hasPrefix("\(Self.officialOwner)/")
            ? String(repository.dropFirst(Self.officialOwner.count + 1))
            : registry == Self.dockerRegistry ? repository : "\(registry)/\(repository)"
    }

    // MARK: - Ключи и сравнение

    /// Ключ образа: `canonical`, а если ссылка не разобралась — подрезанная
    /// строка. Ровно одно место, где ссылка превращается в ключ: сравнения,
    /// множества «есть в Docker/в хранилище» и ключи записей строятся отсюда.
    public static func key(_ raw: String) -> String {
        parse(raw)?.canonical ?? raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Подпись для экрана: `canonical` в коротком виде. Неразобранную строку
    /// показываем как есть — врать про имя хуже, чем показать опечатку.
    public static func display(of raw: String) -> String {
        parse(raw)?.display ?? raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Один ли это образ по правилам docker.
    public static func same(_ lhs: String, _ rhs: String) -> Bool {
        key(lhs) == key(rhs)
    }

    /// Множество ключей: `Set` в модели и правилах хранят только их.
    public static func keys(_ raw: [String]) -> Set<String> {
        Set(raw.map(key))
    }

    /// Digest из ссылки вида `nginx@sha256:…`: `sha256:…`.
    public static func digest(in raw: String) -> String? {
        parse(raw)?.digest
    }
}
