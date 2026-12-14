// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Цвет группы контейнеров.
///
/// Палитра фиксированная: цвета должны различаться на маленьком экране, а
/// случайный цвет давал бы две почти одинаковые группы. Зелёный и красный в
/// палитру не входят — на карточках они уже значат «работает» и «останавливаю»,
/// и группа с таким цветом читалась бы как состояние.
public enum GroupColor: String, Codable, CaseIterable, Sendable {
    case blue
    case indigo
    case violet
    case pink
    case orange
    case teal
    case brown
    case olive

    /// Подпись для меню и озвучки: цвет — не единственный признак группы.
    public var title: LocalizedMessage {
        switch self {
        case .blue: return .text("group.color.blue")
        case .indigo: return .text("group.color.indigo")
        case .violet: return .text("group.color.violet")
        case .pink: return .text("group.color.pink")
        case .orange: return .text("group.color.orange")
        case .teal: return .text("group.color.teal")
        case .brown: return .text("group.color.brown")
        case .olive: return .text("group.color.olive")
        }
    }

    /// Свободный цвет для новой группы: первый, которого нет ни у одной группы.
    /// Когда занята вся палитра, цвета идут по кругу от количества групп — две
    /// группы с одинаковым цветом появляются только тогда, когда выбора нет.
    public static func next(taken: [GroupColor]) -> GroupColor {
        let used = Set(taken)
        if let free = allCases.first(where: { !used.contains($0) }) {
            return free
        }
        return allCases[taken.count % allCases.count]
    }
}

/// Группа контейнеров: имя, цвет и набор сервисов.
///
/// Участник — идентификатор сервиса (`CatalogService.id`), а не контейнера:
/// контейнер пересоздаётся и его id меняется, сервис остаётся. Поэтому группа
/// помнит «что запускать», а не «что сейчас работает».
public struct ServiceGroup: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var color: GroupColor
    /// Идентификаторы сервисов в порядке добавления.
    public var memberIDs: [String]
    /// Общая сеть группы: участники видят друг друга по имени.
    ///
    /// По умолчанию выключено — контейнеры живут в обычных сетях, как раньше.
    /// Включает человек: это осознанное решение, а не побочный эффект группы.
    public var sharesNetwork: Bool

    public init(
        id: String,
        name: String,
        color: GroupColor,
        memberIDs: [String] = [],
        sharesNetwork: Bool = false
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.memberIDs = memberIDs
        self.sharesNetwork = sharesNetwork
    }

    /// Старые записи групп ключа не знают: читаем их как «выключено», иначе
    /// список групп потерялся бы при первом запуске новой сборки.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        color = try container.decode(GroupColor.self, forKey: .color)
        memberIDs = try container.decodeIfPresent([String].self, forKey: .memberIDs) ?? []
        sharesNetwork = try container.decodeIfPresent(Bool.self, forKey: .sharesNetwork) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, color, memberIDs, sharesNetwork
    }

    public func contains(_ serviceID: String) -> Bool {
        memberIDs.contains(serviceID)
    }

    /// Сеть, к которой подключаются участники. `nil` — общая сеть выключена.
    public var networkName: String? {
        GroupNetworkName.name(for: self)
    }
}

/// Ошибки правил групп: тексты видит пользователь в форме, поэтому они короткие
/// и называют виновника.
public enum ServiceGroupError: Error, Equatable, CustomStringConvertible, LocalizedMessageError {
    case emptyName
    case nameTaken(String)
    case groupNotFound

    /// Текст для человека: ключ и аргументы, слова выбирает приложение.
    public var message: LocalizedMessage {
        switch self {
        case .emptyName:
            return .text("group.error.empty.name")
        case .nameTaken(let name):
            return LocalizedMessage("group.error.name.taken", .text(name))
        case .groupNotFound:
            return .text("group.error.not.found")
        }
    }

