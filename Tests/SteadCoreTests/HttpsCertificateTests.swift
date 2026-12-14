// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Минимальный разбор DER: тест обязан читать то, что получилось, а не
/// верить, что «байты похожи на сертификат».
private struct TLV {
    let tag: UInt8
    let content: Data
    let total: Int

    static func read(_ data: Data, at offset: Int = 0) -> TLV? {
        let bytes = [UInt8](data)
        guard offset + 2 <= bytes.count else { return nil }
        let tag = bytes[offset]
        var cursor = offset + 1
        var length = Int(bytes[cursor])
        cursor += 1
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count > 0, count <= 4, cursor + count <= bytes.count else { return nil }
            length = 0
            for _ in 0..<count {
                length = length << 8 | Int(bytes[cursor])
                cursor += 1
            }
        }
        guard cursor + length <= bytes.count else { return nil }
        return TLV(tag: tag, content: Data(bytes[cursor..<cursor + length]), total: cursor + length - offset)
    }

    /// Дети составного значения.
    var children: [TLV] {
        var result: [TLV] = []
        var offset = 0
        while offset < content.count, let child = TLV.read(content, at: offset) {
            result.append(child)
            offset += child.total
        }
        return result
    }

    /// Узлы с тегом на любой глубине (нужны, когда важны дети, а не байты).
    func nodes(tag wanted: UInt8) -> [TLV] {
        var result: [TLV] = []
        for child in children {
            if child.tag == wanted { result.append(child) }
            if child.tag & 0x20 != 0 || [0x30, 0x04, 0xA0, 0xA3].contains(child.tag) {
                result.append(contentsOf: child.nodes(tag: wanted))
            }
        }
        return result
    }

    /// Значение расширения по OID: X.509 хранит его в OCTET STRING.
    func extensionValue(oid: [UInt8]) -> Data? {
        guard let ext = nodes(tag: 0x30).first(where: { node in
            node.children.contains { $0.tag == 0x06 && [UInt8]($0.content) == oid }
        }) else { return nil }
        return ext.children.last { $0.tag == 0x04 }?.content
    }
}

final class LocalCertificateTests: XCTestCase {
    private let publicKey = Data([0x04] + Array(repeating: 0x11, count: 32) + Array(repeating: 0x22, count: 32))
    private let caPublicKey = Data([0x04] + Array(repeating: 0x33, count: 32) + Array(repeating: 0x44, count: 32))

    /// Подпись «как из Security»: 64 сырых байта, не DER.
    private func rawSignature(_ data: Data) -> Data {
        Data(repeating: 0xAB, count: 64)
    }

    private func makeAuthority() throws -> Data {
        try LocalCertificate.authority(
            publicKey: caPublicKey,
            commonName: "Stead Local CA",
            serial: Data([0x01]),
            notBefore: Date(timeIntervalSince1970: 1_800_000_000),
            sign: rawSignature
        )
    }

    func testAuthorityIsCertificateWithCAFlag() throws {
        let der = try makeAuthority()
        let outer = try XCTUnwrap(TLV.read(der))
        XCTAssertEqual(outer.tag, 0x30)
        XCTAssertEqual(outer.total, der.count, "внешняя длина обязана покрыть весь сертификат")

        let parts = outer.children
        XCTAssertEqual(parts.count, 3, "сертификат — TBS, алгоритм, подпись")
        let tbs = parts[0]
        XCTAssertEqual(tbs.tag, 0x30)
        // Версия v3 лежит первым элементом в [0].
        XCTAssertEqual(tbs.children.first?.tag, 0xA0)

        // Подпись — BIT STRING с DER-последовательностью внутри.
        XCTAssertEqual(parts[2].tag, 0x03)
        XCTAssertEqual(parts[2].content.first, 0x00, "неиспользованных бит нет")
        let signature = parts[2].content.dropFirst()
        XCTAssertEqual(TLV.read(Data(signature))?.tag, 0x30, "ECDSA-Sig-Value — DER")

        // BasicConstraints с CA:TRUE.
        let basic = try XCTUnwrap(outer.extensionValue(oid: [0x55, 0x1D, 0x13]))
        let inner = try XCTUnwrap(TLV.read(basic))
        XCTAssertTrue(inner.children.contains { $0.tag == 0x01 && $0.content.first == 0xFF },
                      "CA обязан быть TRUE")
    }

