// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Правила имени, которое видит человек: карточка, список, шторка, журнал.
///
/// Это подпись, а не имя контейнера в docker, поэтому допустимо всё печатное:
/// кириллица, пробелы, эмодзи, дефисы, точки, скобки. Проверки вида «только
/// латиница, без пробелов» относятся к `dockerName`, который приложение выдаёт
/// само и человек не правит. Ограничений здесь два: длина (`maxLength`) и
/// невидимые символы.
///
/// Пустое имя — не ошибка: тогда на экране показывается имя контейнера в docker
/// (`memos-e6de`), и это правило живёт в одном месте — ``fallback(displayName:image:dockerName:)``,
/// чтобы форма и списки говорили одно и то же.
public enum DisplayNameRule {
    /// Предел длины подписи — тот же, что проверяет ядро.
    public static let maxLength = CatalogService.maxDisplayNameLength

    /// Имя под предел: лишние символы отбрасываются, а не превращаются в отказ.
    /// `truncated` — часть ввода пришлось отбросить (это видно человеку).
    public static func limited(_ raw: String) -> (value: String, truncated: Bool) {
        guard raw.count > maxLength else { return (raw, false) }
        return (String(raw.prefix(maxLength)), true)
    }

    /// Что не так с именем: сообщение ядра или `nil`, если имя годится.
    public static func problem(_ raw: String) -> LocalizedMessage? {
        do {
            try CatalogService.validateDisplayName(raw)
            return nil
        } catch let error as ServiceDraftError {
            return error.message
        } catch {
            return LocalizedMessage("core.text.as.is", .text("\(error)"))
        }
    }

    /// Что показывается вместо пустого имени: у существующего контейнера — его
    /// docker-имя, у нового — образец `<основа>-<4 знака id>`.
    ///
    /// Основа — из введённого имени, если в нём есть допустимые для docker
    /// символы, иначе из образа: `Заметки` → `memos-e6de`, а не `container-…`.
    public static func fallback(displayName: String, image: String, dockerName: String?) -> String {
        if let dockerName {
            let trimmed = dockerName.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        let base = ContainerName.baseName(
            preferred: displayName,
            fallback: ServiceDraft.title(from: image)
        )
        // Четыре знака — правило проекта: тот же вид, что выдаст создание.
        return ContainerName.dockerName(base: base, id: "custom-e6de", taken: [])
    }

    /// Подпись под пустым полем имени: «Пусто — будет показано `memos-e6de`».
    ///
    /// Само имя — данные: оно подставляется как есть, переводится только фраза.
    public static func emptyHint(
        displayName: String,
        image: String,
        dockerName: String?
    ) -> LocalizedMessage {
        let name = fallback(displayName: displayName, image: image, dockerName: dockerName)
        return LocalizedMessage("params.name.placeholder.empty", .text(name))
    }
}
