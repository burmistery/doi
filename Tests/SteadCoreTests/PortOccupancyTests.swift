// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Занятость портов с именем держателя: `t_b2002cb4` — «порт 5230 занят» после
/// удаления контейнера и сообщение, которое не называет виновника.
final class PortOccupancyTests: XCTestCase {
    /// Текст сообщения ядра по-русски: ядро отдаёт ключ и аргументы, слова
    /// выбирает приложение.
    private func ru(_ message: LocalizedMessage?) -> String? {
        guard let message else { return nil }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    private func container(_ name: String, ports: [Int]) -> ContainerSummary {
        ContainerSummary(
            id: "id-\(name)",
            names: ["/\(name)"],
            image: "nginx",
            state: .running,
            publicPorts: ports
        )
    }

    /// Занятость считается по актуальному снимку: пока контейнер существует —
    /// порт занят, а его держатель — этот контейнер.
    func testPublishedPortIsHeldByItsContainer() {
        let occupancy = PortOccupancy(containers: [container("web", ports: [5230])])
        XCTAssertTrue(occupancy.occupiedPorts.contains(5230))
        XCTAssertEqual(occupancy.holder(of: 5230), .container(id: "id-web", name: "web"))
    }

    /// Удалили контейнер — порт свободен в следующем же расчёте: 5230 достаётся
    /// новому сервису, а не уезжает на 5231.
    func testDeletedContainerFreesItsPortForTheNextCalculation() {
        let before = PortOccupancy(containers: [container("web", ports: [5230])])
        XCTAssertEqual(PortPicker.choose(preferred: 5230, taken: before.occupiedPorts), 5231)

        let after = PortOccupancy(containers: [])
        XCTAssertTrue(after.isFree(5230))
        XCTAssertEqual(PortPicker.choose(preferred: 5230, taken: after.occupiedPorts), 5230)
    }

    /// Контейнер занимает только свои номера: соседний порт свободен.
    func testOnlyPublishedPortsAreOccupied() {
        let occupancy = PortOccupancy(containers: [container("web", ports: [5230])])
        XCTAssertTrue(occupancy.isFree(5231))
    }

    /// Сообщение о занятости называет контейнер: `занят контейнером «web»`.
    func testBusyMessageNamesTheContainer() {
        let occupancy = PortOccupancy(containers: [container("web", ports: [5230])])
        XCTAssertEqual(
            ru(occupancy.busyMessage(port: 5230, offered: 5231)),
            "порт 5230 занят контейнером «web» — снаружи будет 5231:5230"
        )
    }

    /// Сообщение о занятости называет наш сервис, если порт закреплён за ним.
    func testBusyMessageNamesTheService() {
        let occupancy = PortOccupancy(
            claims: [.init(serviceID: "s1", title: "Мой сайт", port: 8080)]
        )
        XCTAssertEqual(
            ru(occupancy.busyMessage(port: 8080, offered: 8081)),
            "порт 8080 занят сервисом «Мой сайт» — снаружи будет 8081:8080"
        )
    }

    /// Порт держит наша же служба на телефоне — сообщение говорит об этом:
    /// `занят службой «Docker API приложения»`.
    func testBusyMessageNamesOurOwnListener() {
        let occupancy = PortOccupancy()
        XCTAssertEqual(occupancy.holder(of: PortPicker.appDockerAPI),
                       .appService(name: .text("port.listener.docker.api.app")))
        let message = occupancy.busyMessage(port: PortPicker.appDockerAPI, offered: 23_752)
        XCTAssertEqual(ru(message), "порт 23750 занят службой «Docker API приложения» — снаружи будет 23752:23750")
    }

    /// Проброс порта в гость — тоже служба приложения, а не «что-то внешнее».
    func testForwardedPortIsNamedAsOurService() {
        let occupancy = PortOccupancy(
            listeners: PortOccupancy.appListeners
                + [.init(port: 5230, name: "проброс порта в гость")]
        )
        XCTAssertEqual(
            ru(occupancy.busyMessage(port: 5230, offered: 5231)),
            "порт 5230 занят службой «проброс порта в гость» — снаружи будет 5231:5230"
        )
    }

    /// Другой порт той же формы — занят самим сервисом, который добавляют.
    func testOtherFormRowIsNamed() {
        let occupancy = PortOccupancy(extra: [8080])
        XCTAssertEqual(
            ru(occupancy.busyMessage(port: 8080, offered: 8081)),
            "порт 8080 занят другим портом этого сервиса — снаружи будет 8081:8080"
        )
    }

    /// Свободный порт — говорить нечего.
    func testFreePortHasNoMessage() {
        let occupancy = PortOccupancy(containers: [container("web", ports: [5230])])
        XCTAssertNil(occupancy.busyMessage(port: 5231, offered: 5231))
    }

    /// Свой номер не считается занятым: сервис перезапускают на том же порту.
    func testOwnServicePortIsNotBusy() {
        let occupancy = PortOccupancy(
            claims: [.init(serviceID: "s1", title: "Мой сайт", port: 8080)],
            ignoring: "s1"
        )
        XCTAssertTrue(occupancy.isFree(8080))
    }

    /// Чужой сервис на том же номере остаётся занятым.
    func testOtherServicePortStaysBusy() {
        let occupancy = PortOccupancy(
            claims: [.init(serviceID: "s1", title: "Мой сайт", port: 8080)],
            ignoring: "s2"
        )
        XCTAssertTrue(occupancy.occupiedPorts.contains(8080))
    }

    /// Контейнер главнее определения: если номер держит живой контейнер,
    /// виновник — он, а не запись в кэше сервисов.
    func testContainerWinsOverServiceClaim() {
        let occupancy = PortOccupancy(
            containers: [container("web", ports: [8080])],
            claims: [.init(serviceID: "s1", title: "Мой сайт", port: 8080)]
        )
        XCTAssertEqual(occupancy.holder(of: 8080), .container(id: "id-web", name: "web"))
    }

    /// `PortPicker.occupied` считает по тому же правилу: один источник правды.
    func testPortPickerOccupiedMatchesOccupancy() {
        let containers = [container("web", ports: [5230])]
        let services = ["s1": 8080]
        XCTAssertEqual(
            PortPicker.occupied(containers: containers, services: services),
            PortOccupancy(containers: containers,
                          claims: [.init(serviceID: "s1", title: "s1", port: 8080)]).occupiedPorts
        )
        XCTAssertTrue(PortPicker.occupied(containers: [], services: [:])
            .isSuperset(of: PortPicker.appReservedPorts))
    }
}
