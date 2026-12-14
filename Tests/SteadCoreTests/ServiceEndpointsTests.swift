// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Правило адресов: одно место, из которого берут адрес все три кнопки —
/// «открыть в браузере», «поделиться» и QR.
final class ServiceEndpointsTests: XCTestCase {
    private let port = 8080

    private func ru(_ message: LocalizedMessage) -> String {
        message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    private func routes(_ pairs: [(String, String)]) -> [NetworkRoute] {
        pairs.map { NetworkRoute(interface: $0.0, address: $0.1) }
    }

    private func endpoints(_ pairs: [(String, String)], lastKnown: [(String, String)] = []) -> ServiceEndpoints {
        ServiceEndpoints.make(port: port, routes: routes(pairs), lastKnown: routes(lastKnown))
    }

    // MARK: - Выбор адреса по виду сети

    func testWiFiIsTheAddressForOtherDevices() {
        let endpoints = endpoints([("en0", "192.168.1.7")])
        XCTAssertEqual(endpoints.localURL, "http://127.0.0.1:8080")
        XCTAssertEqual(endpoints.shareURL, "http://192.168.1.7:8080")
        XCTAssertEqual(endpoints.share?.kind, .wifi)
        XCTAssertEqual(endpoints.source, .current)
        XCTAssertTrue(endpoints.isLive)
    }

    func testCellularAddressIsSharedButWithAWarning() {
        let endpoints = endpoints([("pdp_ip0", "100.94.115.183")])
        XCTAssertEqual(endpoints.shareURL, "http://100.94.115.183:8080")
        XCTAssertEqual(endpoints.share?.kind, .cellular)
        XCTAssertEqual(endpoints.guidance.key, "endpoint.warning.cellular")
        XCTAssertTrue(ru(endpoints.guidance).contains("точку доступа"))
    }

    func testHotspotAddressIsUsedWhenThereIsNoWiFi() {
        let endpoints = endpoints([("bridge100", "172.20.10.1")])
        XCTAssertEqual(endpoints.shareURL, "http://172.20.10.1:8080")
        XCTAssertEqual(endpoints.share?.kind, .hotspot)
        XCTAssertEqual(endpoints.guidance.key, "endpoint.hint.same.network")
    }

    func testWiFiWinsOverHotspotAndCellularAndAllAreListed() {
        let endpoints = endpoints([
            ("pdp_ip0", "100.94.115.183"),
            ("bridge100", "172.20.10.1"),
            ("en0", "192.168.1.7"),
        ])
        XCTAssertEqual(endpoints.shareURL, "http://192.168.1.7:8080")
        // В подробностях — все адреса, по приоритету: Wi-Fi, точка доступа,
        // мобильная сеть.
        XCTAssertEqual(endpoints.hosts.map(\.kind), [.wifi, .hotspot, .cellular])
        XCTAssertEqual(endpoints.hosts.map(\.address), ["192.168.1.7", "172.20.10.1", "100.94.115.183"])
    }

    func testSameAddressFromTwoInterfacesIsListedOnce() {
        let endpoints = endpoints([("en0", "192.168.1.7"), ("en11", "192.168.1.7")])
        XCTAssertEqual(endpoints.hosts.count, 1)
    }

    func testTunnelsAndLoopbackAreIgnored() {
        let endpoints = endpoints([("lo0", "127.0.0.1"), ("utun3", "10.8.0.2")])
        XCTAssertTrue(endpoints.hosts.isEmpty)
        XCTAssertNil(endpoints.shareURL)
        XCTAssertEqual(endpoints.source, .none)
        XCTAssertEqual(endpoints.localURL, "http://127.0.0.1:8080")
    }

    // MARK: - Без сети

    func testNoNetworkFallsBackToTheLastKnownAddress() {
        let endpoints = endpoints([], lastKnown: [("en0", "192.168.1.7")])
        XCTAssertEqual(endpoints.source, .remembered)
        XCTAssertEqual(endpoints.shareURL, "http://192.168.1.7:8080")
        XCTAssertFalse(endpoints.isLive)
        // Предупреждение — то самое, из карточки: код показывать можно, но
        // устройство должно быть в той же сети.
        let text = ru(endpoints.guidance)
        XCTAssertTrue(text.contains("той же сети"))
        XCTAssertTrue(text.contains("точку доступа"))
    }

    func testNoNetworkAndNoMemoryHasNothingToShare() {
        let endpoints = endpoints([])
        XCTAssertEqual(endpoints.source, .none)
        XCTAssertNil(endpoints.shareURL)
        XCTAssertNil(endpoints.shareLabel)
        XCTAssertEqual(endpoints.guidance.key, "endpoint.warning.none")
        XCTAssertTrue(ru(endpoints.guidance).contains("точку доступа"))
    }

    /// Главное требование владельца: в «поделиться» и QR нет loopback ни при
    /// каком состоянии сети.
    func testShareNeverGivesLoopback() {
        let cases: [[(String, String)]] = [
            [],
            [("en0", "192.168.1.7")],
            [("pdp_ip0", "100.94.115.183")],
            [("bridge100", "172.20.10.1")],
            [("lo0", "127.0.0.1")],
        ]
        for pairs in cases {
            let endpoints = endpoints(pairs)
            XCTAssertFalse(
                endpoints.shareURL?.contains("127.0.0.1") ?? false,
                "loopback в адресе для других устройств: \(pairs)"
            )
        }
        // Даже запомненный loopback не становится адресом для других: он
        // отбрасывается на входе.
        let remembered = endpoints([], lastKnown: [("lo0", "127.0.0.1")])
        XCTAssertNil(remembered.shareURL)
    }

    // MARK: - Подписи для карточки

    func testLabelsNameBothAddresses() {
        let endpoints = endpoints([("en0", "192.168.1.7")])
        XCTAssertEqual(endpoints.localLabel, "127.0.0.1:8080")
        XCTAssertEqual(endpoints.shareLabel, "192.168.1.7:8080")
    }

    func testHostKindTitles() {
        XCTAssertEqual(ru(ServiceEndpoints.HostKind.wifi.title), "Wi-Fi")
        XCTAssertEqual(ru(ServiceEndpoints.HostKind.hotspot.title), "Точка доступа")
        XCTAssertEqual(ru(ServiceEndpoints.HostKind.cellular.title), "Мобильная сеть")
    }
}

/// Вид сети по имени интерфейса: точка доступа — не Wi-Fi.
final class NetworkRouteKindTests: XCTestCase {
    func testHotspotInterfaces() {
        XCTAssertEqual(NetworkRoute(interface: "bridge100", address: "172.20.10.1").kind, .hotspot)
        XCTAssertEqual(NetworkRoute(interface: "ap1", address: "192.168.2.1").kind, .hotspot)
    }

    func testWiFiCellularAndWiredInterfaces() {
        XCTAssertEqual(NetworkRoute(interface: "en0", address: "192.168.1.7").kind, .wifi)
        XCTAssertEqual(NetworkRoute(interface: "pdp_ip0", address: "100.94.115.183").kind, .cellular)
        XCTAssertEqual(NetworkRoute(interface: "eth0", address: "10.0.0.2").kind, .wired)
        XCTAssertEqual(NetworkRoute(interface: "utun3", address: "10.8.0.2").kind, .other)
    }

    func testPresenceKeepsHotspotAsShareable() {
        let presence = DevicePresence(routes: [NetworkRoute(interface: "bridge100", address: "172.20.10.1")])
        XCTAssertEqual(presence.hotspotAddress, "172.20.10.1")
        XCTAssertEqual(presence.shareableAddress, "172.20.10.1")
        XCTAssertTrue(presence.canBeReached)
        XCTAssertNil(presence.wifiAddress)
    }
}
