// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Приёмка карточки `t_b2002cb4` целиком, без телефона: номер, занятый
/// удалённым контейнером, снова достаётся новому сервису — при включённом и при
/// выключенном Docker, а сообщение о занятости называет держателя.
///
/// Части те же, что в приложении: `PortBook` (`ports.json`), `ContainerRemovals`
/// (снимок гостя и его кэш), `PortOccupancy` (расчёт занятости) и `PortPicker`
/// (подбор). Device-прогон делает `qa`/владелец — здесь проверяется расчёт.
final class PortReleaseScenarioTests: XCTestCase {
    /// Текст сообщения ядра по-русски: ядро отдаёт ключ и аргументы, слова
    /// выбирает приложение.
    private func ru(_ message: LocalizedMessage?) -> String? {
        guard let message else { return nil }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    private func container(_ name: String, port: Int) -> ContainerSummary {
        ContainerSummary(
            id: "id-\(name)",
            names: ["/\(name)"],
            image: "nginx",
            state: .running,
            publicPorts: [port]
        )
    }

    /// Занятость так, как её считает приложение: снимок контейнеров плюс
    /// закреплённые порты сервисов.
    private func occupancy(
        containers: [ContainerSummary],
        book: PortBook,
        listeners: [PortOccupancy.Listener] = PortOccupancy.appListeners
    ) -> PortOccupancy {
        PortOccupancy(
            containers: containers,
            claims: book.ports.map {
                PortOccupancy.Claim(serviceID: $0.key, title: $0.key, port: $0.value)
            },
            listeners: listeners
        )
    }

    private func freePort(_ preferred: Int, _ occupancy: PortOccupancy) -> Int {
        PortPicker.choose(preferred: preferred, taken: occupancy.occupiedPorts)
    }

    /// 1. Создали контейнер с 5230 → удалили → создали заново с 5230.
    /// Docker включён: порт держит контейнер, пока он существует.
    func testPortIsReusedAfterDeletingRunningContainer() throws {
        var book = PortBook()
        var containers: [ContainerSummary] = []

        // Создание: номер свободен, сервис его получает.
        let first = freePort(5230, occupancy(containers: containers, book: book))
        XCTAssertEqual(first, 5230)
        book.set(first, for: "web")
        containers = [container("web", port: first)]

        // Пока контейнер жив, номер занят и держатель назван.
        let busy = occupancy(containers: containers, book: book)
        XCTAssertEqual(
            ru(busy.busyMessage(port: 5230, offered: 5231)),
            "порт 5230 занят контейнером «web» — снаружи будет 5231:5230"
        )

        // Удаление: контейнера нет, запись в файле освобождена — сразу.
        containers = []
        book.forget(serviceID: "web")
        let stored = try PortBook(jsonData: book.jsonData())
        XCTAssertNil(stored.port(for: "web"))

        // Создание заново: тот же номер, без «занято» и без сдвига на 5231.
        let second = freePort(5230, occupancy(containers: containers, book: stored))
        XCTAssertEqual(second, 5230)
    }

    /// 2. То же при выключенном Docker: контейнеров в расчёте нет вовсе,
    /// занятость — только определения и службы телефона.
    func testPortIsReusedAfterDeletingServiceWhileDockerIsOff() throws {
        var book = PortBook()
        book.set(5230, for: "web")
        // Docker выключен: снимок пуст, номера знает только `ports.json`.
        let offline = occupancy(containers: [], book: book)
        XCTAssertEqual(
            ru(offline.busyMessage(port: 5230, offered: 5231)),
            "порт 5230 занят сервисом «web» — снаружи будет 5231:5230"
        )
        XCTAssertEqual(freePort(5230, offline), 5231)

        // Сервис удалён: память и файл освобождены одним движением.
        book.forget(serviceID: "web")
        let stored = try PortBook(jsonData: book.jsonData())
        let afterDelete = occupancy(containers: [], book: stored)
        XCTAssertEqual(freePort(5230, afterDelete), 5230)
    }

    /// 3. Удалённый запущенный контейнер не возвращается снимком, отправленным
    /// до удаления, — иначе порт снова стал бы «занятым» через 15 секунд опроса.
    func testLateSnapshotAfterDeletingRunningContainerKeepsPortFree() {
        var removals = ContainerRemovals()
        removals.mark("id-web")

        // Опрос ушёл до удаления и вернулся после.
        let late = removals.filter([container("web", port: 5230)])
        XCTAssertTrue(late.isEmpty)
        XCTAssertEqual(freePort(5230, occupancy(containers: late, book: PortBook())), 5230)

        // Кэш списка на диске — тот же закон: после перезапуска приложения
        // удалённый контейнер из файла не всплывает.
        XCTAssertTrue(removals.filter(cached: [container("web", port: 5230)]).isEmpty)
    }

    /// 4. Порт занят нашей службой на телефоне — сообщение называет её, а не
    /// «что-то внешнее».
    func testPortHeldByOurOwnServiceIsNamed() {
        let forwarded = PortOccupancy.Listener(port: 5230, name: "проброс порта в гость")
        let busy = occupancy(
            containers: [],
            book: PortBook(),
            listeners: PortOccupancy.appListeners + [forwarded]
        )
        XCTAssertEqual(
            ru(busy.busyMessage(port: 5230, offered: 5231)),
            "порт 5230 занят службой «проброс порта в гость» — снаружи будет 5231:5230"
        )
        XCTAssertEqual(freePort(5230, busy), 5231)
    }

    /// 5. Перезапуск сервиса на своём номере не считается занятостью: номер
    /// закреплён за ним же.
    func testRestartOfTheSameServiceKeepsItsPort() {
        var book = PortBook()
        book.set(5230, for: "web")
        let own = PortOccupancy(
            claims: book.ports.map {
                PortOccupancy.Claim(serviceID: $0.key, title: $0.key, port: $0.value)
            },
            ignoring: "web"
        )
        XCTAssertEqual(freePort(5230, own), 5230)
    }
}