    func testLeafHasSANForAllNames() throws {
        let names = CertificateNames.names(deviceName: "Ivan iPhone", address: "192.168.1.7")
        let der = try LocalCertificate.leaf(
            publicKey: publicKey,
            commonName: "memos",
            names: names,
            issuer: "Stead Local CA",
            serial: Data([0x02]),
            notBefore: Date(timeIntervalSince1970: 1_800_000_000),
            sign: rawSignature
        )
        let outer = try XCTUnwrap(TLV.read(der))
        let san = try XCTUnwrap(outer.extensionValue(oid: [0x55, 0x1D, 0x11]), "SAN обязан быть")
        let sanNode = try XCTUnwrap(TLV.read(san))
        let dns = sanNode.children.filter { $0.tag == 0x82 }
            .map { String(decoding: $0.content, as: UTF8.self) }
        XCTAssertEqual(dns, ["ivan-iphone.local", "localhost"])
        let addresses = sanNode.children.filter { $0.tag == 0x87 }.map(\.content)
        XCTAssertEqual(addresses, [Data([127, 0, 0, 1]), Data([192, 168, 1, 7])])
    }

    func testLeafWithoutNetworkStillCoversLoopback() throws {
        let names = CertificateNames.names(deviceName: nil, address: nil)
        XCTAssertEqual(names.dns, ["localhost"])
        XCTAssertEqual(names.addresses, ["127.0.0.1"])
    }

    func testEcdsaSignatureKeepsDERAndWrapsRaw() {
        let already = Data([0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x02])
        XCTAssertEqual(LocalCertificate.ecdsaSignature(already), already)

        let raw = Data(repeating: 0x7F, count: 64)
        let wrapped = LocalCertificate.ecdsaSignature(raw)
        let tlv = TLV.read(wrapped)
        XCTAssertEqual(tlv?.tag, 0x30)
        XCTAssertEqual(tlv?.children.count, 2)
        XCTAssertEqual(tlv?.children.first?.tag, 0x02)
    }

    func testCertificateNamesSanitize() {
        XCTAssertEqual(CertificateNames.sanitize("  Ivan iPhone "), "ivan-iphone")
        XCTAssertEqual(CertificateNames.sanitize("Стефан"), nil, "кириллица в DNS-имя не годится")
        XCTAssertEqual(CertificateNames.sanitize("--a--"), "a")
        XCTAssertEqual(CertificateNames.localName(deviceName: "Stead Phone"), "stead-phone.local")
    }

    func testIPv4Validation() {
        XCTAssertTrue(CertificateNames.isIPv4("192.168.0.1"))
        XCTAssertFalse(CertificateNames.isIPv4("192.168.0"))
        XCTAssertFalse(CertificateNames.isIPv4("192.168.0.256"))
        XCTAssertFalse(CertificateNames.isIPv4("192.168.0.01"))
        XCTAssertFalse(CertificateNames.isIPv4("192.168.0.1.5"))
        XCTAssertFalse(CertificateNames.isIPv4("phone.local"))
    }

    func testReissueWhenRequiredNameMissing() {
        let loopback = CertificateNames.names(deviceName: nil, address: nil)
        let withAddress = CertificateNames.names(deviceName: "Stead", address: "10.0.0.1")
        XCTAssertTrue(CertificateNames.needsReissue(stored: nil, required: loopback))
        XCTAssertFalse(CertificateNames.needsReissue(stored: withAddress, required: loopback),
                       "потеря IP не повод перевыпускать")
        XCTAssertTrue(CertificateNames.needsReissue(stored: loopback, required: withAddress),
                      "новый IP требует нового SAN")
    }
}

