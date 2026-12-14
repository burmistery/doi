// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import os
import SteadCore

/// Пользовательский порядок карточек на диске: `service-order.json` рядом с
/// группами и пользовательскими сервисами.
///
/// Отдельный файл, а не поле сервиса: порядок — свойство списка, а не сервиса.
/// Удалили сервис — его id остался в файле и просто не нашёлся при расстановке
/// (`ServiceOrderRules.arranging`), список от этого не поедет. Битый файл не
/// мешает запуску: ошибка разбора даёт заводской порядок и запись в журнал — как
/// у `ServiceGroupStore`.
enum ServiceOrderStore {
    private static let log = Logger(subsystem: "dev.stead.app", category: "order")
    private static let fileName = "service-order.json"

    static func fileURL() -> URL? {
        GuestImage.guestDirectory()?.appendingPathComponent(fileName)
    }

    static func load() -> ServiceOrder {
        guard let url = fileURL() else { return .automatic }
        guard FileManager.default.fileExists(atPath: url.path) else { return .automatic }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(ServiceOrder.self, from: data)
        } catch {
            log.error("не удалось прочитать \(fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .automatic
        }
    }

    @discardableResult
    static func save(_ order: ServiceOrder) -> Bool {
        guard let url = fileURL() else { return false }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(order)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            log.error("не удалось записать \(fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