    /// Машинная запись для журнала и отладки.
    public var description: String { message.logText }
}

/// Правила групп: проверка имени, цвет новой группы, состав.
///
/// Держим их чистыми функциями в ядре: их проверяет тест на Linux, а приложение
/// только показывает результат. Иначе правила цвета и состава жили бы в
/// iOS-коде и проверялись глазами.
public enum ServiceGroupRules {
    /// Больше сорока символов в заголовке блока всё равно не влезает.
    public static let maxNameLength = 40

    /// Проверяет имя и возвращает его без лишних пробелов.
    /// `ignoringID` — группа, которую сейчас правят: своё имя не конфликт.
    public static func validateName(
        _ raw: String,
        groups: [ServiceGroup],
        ignoringID: String? = nil
    ) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ServiceGroupError.emptyName }
        let limited = name.count > maxNameLength ? String(name.prefix(maxNameLength)) : name
        if let clash = groups.first(where: {
            $0.id != ignoringID && $0.name.compare(limited, options: .caseInsensitive) == .orderedSame
        }) {
            throw ServiceGroupError.nameTaken(clash.name)
        }
        return limited
    }

    /// Добавляет сервисы в группу, перенося их из других групп: сервис состоит не
    /// больше чем в одной группе. Повторное добавление уже состоящего участника
    /// ничего не меняет.
    public static func adding(
        _ serviceIDs: [String],
        to groupID: String,
        in groups: [ServiceGroup]
    ) throws -> [ServiceGroup] {
        guard let target = groups.first(where: { $0.id == groupID }) else {
            throw ServiceGroupError.groupNotFound
        }
        // Уже состоящие в группе не трогаем: повторное добавление не должно
        // переставлять участников, иначе порядок в блоке прыгал бы от каждого
        // нажатия «В группу».
        var fresh: [String] = []
        for serviceID in serviceIDs
        where !target.memberIDs.contains(serviceID) && !fresh.contains(serviceID) {
            fresh.append(serviceID)
        }
        var result = groups.map { group in
            var copy = group
            if group.id != groupID {
                copy.memberIDs.removeAll { fresh.contains($0) }
            }
            return copy
        }
        guard let index = result.firstIndex(where: { $0.id == groupID }) else {
            throw ServiceGroupError.groupNotFound
        }
        result[index].memberIDs.append(contentsOf: fresh)
        return result
    }

    /// Убирает сервисы из всех групп: карточка возвращается в общий список.
    /// Группа остаётся, даже если опустела, — как и после удаления сервиса.
    public static func removing(_ serviceIDs: [String], in groups: [ServiceGroup]) -> [ServiceGroup] {
        guard !serviceIDs.isEmpty else { return groups }
        let drop = Set(serviceIDs)
        return groups.map { group in
            var copy = group
            copy.memberIDs.removeAll { drop.contains($0) }
            return copy
        }
    }

    /// Сдвигает участника внутри группы: порядок в блоке — это порядок
    /// `memberIDs`, отдельного хранилища у него нет.
    public static func moving(
        _ serviceID: String,
        by steps: Int,
        in groupID: String,
        groups: [ServiceGroup]
    ) throws -> [ServiceGroup] {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else {
            throw ServiceGroupError.groupNotFound
        }
        var result = groups
        result[index].memberIDs = ServiceOrderRules.moved(result[index].memberIDs, id: serviceID, by: steps)
        return result
    }

    /// Убирает из групп сервисы, которых больше нет: иначе запуск группы
    /// показывал бы счётчик больше числа карточек. Пустая группа остаётся —
    /// пользователь мог удалить все сервисы и собирается добавить новые.
    public static func pruned(_ groups: [ServiceGroup], existingServiceIDs: Set<String>) -> [ServiceGroup] {
        groups.map { group in
            var copy = group
            copy.memberIDs = group.memberIDs.filter { existingServiceIDs.contains($0) }
            return copy
        }
    }
}
