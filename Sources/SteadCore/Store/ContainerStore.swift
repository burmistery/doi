// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Запись о контейнере, которая живёт на iPhone, а не в госте.
///
/// Не кэш ответа демона, а свои данные приложения: id (когда движок его назвал),
/// имя, образ и сервис-владелец. Состояние процесса здесь намеренно не хранится:
/// его знает только `dockerd`, и записать «остановлен» вместо «неизвестно»
/// значило бы выдать догадку за факт.
public struct ContainerRecord: Codable, Equatable, Sendable, Identifiable {
    /// id docker, когда известен. `nil` — движок контейнер ещё не называл.
    public var id: String?
    /// Имя контейнера в docker — то, что видно в `docker ps`.
    public var name: String
    public var image: String
    /// Сервис, которому принадлежит контейнер (`ContainerOwnership` решает).
    public var serviceID: String?

    /// Ключ строки списка: пока id нет, имя — единственное, чем контейнер назван.
    public var identifier: String { id ?? "name:\(name)" }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case image
        case serviceID
    }

    public init(id: String? = nil, name: String, image: String, serviceID: String? = nil) {
        self.id = id
        self.name = name
        self.image = image
        self.serviceID = serviceID
    }
}

/// Хранилище записей о контейнерах: `containers.json` в каталоге `Store`.
///
/// Лежит рядом с `Guest/`, а не внутри: распаковка образа гостя заново не должна
/// стирать список контейнеров. Запись атомарна (`.atomic` пишет временный файл и
/// переименовывает его), поэтому обрыв посреди записи оставляет прежний файл
/// целым, а не половину нового.
public struct ContainerStore: Sendable {
    public static let fileName = "containers.json"

    public enum StoreError: Error, Equatable, CustomStringConvertible {
        /// Файл есть, но прочитать его не вышло: битый JSON или нет доступа.
        case unreadable(reason: String)
        /// Записать не удалось: нет места, нет прав, не удался rename.
        case unwritable(reason: String)

        public var description: String {
            switch self {
            case .unreadable(let reason):
                return "не удалось прочитать \(ContainerStore.fileName): \(reason)"
            case .unwritable(let reason):
                return "не удалось записать \(ContainerStore.fileName): \(reason)"
            }
        }
    }

    private let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

    /// Пустое хранилище — пустой список без ошибки: файла ещё нет, это не поломка.
    /// Битый файл — ошибка с текстом: молча вернуть пусто значит соврать, что
    /// записей не было.
    public func load() throws -> [ContainerRecord] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw StoreError.unreadable(reason: error.localizedDescription)
        }
        do {
            return try JSONDecoder().decode([ContainerRecord].self, from: data)
        } catch {
            throw StoreError.unreadable(reason: "\(error)")
        }
    }

    public func save(_ records: [ContainerRecord]) throws {
        let data: Data
        do {
            let encoder = JSONEncoder()
            // Отсортированные ключи и отступы: файл читается глазами и не даёт
            // ложных диффов между двумя записями одного и того же списка.
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            data = try encoder.encode(records)
        } catch {
            throw StoreError.unwritable(reason: "\(error)")
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            throw StoreError.unwritable(reason: error.localizedDescription)
        }
    }
}

/// Что можно честно сказать о состоянии контейнера на экране.
///
/// Не `ContainerStatus`, потому что «неизвестно» — не значение словаря docker, а
/// отсутствие подтверждения: приложение не имеет права придумывать состояние
/// процесса, которого не видит.
public enum ContainerRowState: Equatable, Sendable {
    /// Подтверждено ответом демона.
    case known(ContainerStatus)
    /// Движок не отвечал: состояния не знает никто, кроме гостя.
    case unknown

    public var status: ContainerStatus? {
        switch self {
        case .known(let status): return status
        case .unknown: return nil
        }
    }

    public var isRunning: Bool { status?.isRunning ?? false }
}

/// Строка списка контейнеров: то, что видно на вкладке «Контейнеры».
public struct ContainerRow: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var image: String
    public var serviceID: String?
    public var state: ContainerRowState

    public init(
        id: String,
        name: String,
        image: String,
        serviceID: String? = nil,
        state: ContainerRowState
    ) {
        self.id = id
        self.name = name
        self.image = image
        self.serviceID = serviceID
        self.state = state
    }

    /// id контейнера, если движок его называл. У записи без id его нет.
    public var containerID: String? { id.hasPrefix("name:") ? nil : id }
}

/// Список контейнеров из хранилища на iPhone и ответа движка.
///
/// Список всегда строится из своих записей — движок его только уточняет, поэтому
/// вкладка не пустеет и не ждёт загрузки среды. Состояние честное: пока среда не
/// готова, его не знает никто, и каждая строка говорит «неизвестно».
public enum ContainerList {
    /// Пояснение одной строкой, когда движок не запущен.
    public static let engineStoppedNote = "Docker не запущен — состояние неизвестно"

    /// Строка-пояснение для вкладки. Пока среда поднимается, у экрана уже есть
    /// своя строка про загрузку, и второй текст ничего не добавляет.
    public static func note(engine: EngineState) -> String? {
        switch engine {
        case .stopped, .failed: return engineStoppedNote
        case .preparing, .booting, .ready, .paused: return nil
        }
    }

    /// Строки вкладки: свои записи плюс всё, что демон перечислил прямо сейчас.
    ///
    /// - Пока среда готова и `live` есть, список и состояние берутся из ответа
    ///   демона, а своя запись даёт только владельца (`serviceID`).
    /// - Иначе строки строятся из хранилища, все состояния — «неизвестно»:
    ///   контейнер живёт в госте, и без `dockerd` о нём нечего утверждать.
    public static func rows(
        stored: [ContainerRecord],
        live: [ContainerSummary]?,
        engine: EngineState
    ) -> [ContainerRow] {
        if engine == .ready, let live {
            // Имя — ключ, по которому своя запись находит контейнер, названный
            // демоном: id мог появиться уже после того, как запись создана.
            var storedByName: [String: ContainerRecord] = [:]
            var storedByID: [String: ContainerRecord] = [:]
            for record in stored {
                storedByName[record.name] = record
                if let id = record.id { storedByID[id] = record }
            }
            return live.map { container in
                let name = container.displayName
                let record = storedByID[container.id] ?? storedByName[name]
                return ContainerRow(
                    id: container.id,
                    name: name,
                    image: container.image.isEmpty ? (record?.image ?? "") : container.image,
                    serviceID: record?.serviceID,
                    state: .known(container.state)
                )
            }
        }
        return stored.map { record in
            ContainerRow(
                id: record.identifier,
                name: record.name,
                image: record.image,
                serviceID: record.serviceID,
                state: .unknown
            )
        }
    }
}
