// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Профиль `.mobileconfig` с корневым сертификатом Stead.
///
/// iOS не доверяет локальному CA, пока пользователь сам не установит профиль
/// и не включит «Полное доверие» — обойти это нельзя. Значит приложение
/// обязано отдать профиль файлом, а не обещать «HTTPS сразу».
public enum MobileConfig {
    /// Идентификатор профиля: постоянный, чтобы повторная установка заменяла
    /// старый профиль, а не плодила копии.
    public static let identifier = "dev.stead.app.local-ca"

    /// Имя файла, которое увидит пользователь.
    public static let fileName = "stead-local-ca.mobileconfig"

    public static let displayName = "Stead: локальный сертификат"

    /// Текст профиля: то же честное объяснение, что и на экране.
    public static let description = """
    Корневой сертификат Stead. Он нужен только для https-адресов контейнеров \
    на этом устройстве. После установки включите «Полное доверие» в настройках \
    профиля, иначе Safari продолжит ругаться на сертификат.
    """

    /// XML профиля с сертификатом CA внутри.
    ///
    /// - Parameters:
    ///   - certificateDER: DER корневого сертификата.
    ///   - name: имя CA (то же, что в Common Name сертификата).
    ///   - uuids: два UUID профиля и полезной нагрузки; в тестах задаются явно.
    public static func rootCA(
        certificateDER: Data,
        name: String,
        organization: String = "Stead",
        uuids: () -> [String] = { [UUID().uuidString, UUID().uuidString] }
    ) -> Data {
        let ids = uuids()
        let profileUUID = ids.first ?? UUID().uuidString
        let payloadUUID = ids.count > 1 ? ids[1] : UUID().uuidString
        let base64 = certificateDER.base64EncodedString()
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>PayloadContent</key>
            <array>
                <dict>
                    <key>PayloadCertificateFileName</key>
                    <string>stead-local-ca.cer</string>
                    <key>PayloadContent</key>
                    <data>\(base64)</data>
                    <key>PayloadDescription</key>
                    <string>\(escape(description))</string>
                    <key>PayloadDisplayName</key>
                    <string>\(escape(name))</string>
                    <key>PayloadIdentifier</key>
                    <string>\(identifier).certificate</string>
                    <key>PayloadType</key>
                    <string>com.apple.security.root</string>
                    <key>PayloadUUID</key>
                    <string>\(payloadUUID)</string>
                    <key>PayloadVersion</key>
                    <integer>1</integer>
                </dict>
            </array>
            <key>PayloadDescription</key>
            <string>\(escape(description))</string>
            <key>PayloadDisplayName</key>
            <string>\(escape(displayName))</string>
            <key>PayloadIdentifier</key>
            <string>\(identifier)</string>
            <key>PayloadOrganization</key>
            <string>\(escape(organization))</string>
            <key>PayloadRemovalDisallowed</key>
            <false/>
            <key>PayloadType</key>
            <string>Configuration</string>
            <key>PayloadUUID</key>
            <string>\(profileUUID)</string>
            <key>PayloadVersion</key>
            <integer>1</integer>
        </dict>
        </plist>

        """
        return Data(xml.utf8)
    }

    /// Экранирование для XML: имена приходят от пользователя.
    static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
