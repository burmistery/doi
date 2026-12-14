// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import Security
import SteadCore

/// Локальный CA и сертификаты контейнеров: ключи — только в Keychain.
///
/// Сертификат собирает ядро (`LocalCertificate`), здесь — генерация ключей,
/// подпись и хранение. Закрытые ключи никогда не покидают Keychain: наружу
/// уходят только открытый ключ (для сборки сертификата) и сам сертификат — он
/// публичный по определению.
enum HttpsAuthority {
    static let caCommonName = "Stead Local CA"
    private static let caKeyTag = Data("dev.stead.local-ca.key".utf8)
    private static let caCertificateAccount = "dev.stead.local-ca.certificate"
    private static let leafNamesAccountPrefix = "dev.stead.local-leaf.names."

    struct Issued {
        let identity: SecIdentity
        let certificate: SecCertificate
        let names: LocalCertificate.Names
    }

    enum Failure: LocalizedError {
        case keychain(String, OSStatus)
        case crypto(String, OSStatus)
        case certificate
        case identity(OSStatus)
        case profile

        var errorDescription: String? {
            switch self {
            case let .keychain(step, status):
                // Имя записи в Keychain — технический адрес, не текст: он и
                // остаётся как есть.
                return "Keychain: \(step) (\(status))"
            case let .crypto(step, status):
                return L("https.failure.crypto", step, status)
            case .certificate:
                return L("https.failure.certificate")
            case let .identity(status):
                return L("https.failure.identity", status)
            case .profile:
                return L("https.failure.profile")
            }
        }
    }

    // MARK: - Сколько и чего

    /// Сколько сертификатов и имён выпущено — для экрана настроек.
    static func issuedNames(container: String) -> LocalCertificate.Names? {
        guard let data = load(account: leafNamesAccountPrefix + container) else { return nil }
        return try? JSONDecoder().decode(LocalCertificate.Names.self, from: data)
    }

    /// Корневой сертификат: создаётся один раз и живёт в Keychain.
    static func rootCertificateDER() throws -> Data {
        if let der = load(account: caCertificateAccount) { return der }
        let key = try privateKey(tag: caKeyTag)
        let der = try LocalCertificate.authority(
            publicKey: try publicKeyBytes(of: key),
            commonName: caCommonName,
            serial: randomSerial(),
            sign: { tbs in try sign(tbs, with: key) }
        )
        try store(der, account: caCertificateAccount)
        return der
    }

    /// Сертификат контейнера: перевыпускается, только если SAN перестали
    /// покрывать нужные имена.
    static func issue(container: String, names: LocalCertificate.Names) throws -> Issued {
        let caKey = try privateKey(tag: caKeyTag)
        _ = try rootCertificateDER()
        let stored = issuedNames(container: container)
        let leafTag = Data("dev.stead.local-leaf.\(container)".utf8)
        let leafAccount = "dev.stead.local-leaf.certificate.\(container)"

        let needsReissue = CertificateNames.needsReissue(stored: stored, required: names)
        var leafDER = needsReissue ? nil : load(account: leafAccount)
        let leafKey = try privateKey(tag: leafTag)
        if leafDER == nil {
            leafDER = try LocalCertificate.leaf(
                publicKey: try publicKeyBytes(of: leafKey),
                commonName: container,
                names: names,
                issuer: caCommonName,
                serial: randomSerial(),
                sign: { tbs in try sign(tbs, with: caKey) }
            )
            if let leafDER { try store(leafDER, account: leafAccount) }
            if let data = try? JSONEncoder().encode(names) {
                try store(data, account: leafNamesAccountPrefix + container)
            }
        }
        guard let leafDER,
              let leafCertificate = SecCertificateCreateWithData(nil, leafDER as CFData) else {
            throw Failure.certificate
        }
        let identity = try identity(label: leafTag, certificate: leafCertificate, keyTag: leafTag)
        return Issued(identity: identity, certificate: leafCertificate, names: names)
    }

    /// Профиль `.mobileconfig` с корневым сертификатом.
    static func profileData() throws -> Data {
        MobileConfig.rootCA(
            certificateDER: try rootCertificateDER(),
            name: caCommonName
        )
    }

    /// Создан ли уже корневой CA. Профиль без него собирать не из чего, а
    /// создавать его молча на экране установки нельзя — для этого есть кнопка
    /// «Создать сертификат».
    static func hasRootCertificate() -> Bool {
        load(account: caCertificateAccount) != nil
    }

