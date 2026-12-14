// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class DevicePresenceTests: XCTestCase {
    func testWiFiRouteIsShareable() {
        let presence = DevicePresence(routes: [
            NetworkRoute(interface: "en0", address: "192.168.1.7"),
        ])
        XCTAssertEqual(presence.wifiAddress, "192.168.1.7")
        XCTAssertEqual(presence.shareableAddress, "192.168.1.7")
        XCTAssertTrue(presence.canBeReached)
        XCTAssertTrue(presence.hasWiFi)
        XCTAssertNil(presence.cellularAddress)
    }

    func testCellularOnlyIsNotShareable() {
        let presence = DevicePresence(routes: [
            NetworkRoute(interface: "pdp_ip0", address: "100.94.115.183"),
        ])
        XCTAssertNil(presence.wifiAddress)
        XCTAssertEqual(presence.cellularAddress, "100.94.115.183")
        XCTAssertNil(presence.shareableAddress)
        XCTAssertFalse(presence.canBeReached)
    }

    func testWiFiWinsOverCellular() {
        let presence = DevicePresence(routes: [
            NetworkRoute(interface: "pdp_ip0", address: "100.94.115.183"),
            NetworkRoute(interface: "en0", address: "192.168.1.7"),
        ])
        XCTAssertEqual(presence.shareableAddress, "192.168.1.7")
        XCTAssertTrue(presence.canBeReached)
    }

    func testTunnelsAndLoopbackAreNotRoutes() {
        let presence = DevicePresence(routes: [
            NetworkRoute(interface: "lo0", address: "127.0.0.1"),
            NetworkRoute(interface: "en0", address: "169.254.3.2"),
            NetworkRoute(interface: "utun3", address: "10.8.0.2"),
        ])
        XCTAssertTrue(presence.routes.isEmpty)
        XCTAssertFalse(presence.canBeReached)
    }
}

final class BonjourRecordTests: XCTestCase {
    func testInstanceNameAndServiceType() {
        let record = BonjourRecord(deviceName: "iPhone vburmistrov", version: "0.1.0", ports: [])
        XCTAssertEqual(record.instanceName, "Stead — iPhone vburmistrov")
        XCTAssertEqual(BonjourRecord.serviceType, "_stead._tcp")
        XCTAssertEqual(BonjourRecord.domain, "local.")
    }

    func testEmptyDeviceNameFallsBackToStead() {
        XCTAssertEqual(BonjourRecord.instanceName(deviceName: "   "), "Stead")
    }

    func testLongNameIsCutToSixtyThreeBytes() {
        let long = String(repeating: "я", count: 80)
        let name = BonjourRecord.instanceName(deviceName: long)
        XCTAssertLessThanOrEqual(name.utf8.count, 63)
        // Обрезка по границе символа: «я» — 2 байта, префикс «Stead — » — 10,
        // значит в лимит 63 попадает ровно 26 букв.
        XCTAssertEqual(name, "Stead — " + String(repeating: "я", count: 26))
    }

    func testTXTRecordsCarryVersionAndPorts() {
        let record = BonjourRecord(
            deviceName: "iPhone vburmistrov",
            version: "0.1.0",
            ports: [
                .init(name: "memos", port: 1024),
                .init(name: "code-server", port: 1025),
            ]
        )
        XCTAssertEqual(record.txt["version"], "0.1.0")
        XCTAssertEqual(record.txt["ports"], "code-server:1025,memos:1024")
        XCTAssertEqual(record.port, 1025)
    }

    func testPortNameIsSafeForTXT() {
        XCTAssertEqual(BonjourRecord.portName("Memos UI"), "memos-ui")
        XCTAssertEqual(BonjourRecord.portName("code-server"), "code-server")
        XCTAssertEqual(BonjourRecord.portName("магазин"), "service")
        XCTAssertEqual(BonjourRecord.portName("a,,b"), "a-b")
    }

    func testTXTDataIsLengthPrefixed() {
        let record = BonjourRecord(deviceName: "iPhone", version: "1.2.3", ports: [])
        let data = record.txtData
        XCTAssertEqual(Int(data[data.startIndex]), 13)
        XCTAssertEqual(String(decoding: data.dropFirst(), as: UTF8.self), "version=1.2.3")
    }

    func testNoPortsGivesDiscardPortAndNoPortsTXT() {
        let record = BonjourRecord(deviceName: "iPhone", version: "", ports: [])
        XCTAssertEqual(record.port, 9)
        XCTAssertNil(record.txt["ports"])
        XCTAssertNil(record.txt["version"])
        XCTAssertTrue(record.txtData.isEmpty)
    }
}

