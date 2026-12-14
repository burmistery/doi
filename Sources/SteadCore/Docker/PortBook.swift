// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Закреплённые за сервисами порты телефона — `ports.json`.
///
/// Номер за сервисом держится, потому что человек уже знает адрес: перезапуск
/// не должен менять ссылку. Но кэш не имеет права пережить удаление: раньше
/// сервис убирали из памяти, а файл оставался, и после перезапуска приложения
/// удалённый сервис продолжал «держать» свой порт (`t_b2002cb4`).
///
/// Поэтому любое изменение идёт через этот тип: он же отдаёт данные для файла,
/// так что «освободили в памяти, забыли в файле» больше невозможно — и это
/// проверено тестом.
public struct PortBook: Equatable, Sendable {
    /// Сервис → порт на телефоне.
    public private(set) var ports: [String: Int]

    public init(ports: [String: Int] = [:]) {
        self.ports = ports.filter { PortBook.isPublishable($0.value) }
    }

    /// Читает `ports.json`. Мусор не роняет приложение: запись ниже порога
    /// телефона (осталась от прежней версии) или вне диапазона отбрасывается.
    public init(jsonData: Data) throws {
        let stored = try JSONDecoder().decode([String: Int].self, from: jsonData)
        self.init(ports: stored)
    }

    /// Содержимое `ports.json` — та же форма, что и раньше: словарь сервис → порт.
    public func jsonData() throws -> Data {
        try JSONEncoder().encode(ports)
    }

    public func port(for serviceID: String) -> Int? { ports[serviceID] }

    /// Закрепляет номер за сервисом.
    public mutating func set(_ port: Int, for serviceID: String) {
        guard PortBook.isPublishable(port) else {
            ports[serviceID] = nil
            return
        }
        ports[serviceID] = port
    }

    /// Удаление сервиса освобождает его номер сразу — и в памяти, и в файле,
    /// который запишет вызывающий.
    public mutating func forget(serviceID: String) {
        ports[serviceID] = nil
    }

    /// Оставляет только порты существующих сервисов.
    ///
    /// Нужно для установок, где запись уже залипла: первый расчёт после
    /// обновления выбрасывает её сам, без «сбросить состояние».
    /// Возвращает `true`, если что-то изменилось (тогда файл надо переписать).
    @discardableResult
    public mutating func prune(knownServices: Set<String>) -> Bool {
        let before = ports
        ports = ports.filter { knownServices.contains($0.key) && PortBook.isPublishable($0.value) }
        return ports != before
    }

    /// Публиковать можно только номер не ниже порога телефона и в диапазоне.
    public static func isPublishable(_ port: Int) -> Bool {
        port >= PortPicker.deviceFloor && PortPicker.validPorts.contains(port)
    }
}