    /// Доверяет ли система нашему CA — то есть установлен ли профиль и
    /// включено ли «Полное доверие».
    ///
    /// Прямого ответа «профиль установлен» у приложения нет: установленные
    /// профили видит только приложение «Настройки». Зато видно доверие к
    /// сертификату, и его оценки хватает на три состояния (`ProfileTrust`):
    /// проверка проходит — установлен и доверен; цепочка дошла до нашего корня,
    /// но доверие восстановимо только человеком (`recoverableTrustFailure`) —
    /// профиль установлен, «Полное доверие» выключено; цепочка не дошла до
    /// корня — профиля нет.
    static func trustEvaluation() -> TrustEvaluation {
        guard let der = load(account: caCertificateAccount),
              let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
            return .anchorMissing
        }
        let policy = SecPolicyCreateBasicX509()
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, policy, &trust) == errSecSuccess,
              let trust else {
            return .notChecked
        }
        var error: CFError?
        if SecTrustEvaluateWithError(trust, &error) {
            return .trusted
        }
        var result = SecTrustResultType.invalid
        guard SecTrustGetTrustResult(trust, &result) == errSecSuccess else {
            return .anchorMissing
        }
        return result == .recoverableTrustFailure ? .anchorPresent : .anchorMissing
    }

    /// Профиль файлом: `ShareLink` отдаёт его в «Файлы» или на другое устройство.
    static func writeProfile() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(MobileConfig.fileName)
        do {
            try profileData().write(to: url, options: .atomic)
        } catch {
            throw Failure.profile
        }
        return url
    }

    /// Забыть всё: CA и сертификаты. Профиль на телефоне после этого перестаёт
    /// действовать — сертификаты ему больше не соответствуют.
    static func forget() {
        let keys: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: caKeyTag,
        ]
        SecItemDelete(keys as CFDictionary)
        // Ключи контейнеров удаляем по префиксу тега: перечислить их заранее
        // нельзя, контейнеры появляются и исчезают.
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data("dev.stead.local-leaf.".utf8),
        ] as CFDictionary)
        for account in [caCertificateAccount] {
            SecItemDelete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "dev.stead.app",
                kSecAttrAccount as String: account,
            ] as CFDictionary)
        }
    }

    // MARK: - Keychain

    private static func privateKey(tag: Data) throws -> SecKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tag,
            kSecReturnRef as String: true,
        ]
        var item: CFTypeRef?
        let found = SecItemCopyMatching(query as CFDictionary, &item)
        if found == errSecSuccess, let item {
            // kSecReturnRef для kSecClassKey отдаёт SecKeyRef по контракту.
            return item as! SecKey
        }
        var error: Unmanaged<CFError>?
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag,
                kSecAttrLabel as String: tag,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ],
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw Failure.crypto(L("https.step.key.create"), code(of: error))
        }
        return key
    }

    /// Пара «ключ + сертификат» для TLS-сервера.
    ///
    /// `SecIdentityCreateWithCertificate` в iOS SDK нет, поэтому identity
    /// берётся из Keychain: ключ и сертификат лежат там с одной меткой, и
    /// система связывает их сама.
    private static func identity(label: Data, certificate: SecCertificate, keyTag: Data) throws -> SecIdentity {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: label,
            kSecReturnRef as String: true,
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let item {
            return item as! SecIdentity
        }
        // Пары нет: либо ключ создан без метки, либо сертификат новый и старый
        // сертификат с той же меткой надо заменить.
        _ = try privateKey(tag: keyTag)
        SecItemDelete([
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label,
        ] as CFDictionary)
        let add: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label,
            kSecValueRef as String: certificate,
        ]
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure.identity(status) }
        item = nil
        let again = SecItemCopyMatching(query as CFDictionary, &item)
        guard again == errSecSuccess, let item else { throw Failure.identity(again) }
        return item as! SecIdentity
    }

    private static func publicKeyBytes(of key: SecKey) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(key) else {
            throw Failure.crypto(L("https.step.public.key"), errSecParam)
        }
        var error: Unmanaged<CFError>?
        guard let data = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw Failure.crypto(L("https.step.public.key.export"), code(of: error))
        }
        return data
    }

    private static func sign(_ data: Data, with key: SecKey) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            key,
            .ecdsaSignatureMessageX962SHA256,
            data as CFData,
            &error
        ) as Data? else {
            throw Failure.crypto(L("https.step.sign"), code(of: error))
        }
        return signature
    }

    /// Код ошибки `CFError` — числом, чтобы его было видно в тексте отказа.
    private static func code(of error: Unmanaged<CFError>?) -> OSStatus {
        guard let error else { return -1 }
        return OSStatus(CFErrorGetCode(error.takeRetainedValue()))
    }

    private static func randomSerial() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        bytes[0] &= 0x7F
        if bytes.allSatisfy({ $0 == 0 }) { bytes[15] = 1 }
        return Data(bytes)
    }

    private static func store(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.stead.app",
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure.keychain(account, status) }
    }

    private static func load(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.stead.app",
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }
}
