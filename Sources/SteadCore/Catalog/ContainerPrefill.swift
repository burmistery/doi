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
///
/// Правило «короткая ссылка на образ» живёт только здесь — у вызывающих нет
/// своей копии, склейки префиксов и тегов. Видов три, и они различаются
/// осознанно, а не по недосмотру:
/// - [`short`] — значение поля «Образ»: тег дописан, иначе docker подставил бы
///   свой, а поле выглядело бы недописанным;
/// - [`display`] — подпись в списках и сообщениях: строка говорит ровно то, что
///   лежит в госте, `:latest` не выдумывает;
/// - [`banner`] — узкая строка баннера скачивания: длинный адрес режется до
///   имени образа, реестр там только мешает.
public enum ContainerPrefill {
    /// Префиксы Docker Hub, которые в интерфейсе не показываются.
    private static let hubPrefixes = ["docker.io/library/", "docker.io/"]

    /// Адрес не длиннее этого остаётся в баннере целиком (`nginx:alpine` не
    /// режется, а `docker.io/library/nginx:alpine` — да).
    private static let bannerLimit = 14

    /// Имя для поля формы из одного тега списка образов.
    ///
    /// Пустая строка — тег непригоден (висячий образ): вызывающий берёт id.
    public static func short(_ reference: String) -> String {
        let value = display(reference)
        guard !value.isEmpty, !value.hasPrefix("<none>") else { return "" }
        // Тег — после последнего двоеточия правее последнего слэша: порт в
        // адресе реестра (`registry:5000/app`) тегом не считается.
        let parts = DockerClient.ImageReference.split(value)
        return "\(parts.repository):\(parts.tag)"
    }

    /// Короткая ссылка для подписи на экранах: префикс Docker Hub снят, тег —
    /// как в списке.
    ///
    /// Висячий образ возвращается как есть: пустая подпись читается как
    /// пропавшая строка, а решает про `<none>` вызывающий.
    public static func display(_ reference: String) -> String {
        var value = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in hubPrefixes where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
            break
        }
        return value
    }

    /// Ссылка для узкой строки баннера: длинный адрес режется с начала до
    /// последнего слэша — важно имя образа, а не реестр.
    public static func banner(_ reference: String) -> String {
        guard
            let slash = reference.lastIndex(of: "/"),
            reference.distance(from: reference.startIndex, to: slash) > bannerLimit
        else { return reference }
        return String(reference[reference.index(after: slash)...])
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