final class OpenElsewhereTests: XCTestCase {
    /// Текст сообщения ядра по-русски: ядро отдаёт ключ и аргументы, слова
    /// выбирает приложение.
    private func ru(_ message: LocalizedMessage) -> String {
        message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }
    private let wifi = DevicePresence(routes: [NetworkRoute(interface: "en0", address: "192.168.1.7")])
    private let cellular = DevicePresence(routes: [NetworkRoute(interface: "pdp_ip0", address: "100.94.115.183")])

    func testAppleWiFiGivesURLAndQR() {
        let model = OpenElsewhere(port: 1024, presence: wifi, deviceName: "iPhone vburmistrov")
        XCTAssertEqual(model.qrCode, "http://192.168.1.7:1024")
        XCTAssertEqual(model.address, "http://192.168.1.7:1024")
        XCTAssertEqual(model.localURL, "http://127.0.0.1:1024")
        XCTAssertNil(model.localHostURL)
        XCTAssertTrue(model.isLive)
        XCTAssertEqual(model.bonjourName, "Stead — iPhone vburmistrov")
    }

    func testResolvedLocalHostIsOfferedAsSecondAddress() {
        let model = OpenElsewhere(
            port: 1024,
            presence: wifi,
            deviceName: "iPhone vburmistrov",
            localHost: "iPhone-vburmistrov.local"
        )
        XCTAssertEqual(model.localHostURL, "http://iPhone-vburmistrov.local:1024")
    }

    /// Мобильная сеть — не повод убирать QR: код показывается, а рядом честное
    /// предупреждение, что адрес оператора другим устройствам обычно не виден.
    func testCellularKeepsQRWithAWarning() {
        let model = OpenElsewhere(port: 1024, presence: cellular, deviceName: "iPhone vburmistrov")
        XCTAssertEqual(model.qrCode, "http://100.94.115.183:1024")
        XCTAssertEqual(model.warning.key, "endpoint.warning.cellular")
        XCTAssertTrue(ru(model.warning).contains("точку доступа"))
        // Адрес для других — не loopback.
        XCTAssertFalse(model.address.contains("127.0.0.1"))
    }

    /// Сети нет вовсе, но адрес был — QR остаётся с последним известным.
    func testNoNetworkKeepsQRWithTheLastKnownAddress() {
        let model = OpenElsewhere(
            port: 1024,
            presence: .none,
            deviceName: "iPhone vburmistrov",
            lastKnown: [NetworkRoute(interface: "en0", address: "192.168.1.7")]
        )
        XCTAssertEqual(model.qrCode, "http://192.168.1.7:1024")
        XCTAssertEqual(model.warning.key, "endpoint.warning.remembered")
        XCTAssertFalse(model.isLive)
    }

    /// Сети не было никогда: показывать нечего — и модель говорит почему.
    func testNoNetworkAndNoHistoryHasNoQR() {
        let model = OpenElsewhere(port: 1024, presence: .none, deviceName: "iPhone vburmistrov")
        XCTAssertNil(model.qrCode)
        XCTAssertEqual(model.warning.key, "endpoint.warning.none")
        XCTAssertEqual(model.address, "http://127.0.0.1:1024")
    }

    func testHintNamesBonjourInstance() {
        let hint = ru(OpenElsewhere.hint(deviceName: "iPhone vburmistrov"))
        XCTAssertTrue(hint.contains("Stead — iPhone vburmistrov"))
        XCTAssertTrue(hint.contains("Bonjour"))
    }

    func testLocalHostNameFromDeviceName() {
        XCTAssertEqual(
            OpenElsewhere.localHostName(deviceName: "iPhone vburmistrov"),
            "iPhone-vburmistrov.local"
        )
        XCTAssertEqual(OpenElsewhere.localHostName(deviceName: "  "), nil)
        XCTAssertEqual(OpenElsewhere.localHostName(deviceName: "Магазин"), nil)
    }

    func testHowToHasThreeSteps() {
        let steps = OpenElsewhere.steps(
            address: "http://192.168.1.7:1024",
            deviceName: "iPhone vburmistrov"
        )
        XCTAssertEqual(steps.count, 3)
        XCTAssertEqual(ru(steps[0].title), "Одна сеть")
        XCTAssertTrue(ru(steps[1].detail).contains("http://192.168.1.7:1024"))
        XCTAssertTrue(ru(steps[2].detail).contains("Stead — iPhone vburmistrov"))
    }
}
