// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

#if canImport(Darwin)
import Foundation
import Security
import SteadCore
import os

private let registryAuthLog = Logger(subsystem: "dev.stead.app", category: "registry-auth")

/// Учётные данные реестров — только в Keychain.
///
/// Токен Docker Hub (или пароль закрытого реестра) нельзя класть в файлы: они
/// читаются в интерфейсе, через `apps pull` и в отчётах. Keychain даёт доступ
/// лишь этому приложению и лишь на разблокированном устройстве.
/// В памяти живёт копия на время работы — для запросов к реестру.
enum RegistryCredentialsKeychain {
    /// Служба Keychain: один реестр — одна запись `сервер|логин`.
    static let service = "dev.stead.app.registry"

    static func load() -> [RegistryCredentials] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            if status != errSecItemNotFound {
                registryAuthLog.error("Keychain: чтение не удалось, код \(status)")
            }
            return []
        }
        return items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String,
                  let data = item[kSecValueData as String] as? Data,
                  let token = String(data: data, encoding: .utf8),
                  !token.isEmpty else { return nil }
            // `сервер|логин`: в самом адресе `|` не встречается.
            let parts = account.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
            return RegistryCredentials(server: String(parts[0]), login: String(parts[1]), token: token)
        }
    }

    /// Сохраняет (или заменяет) токен для реестра. В журнал уходит только
    /// замаскированная строка — сам токен не пишется никуда.
    static func store(_ credential: RegistryCredentials) throws {
        let account = "\(credential.host)|\(credential.login)"
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // Прежний токен того же реестра больше не нужен.
        SecItemDelete(base as CFDictionary)

        var item = base
        item[kSecValueData as String] = Data(credential.token.utf8)
        // Доступ после первой разблокировки и только на этом устройстве:
        // Keychain не переезжает в резервную копию другого телефона.
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw RegistryKeychainError(status: status)
        }
        registryAuthLog.notice("реестр \(credential.masked, privacy: .public): токен в Keychain")
    }

    static func remove(host: String, login: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "\(RegistryCredentials.host(for: host))|\(login)",
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func removeAll() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Отказ Keychain словами: код системы человеку ничего не говорит.
struct RegistryKeychainError: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        switch status {
        case errSecAuthFailed, errSecInteractionNotAllowed:
            return "Keychain не пустил: разблокируйте телефон и попробуйте снова"
        case errSecDuplicateItem:
            return "такой вход уже сохранён"
        default:
            return "Keychain ответил кодом \(status)"
        }
    }
}
#endif
