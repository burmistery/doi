// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Поля формы «Новый контейнер», которые известны на телефоне.
///
/// Правило продукта (`t_692c789a`): всё, что уже видно в списке на устройстве,
/// форма заполняет сразу — до любого обращения к движку. Имени и тега образа
/// движок не добавляет: они приходят из самого элемента списка, поэтому форма
/// не имеет права ждать готовности среды, чтобы подставить поле.
///
/// Здесь же живёт единственное место, где решается, что писать в поле:
/// - префикс `docker.io`/`docker.io/library/` снимается, остальные реестры
///   (`ghcr.io/...`) остаются как есть — иначе ссылка перестаёт быть годной;
/// - тег дописывается (`nginx` → `nginx:latest`), чтобы поле не выглядело
///   недописанным и совпадало с тем, что сделает docker;
/// - «висячий» образ (`<none>:<none>`) даёт пустую ссылку: подставлять
///   `<none>` в поле нельзя, а создать контейнер из образа без тега можно по
///   его id — он и становится запасным значением.
public enum ContainerPrefill {
    /// Имя для поля формы из одного тега списка образов.
    ///
    /// Пустая строка — тег непригоден (висячий образ): вызывающий берёт id.
    public static func short(_ reference: String) -> String {
        var value = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["docker.io/library/", "docker.io/"] where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
            break
        }
        guard !value.isEmpty, !value.hasPrefix("<none>") else { return "" }
        // Тег — после последнего двоеточия правее последнего слэша: порт в
        // адресе реестра (`registry:5000/app`) тегом не считается.
        let parts = DockerClient.ImageReference.split(value)
        return "\(parts.repository):\(parts.tag)"
    }

    /// Имя для поля формы из элемента списка образов.
    ///
    /// Первый годный тег, иначе id образа (docker принимает `sha256:...`).
    public static func image(repoTags: [String], id: String) -> String {
        for tag in repoTags {
            let short = short(tag)
            if !short.isEmpty { return short }
        }
        return id
    }

    /// То же для готового элемента списка.
    public static func image(from summary: ImageSummary) -> String {
        image(repoTags: summary.repoTags, id: summary.id)
    }
}
