// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что приложение отдаёт наружу, когда карточку перетаскивают в другое
/// приложение (или жмут «Поделиться»).
///
/// Полезная нагрузка — адрес сервиса для другого устройства, тот же, что
/// показывают в настройках: `http://<ip-телефона>:<порт>`. Правило простое:
/// адрес отдаём только когда он имеет смысл снаружи. Loopback другому
/// приложению на том же телефоне не нужен, а на другом устройстве бесполезен,
/// поэтому без сети нагрузки нет — карточка просто не тянется.
///
/// Разбор адреса — здесь, в ядре: правило «что уходит наружу» проверяется
/// тестом на Linux, а приложение только собирает из строки `NSItemProvider`.
public enum ServiceShare {
    /// Тип нагрузки для текстовых полей: то, что вставляется в «Заметки»,
    /// мессенджер и поле ввода как обычный текст.
    public static let textTypeIdentifier = "public.plain-text"

    /// Адрес для перетаскивания. `nil` — отдавать нечего.
    ///
    /// `host` — адрес телефона в сети (его даёт `LocalNetwork.address()`);
    /// `port` — опубликованный порт сервиса. Порт вне диапазона 1…65535 не
    /// бывает настоящим — такой адрес не отдаём, а не отдаём «как есть».
    public static func address(port: Int?, host: String?) -> String? {
        guard let port, (1...65535).contains(port) else { return nil }
        guard let host = host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            return nil
        }
        return ServiceAddress.external(port: port, host: host)
    }
}