final class MobileConfigTests: XCTestCase {
    func testProfileCarriesRootCertificate() {
        let der = Data([0x30, 0x03, 0x02, 0x01, 0x2A])
        let xml = MobileConfig.rootCA(
            certificateDER: der,
            name: "Stead Local CA",
            uuids: { ["11111111-1111-1111-1111-111111111111",
                      "22222222-2222-2222-2222-222222222222"] }
        )
        let text = String(decoding: xml, as: UTF8.self)
        XCTAssertTrue(text.contains("<string>com.apple.security.root</string>"))
        XCTAssertTrue(text.contains(der.base64EncodedString()), "сертификат внутри профиля")
        XCTAssertTrue(text.contains("11111111-1111-1111-1111-111111111111"))
        XCTAssertTrue(text.contains("22222222-2222-2222-2222-222222222222"))
        XCTAssertTrue(text.contains("<string>Configuration</string>"))
        XCTAssertTrue(text.hasPrefix("<?xml version=\"1.0\""))
    }

    func testProfileEscapesUserText() {
        let xml = MobileConfig.rootCA(
            certificateDER: Data([0x00]),
            name: "A & B <c>",
            uuids: { ["a", "b"] }
        )
        let text = String(decoding: xml, as: UTF8.self)
        XCTAssertTrue(text.contains("A &amp; B &lt;c&gt;"))
        XCTAssertFalse(text.contains("A & B <c>"))
    }
}

final class HttpsModeTests: XCTestCase {
    func testPortMirrorsHttpPort() {
        XCTAssertEqual(HttpsMode.httpsPort(for: 8080, taken: []), 28_080)
        XCTAssertEqual(HttpsMode.httpsPort(for: 3000, taken: []), 23_000)
    }

    func testPortSkipsTakenNumber() {
        XCTAssertEqual(HttpsMode.httpsPort(for: 8080, taken: [28_080]), 40_000)
    }

    func testPortFallbackWhenMirrorOutOfRange() {
        // 50000 + 20000 = 70000: за пределом диапазона.
        XCTAssertEqual(HttpsMode.httpsPort(for: 50_000, taken: []), 40_000)
        XCTAssertEqual(HttpsMode.httpsPort(for: 50_000, taken: [40_000]), 40_001)
    }

    func testPortNilWhenEverythingBusy() {
        let taken = Set(40_000...(40_000 + HttpsMode.searchSpan))
        XCTAssertNil(HttpsMode.httpsPort(for: 50_000, taken: taken))
        XCTAssertNil(HttpsMode.httpsPort(for: 0, taken: []))
        XCTAssertNil(HttpsMode.httpsPort(for: 70_000, taken: []))
    }

    func testAddresses() {
        XCTAssertEqual(HttpsMode.loopback(port: 28_080), "https://127.0.0.1:28080")
        XCTAssertEqual(HttpsMode.external(port: 28_080, host: "192.168.1.7"),
                       "https://192.168.1.7:28080")
        XCTAssertEqual(HttpsMode.external(port: 28_080, host: nil), "https://127.0.0.1:28080")
    }

    func testProbeMapping() {
        XCTAssertEqual(HttpsMode.probe(errorCode: nil), .trusted)
        XCTAssertEqual(HttpsMode.probe(errorCode: -1202), .certificateUntrusted)
        XCTAssertEqual(HttpsMode.probe(errorCode: -1004), .proxyDown)
        XCTAssertEqual(HttpsMode.probe(errorCode: -42), .failed(code: -42))
    }

    /// Текст сообщения ядра по-русски: ядро отдаёт ключ и аргументы, слова
    /// выбирает приложение.
    private func ru(_ message: LocalizedMessage) -> String {
        message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    func testGuidanceExplainsWhatToDo() throws {
        XCTAssertNil(HttpsMode.guidance(.trusted))
        let untrusted = ru(try XCTUnwrap(HttpsMode.guidance(.certificateUntrusted)))
        XCTAssertTrue(untrusted.contains("Полное доверие"))
        XCTAssertTrue(untrusted.contains("профиль"))
        let down = ru(try XCTUnwrap(HttpsMode.guidance(.proxyDown)))
        XCTAssertTrue(down.contains("контейнер запущен"))
    }

    func testHonestTextAndSteps() {
        XCTAssertTrue(ru(HttpsMode.honestyText).contains("только для ваших контейнеров"))
        XCTAssertEqual(HttpsMode.installSteps.count, 3)
        XCTAssertTrue(ru(HttpsMode.otherDeviceText).contains("этот же профиль"))
    }
}
