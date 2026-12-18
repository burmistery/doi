// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation
import OCIKit
#if canImport(Security)
import Security
#endif

/// Сохранённый вход в реестр для списка в интерфейсе: без токена, только
/// маска последних знаков. Токен живёт в Keychain и в этот тип не попадает.
public struct RegistryAccount: Identifiable, Equatable, Sendable {
    /// Канонический хост реестра: `registry-1.docker.io`, `ghcr.io`,
    /// `10.0.0.5:5000`. Совпадает с account в Keychain.
    public let host: String
    public let login: String
    /// Маска токена: `••••1f2e` (или `••••` для короткого).
    public let maskedToken: String
    public let isDockerHub: Bool
    /// Включён ли для этого реестра явный http («Без TLS»).
    public let allowInsecure: Bool

    public var id: String { host }

    /// Как реестр называется на экране: Docker Hub показываем как `docker.io`.
    public var displayHost: String { isDockerHub ? "docker.io" : host }

    /// Подпись кнопки входа для этого реестра.
    public var signInTitle: String {
        isDockerHub ? "Войти в Docker Hub" : "Войти в реестр"
    }

    public init(
        host: String,
        login: String,
        maskedToken: String,
        isDockerHub: Bool,
        allowInsecure: Bool
    ) {
        self.host = host
        self.login = login
        self.maskedToken = maskedToken
        self.isDockerHub = isDockerHub
        self.allowInsecure = allowInsecure
    }
}

#if canImport(Security)

/// Ошибки работы с Keychain. Текст не содержит токен и годится для экрана.
public enum RegistryKeychainError: Error, LocalizedError, Equatable, Sendable {
    case invalidServer
    case missingLoginOrToken
    case keychain(status: Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidServer:
            return "Укажите адрес реестра: например ghcr.io или 10.0.0.5:5000"
        case .missingLoginOrToken:
            return "Укажите логин и токен (или пароль)"
        case .keychain(let status):
            return "Не удалось обратиться к связке ключей (код \(status))"
        }
    }
}

/// Учётные данные реестров в Keychain приложения.
///
/// Одна запись `kSecClassGenericPassword` на реестр: service
/// `dev.stead.app.registry`, account — канонический хост. В `kSecValueData`
/// лежит JSON `{login, token, allowInsecure}`; в списке наружу уходят только
/// логин и маска токена. Токен не пишется в журнал и не возвращается в UI.
public final class RegistryCredentialsKeychain: RegistryCredentialSource, @unchecked Sendable {
    public static let defaultService = "dev.stead.app.registry"

    private struct Payload: Codable {
        var login: String
        var token: String
        var allowInsecure: Bool
    }

    private let service: String

    public init(service: String = RegistryCredentialsKeychain.defaultService) {
        self.service = service
    }

    // MARK: - RegistryCredentialSource

    public func credentials(for registry: String) -> RegistryCredentials? {
        let host = RegistryCredentials.host(for: registry)
        guard let payload = read(account: host) else { return nil }
        return RegistryCredentials(
            server: host,
            login: payload.login,
            token: payload.token,
            allowInsecure: payload.allowInsecure
        )
    }

    // MARK: - Чтение и запись

    /// Все сохранённые входы для списка «Реестры»: Docker Hub первым,
    /// остальные по алфавиту. Токенов здесь нет — только маска.
    public func accounts() -> [RegistryAccount] {
        var query = baseQuery()
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            return []
        }
        var accounts: [RegistryAccount] = []
        for item in items {
            guard let host = item[kSecAttrAccount as String] as? String,
                  let data = item[kSecValueData as String] as? Data,
                  let payload = decode(data),
                  !host.isEmpty else { continue }
            accounts.append(
                RegistryAccount(
                    host: host,
                    login: payload.login,
                    maskedToken: RegistryCredentials.maskToken(payload.token),
                    isDockerHub: RegistryCredentials.isDockerHub(host),
                    allowInsecure: payload.allowInsecure
                )
            )
        }
        accounts.sort { lhs, rhs in
            if lhs.isDockerHub != rhs.isDockerHub { return lhs.isDockerHub }
            return lhs.host < rhs.host
        }
        return accounts
    }

    /// Сохраняет вход, заменяя прежний для того же реестра.
    public func save(_ credentials: RegistryCredentials) throws {
        let host = credentials.host
        guard RegistryCredentials.isValidServer(host) else {
            throw RegistryKeychainError.invalidServer
        }
        guard !credentials.login.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !credentials.token.isEmpty else {
            throw RegistryKeychainError.missingLoginOrToken
        }
        let payload = Payload(
            login: credentials.login,
            token: credentials.token,
            allowInsecure: credentials.allowInsecure
        )
        let data = try JSONEncoder().encode(payload)
        let query = baseQuery(account: host)
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: "Stead: \(host)",
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw RegistryKeychainError.keychain(status: updateStatus)
        }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrLabel as String] = "Stead: \(host)"
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw RegistryKeychainError.keychain(status: addStatus)
        }
    }

    /// Удаляет вход для реестра; отсутствие записи — не ошибка.
    public func remove(server: String) throws {
        let host = RegistryCredentials.host(for: server)
        let status = SecItemDelete(baseQuery(account: host) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw RegistryKeychainError.keychain(status: status)
        }
    }

    // MARK: - Внутреннее

    private func baseQuery(account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }
        return query
    }

    private func read(account: String) -> Payload? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return decode(data)
    }

    private func decode(_ data: Data) -> Payload? {
        try? JSONDecoder().decode(Payload.self, from: data)
    }
}

#endif
