// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что делать по нажатию «удалить образ».
///
/// Правило карточки `t_cf03771d`: удаление образа не должно зависеть от сети и
/// движка. Если образ лежит в iPhone-хранилище — файлы и запись в индексе
/// убираются локально; если он есть только в docker и движок не поднялся —
/// задание ставится в очередь «удалить при старте». Сетевая ошибка вместо
/// понятного состояния (`The network connection was lost`) — это баг.
public enum ImageRemoval: Equatable, Sendable {
    /// Строка ещё не образ (идёт загрузка): убрать из списка, файлов нет.
    case dropRow
    /// Образ держат контейнеры: не удалять, объяснить какие.
    case refused(reason: String)
    /// Файлы на iPhone: удалить локально, движок не нужен вовсе.
    case local(reference: String)
    /// Движок готов: удалить в нём; локальная копия (если есть) — тоже.
    case engine(id: String, storedReference: String?)
    /// Движок недоступен: локально — сразу, в движке — при его старте.
    case queued(reference: String, storedReference: String?)

    /// Строка списка исчезает сразу: и локальное удаление, и очередь не ждут
    /// ответа движка, поэтому кнопка не «висит».
    public var removesRowImmediately: Bool {
        switch self {
        case .dropRow, .local, .queued, .engine: return true
        case .refused: return false
        }
    }
}

/// Правила удаления образа без интерфейса и без движка: их проверяет тест.
public enum ImageRemovalRules {
    /// Решает, что делать с выбранной строкой списка.
    ///
    /// Порядок важен: строку идущей загрузки убираем всегда, отказ из-за
    /// контейнера — раньше любого удаления (иначе «молча» ломается сервис),
    /// локальная копия — раньше движка (она не требует сети).
    public static func plan(
        image: ImageSummary,
        storedReferences: Set<String>,
        containersUsing: [String],
        engineReady: Bool
    ) -> ImageRemoval {
        if image.id.hasPrefix("pending-") || image.id.hasPrefix("downloading-") {
            return .dropRow
        }
        if !containersUsing.isEmpty {
            return .refused(reason: refusal(containers: containersUsing))
        }
        let stored = image.repoTags.first { storedReferences.contains($0) }
        if ImageCatalog.isStoredID(image.id) {
            guard let reference = stored ?? image.repoTags.first else {
                return .refused(reason: "у образа нет имени: удалять нечего")
            }
            return .local(reference: reference)
        }
        if engineReady {
            return .engine(id: image.id, storedReference: stored)
        }
        // Движка нет — называем образ так, как его поймёт docker при старте:
        // по тегу, а если тега нет, по id.
        let reference = stored ?? image.repoTags.first ?? image.id
        return .queued(reference: reference, storedReference: stored)
    }

    /// Почему образ не удаляется и что с этим делать. Контейнеры названы по
    /// именам: «образ занят» без имени — это тот же тупик, что и сетевая ошибка.
    public static func refusal(containers: [String]) -> String {
        let names = containers.map { "«\($0)»" }.joined(separator: ", ")
        if containers.count == 1 {
            return "Образ держит контейнер \(names). Пока он есть, образ не удаляется: "
                + "сначала удали контейнер."
        }
        let plural = RussianPlural.form(containers.count, one: "контейнер", few: "контейнера", many: "контейнеров")
        return "Образ держат \(containers.count) \(plural): \(names). Пока они есть, образ не удаляется: "
            + "сначала удали контейнеры."
    }

    /// Честный статус вместо сетевой ошибки: движок не поднялся, удаление ждёт
    /// его старта.
    public static func queuedNote(reference: String) -> String {
        "Docker не запущен — образ \(reference) будет удалён после запуска."
    }

    /// Причина неудачи словами. Сырой текст ошибки остаётся для «Подробностей»:
    /// человеку `The network connection was lost` ничего не объясняет.
    public static func reason(for error: Error) -> String {
        if let layout = error as? ImageLayoutError { return layout.description }
        if let client = error as? DockerClientError {
            switch client {
            case .unexpectedStatus(let code, let message):
                if code == 404 || isGoneText(message) {
                    return "В Docker такого образа нет — удалять нечего."
                }
                if code == 409 || isBusyText(message) {
                    return "Docker не отдал образ: его держит контейнер. Сначала удали контейнер, "
                        + "потом повтори."
                }
                return "Docker не смог удалить образ (ответ \(code))."
            case .decoding, .emptyResponse:
                return "Docker ответил непонятно — образ не удалён. Попробуй ещё раз."
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost,
                 NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
                 NSURLErrorNotConnectedToInternet:
                return "Docker не отвечает — образ не удалён. Проверь, что среда запущена, и повтори."
            default:
                break
            }
        }
        if isGoneText("\(error)") { return "В Docker такого образа нет — удалять нечего." }
        if isBusyText("\(error)") {
            return "Docker не отдал образ: его держит контейнер. Сначала удали контейнер, потом повтори."
        }
        return "Удалить образ не удалось. Подробности — в «Подробностях»."
    }

    /// Движок говорит «такого образа нет»: для очереди это успех, а не повод
    /// повторять задание при каждом старте.
    public static func isAlreadyGone(_ error: Error) -> Bool {
        if let client = error as? DockerClientError,
           case .unexpectedStatus(let code, let message) = client {
            return code == 404 || isGoneText(message)
        }
        return isGoneText("\(error)")
    }

    static func isGoneText(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("no such image") || lowered.contains("нет такого образа")
    }

    static func isBusyText(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("image is being used")
            || lowered.contains("cannot be forced")
            || lowered.contains("container is using")
            || lowered.contains("занят контейнером")
    }
}

/// Очередь «удалить образ, когда Docker поднимется».
///
/// Лежит рядом с хранилищем образов отдельным файлом (`Store/pending-removals.json`),
/// а не внутри OCI-раскладки: формат `Store/oci` от этого не меняется, а очередь
/// переживает перезапуск приложения (иначе удаление терялось бы вместе с
/// процессом, который его запомнил).
public struct ImageRemovalQueue: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Задания по порядку постановки. Битый файл читается как «пусто»: очередь
    /// не должна залипать навсегда из-за одной испорченной записи.
    public func load() -> [String] {
        guard let data = try? Data(contentsOf: url),
              let references = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return references
    }

    /// Ставит образ в очередь. Повторная постановка не двоит задание.
    @discardableResult
    public func add(_ reference: String) -> [String] {
        guard !reference.isEmpty else { return load() }
        var references = load()
        guard !references.contains(reference) else { return references }
        references.append(reference)
        save(references)
        return references
    }

    /// Убирает задание: удаление прошло или повторять его бессмысленно.
    @discardableResult
    public func remove(_ reference: String) -> [String] {
        let references = load().filter { $0 != reference }
        save(references)
        return references
    }

    /// Пишет очередь атомарно: приложение на телефоне могут убить в любой момент.
    public func save(_ references: [String]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(references) else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if references.isEmpty {
                try? FileManager.default.removeItem(at: url)
            } else {
                try data.write(to: url, options: .atomic)
            }
        } catch {
            // Очередь — подсказка для движка, а не данные пользователя: сбой
            // записи не должен валить само удаление.
        }
    }
}
