// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что открывает ссылка: контейнер (сервис) или группа.
///
/// Отдельный тип, а не строка: имя вида — часть контракта ссылки, и опечатка в
/// нём должна отсекаться разбором, а не превращаться в «ничего не произошло».
public enum ShortcutTargetKind: String, Codable, Sendable, CaseIterable {
    case container
    case group

    /// Подпись для экрана «ярлык указывает на…».
    public var title: LocalizedMessage {
        switch self {
        case .container: return .text("shortcut.kind.container")
        case .group: return .text("shortcut.kind.group")
        }
    }

    /// Родительный падеж для сообщения «Контейнер не найден» / «Группа не найдена».
    public var missingTitle: LocalizedMessage {
        switch self {
        case .container: return .text("shortcut.missing.container")
        case .group: return .text("shortcut.missing.group")
        }
    }
}

/// Что делать по ссылке. `start` — поднять, `open` — только показать карточку.
///
/// Разделение важно: ярлык на домашнем экране хочет запускать, а ссылка из
/// мессенджера — просто открыть приложение на нужном месте.
public enum ShortcutAction: String, Codable, Sendable, CaseIterable {
    case start
    case open
}

/// Разобранная ссылка `stead://<kind>/<id>/<action>`.
///
/// Transport для App Intents, Quick Actions и Clipboard: все входы сводятся к
/// одному значению, поэтому разрешение «id → что запускать» живёт в одном месте
/// (`ShortcutResolver`), а не в каждом входе по отдельности.
///
/// Почему идентификатор, а не имя: имя пользователь меняет, а `id` сервиса и
/// группы стабильны — переименование не должно ломать ярлык, который человек уже
/// положил на домашний экран.
public struct SteadDeepLink: Equatable, Sendable, CustomStringConvertible {
    /// Схема приложения. Прописана в `Info.plist` (`CFBundleURLTypes`).
    public static let scheme = "stead"

    public var kind: ShortcutTargetKind
    /// Стабильный идентификатор: `CatalogService.id` или `ServiceGroup.id`.
    public var id: String
    public var action: ShortcutAction

    public init(kind: ShortcutTargetKind, id: String, action: ShortcutAction = .start) {
        self.kind = kind
        self.id = id
        self.action = action
    }

    /// Ссылка для ярлыка и для копирования в буфер.
    ///
    /// `id` кодируется: идентификаторы каталога — обычные слова, но правило одно
    /// для всех, и ссылка не должна ломаться от символа в имени записи.
    public var url: URL {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return URL(string: "\(Self.scheme)://\(kind.rawValue)/\(encoded)/\(action.rawValue)")!
    }

    /// Разбор ссылки. `nil` — это не наша ссылка или она не по форме.
    ///
    /// Понимаются две формы:
    /// - путь: `stead://container/custom-1a2b/start`;
    /// - запрос: `stead://container?id=custom-1a2b&action=start` — так проще
    ///   собирать ссылку в сторонних редакторах ярлыков.
    public static func parse(_ url: URL) -> SteadDeepLink? {
        guard url.scheme?.lowercased() == scheme else { return nil }
        // `stead://container/...` — вид в host. `stead:container/...` (без `//`)
        // тоже принимаем: человек набирает руками, а не только нажимает.
        let host = url.host?.lowercased()
        let components = url.pathComponents.filter { $0 != "/" }
        let kindRaw = host ?? components.first?.lowercased()
        guard let kindRaw, let kind = ShortcutTargetKind(rawValue: kindRaw) else { return nil }

        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let pathID = host == nil ? components.dropFirst().first : components.first
        // `stead://container/start` — действие без записи: «start» в роли id не
        // запись, а забытый параметр, и догадка тут вредна.
        if let pathID, components.count == 1 || (host == nil && components.count == 2),
           ShortcutAction(rawValue: pathID.lowercased()) != nil {
            return nil
        }
        guard let rawID = (query.first { $0.name == "id" }?.value) ?? pathID,
              !rawID.isEmpty else { return nil }

        let pathAction = host == nil ? components.dropFirst(2).first : components.dropFirst().first
        let rawAction = (query.first { $0.name == "action" }?.value) ?? pathAction
        let action: ShortcutAction
        if let rawAction {
            // Незнакомое действие — отказ разбора: молча подставить «открыть»
            // значит соврать о том, что ссылка значит.
            guard let parsed = ShortcutAction(rawValue: rawAction.lowercased()) else { return nil }
            action = parsed
        } else {
            action = .open
        }

        return SteadDeepLink(kind: kind, id: rawID, action: action)
    }

    /// Разбор строки: ярлык кладёт в параметр именно текст ссылки.
    public static func parse(_ string: String) -> SteadDeepLink? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { return nil }
        return parse(url)
    }

    public var description: String { url.absoluteString }
}
