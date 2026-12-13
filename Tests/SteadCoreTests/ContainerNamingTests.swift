// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Имена контейнеров: короткий id — четыре знака, docker-имя выдаётся один раз,
/// пользовательское имя правится отдельно.
///
/// Три замечания владельца, из которых выросли эти проверки: в имени нового
/// контейнера было шесть знаков вместо четырёх; переименование `memos` не
/// применялось в списке; из меню `excalidraw` открывались настройки соседа.
final class ContainerNamingTests: XCTestCase {
    // MARK: - Помощники

    private func service(
        id: String,
        displayName: String? = nil,
        dockerName: String? = nil,
        title: String = "nginx",
        image: String = "nginx:alpine"
    ) -> CatalogService {
        CatalogService(
            id: id,
            title: title,
            summary: image,
            image: image,
            category: .web,
            ports: [],
            memoryLimitMB: 128,
            origin: .custom,
            displayName: displayName,
            dockerName: dockerName
        )
    }

    // MARK: - Короткий id

    func testShortIDIsFourCharacters() {
        XCTAssertEqual(ShortID.length, 4)
        XCTAssertEqual(ShortID.token(for: "custom-7d2addb4"), "7d2a")
        XCTAssertEqual(ShortID.token(for: "nginx-a3f1"), "a3f1")
        // Регистр и общий префикс не мешают: различают контейнеры хвост id.
        XCTAssertEqual(ShortID.token(for: "custom-8E11DC"), "8e11")
        XCTAssertNotEqual(
            ShortID.token(for: "custom-11111111"),
            "cust",
            "у всех пользовательских сервисов общий префикс — он не идентификатор"
        )
    }

    func testShortIDTailIsLastSegment() {
        XCTAssertEqual(ShortID.tail(of: "custom-a3f1abcd"), "a3f1abcd")
        XCTAssertEqual(ShortID.tail(of: "a3f1abcd"), "a3f1abcd")
        // Хвост короче четырёх знаков — берём сколько есть, а не добиваем мусором.
        XCTAssertEqual(ShortID.token(for: "custom-7"), "7")
        // Ни одного пригодного символа — имя всё равно должно остаться именем.
        XCTAssertEqual(ShortID.tail(of: "***"), "0000")
    }

    func testDockerNameStartsWithFourCharacters() throws {
        let service = try ServiceDraft(image: "nginx:alpine").makeService(id: "custom-7d2addb4")
        XCTAssertEqual(service.resolvedName, "nginx-7d2a")
    }

    func testFiftyCreationsGetUniqueNamesWithoutDuplicates() throws {
        var taken = Set<String>()
        var names: [String] = []

        for index in 0..<50 {
            // Разные id и одинаковое имя: именно так выглядят 50 контейнеров
            // «nginx», созданных подряд.
            let service = try ServiceDraft(image: "nginx:alpine", displayName: "nginx")
                .makeService(id: "custom-\(String(format: "%08x", index))", taken: taken)
            names.append(service.resolvedName)
            taken.insert(service.resolvedName)
        }

        XCTAssertEqual(Set(names).count, 50, "дубли имён: \(names.count - Set(names).count)")
        for name in names {
            XCTAssertTrue(ServiceDraft.isValidName(name), name)
            XCTAssertLessThanOrEqual(name.count, ContainerName.maxLength)
        }
        // Первые четыре знака — если они свободны, имя короткое.
        XCTAssertEqual(names.first, "nginx-0000")
    }

    func testCollisionExtendsTokenInsteadOfNumbering() {
        // Четыре знака заняты — расширяем до пяти, а не начинаем с шести и не
        // добавляем -2 на первом же споре.
        let first = ContainerName.dockerName(base: "nginx", id: "custom-a3f1abcd", taken: [])
        XCTAssertEqual(first, "nginx-a3f1")

        let second = ContainerName.dockerName(
            base: "nginx",
            id: "custom-a3f1abcd",
            taken: ["nginx-a3f1"]
        )
        XCTAssertEqual(second, "nginx-a3f1a")

        let third = ContainerName.dockerName(
            base: "nginx",
            id: "custom-a3f1abcd",
            taken: ["nginx-a3f1", "nginx-a3f1a"]
        )
        XCTAssertEqual(third, "nginx-a3f1ab")
    }

    func testReserveNumberGoesAfterFullToken() {
        let id = "custom-a3f1abcd"
        let taken: Set<String> = [
            "nginx-a3f1", "nginx-a3f1a", "nginx-a3f1ab", "nginx-a3f1abc",
            "nginx-a3f1abcd",
        ]
        let name = ContainerName.dockerName(base: "nginx", id: id, taken: taken)
        XCTAssertEqual(name, "nginx-a3f1abcd-2")
        XCTAssertTrue(ServiceDraft.isValidName(name))
    }

    func testLongBaseStillFitsDockerLimit() {
        let long = String(repeating: "a", count: 80)
        let name = ContainerName.dockerName(base: long, id: "custom-a3f1abcd", taken: [])
        XCTAssertLessThanOrEqual(name.count, ContainerName.maxLength)
        XCTAssertTrue(name.hasSuffix("-a3f1"), name)
        XCTAssertTrue(ServiceDraft.isValidName(name))
    }

    // MARK: - Docker-имя выдаётся один раз

    func testDockerNameIsGeneratedOnce() throws {
        let created = try ServiceDraft(image: "nginx:alpine", displayName: "memos")
            .makeService(id: "custom-a3f1abcd")
        XCTAssertEqual(created.resolvedName, "memos-a3f1")

        // Правка формы (она же переименование) не переписывает docker-имя: его
        // передают прежним, как делает `AppModel.updateCustomService`.
        let renamed = try ServiceDraft(image: "nginx:alpine", displayName: "заметки")
            .makeService(id: "custom-a3f1abcd", dockerName: created.resolvedName)

        XCTAssertEqual(renamed.resolvedName, "memos-a3f1")
        XCTAssertEqual(renamed.resolvedDisplayName, "заметки")
    }

    func testRenameChangesOnlyDisplayName() throws {
        let created = try ServiceDraft(image: "nginx:alpine", displayName: "memos")
            .makeService(id: "custom-a3f1abcd")

        let renamed = try created.renamed(to: "Заметки")

        XCTAssertEqual(renamed.displayName, "Заметки")
        XCTAssertEqual(renamed.resolvedDisplayName, "Заметки")
        // Всё, что привязано к docker-имени, осталось на месте.
        XCTAssertEqual(renamed.resolvedName, "memos-a3f1")
        XCTAssertEqual(renamed.dockerName, created.dockerName)
        XCTAssertEqual(renamed.image, created.image)
        XCTAssertEqual(renamed.id, created.id)
    }

    func testRenameKeepsDockerNameForAnyReadableName() throws {
        let service = service(id: "custom-a3f1abcd", displayName: "memos", dockerName: "memos-a3f1")
        // Кириллица и заглавные — можно: это подпись на экране.
        let renamed = try service.renamed(to: "Заметки")
        XCTAssertEqual(renamed.resolvedDisplayName, "Заметки")
        XCTAssertEqual(renamed.resolvedName, "memos-a3f1")

        // Отказ только там, где строка не влезет.
        XCTAssertThrowsError(try service.renamed(to: String(repeating: "я", count: 65)))
    }

    func testEmptyDisplayNameFallsBackToDockerName() throws {
        // Пустое имя — не ошибка: на экране показывается фактическое имя
        // контейнера в docker, а не название образа.
        let service = try ServiceDraft(image: "nginx:alpine", displayName: "memos")
            .makeService(id: "custom-a3f1abcd")
        let cleared = try service.renamed(to: "   ")
        XCTAssertNil(cleared.displayName)
        XCTAssertEqual(cleared.resolvedDisplayName, "memos-a3f1")
        XCTAssertEqual(cleared.resolvedName, "memos-a3f1")
    }

    func testTwoContainersMayShareDisplayName() throws {
        let first = try ServiceDraft(image: "nginx:alpine", displayName: "веб")
            .makeService(id: "custom-aaaa1111", taken: [])
        let second = try ServiceDraft(image: "nginx:alpine", displayName: "веб")
            .makeService(id: "custom-bbbb2222", taken: [first.resolvedName])

        // Имя на экране общее, docker-имена разные: именно этого не хватало,
        // когда совпадение имён отклоняло сохранение.
        XCTAssertEqual(first.resolvedDisplayName, second.resolvedDisplayName)
        XCTAssertNotEqual(first.resolvedName, second.resolvedName)

        let warning = ContainerName.duplicateWarning(
            for: "веб",
            among: [first, second],
            ignoringID: second.id
        )
        XCTAssertNotNil(warning)
        XCTAssertTrue(warning?.contains("веб") == true, warning ?? "")
        // Уникальное имя — без предупреждения.
        XCTAssertNil(
            ContainerName.duplicateWarning(for: "почта", among: [first, second], ignoringID: first.id)
        )
    }

    // MARK: - Старые записи

    func testOldRecordMigratesToTwoNames() throws {
        // Запись до разделения имён: одно поле на всё.
        let json = """
        [{
          "id": "custom-abcd1234",
          "title": "memos",
          "summary": "neosmemo/memos:stable",
          "image": "neosmemo/memos:stable",
          "category": "app",
          "ports": ["5230:5230"],
          "volumes": [],
          "environment": {},
          "memoryLimitMB": 256,
          "architectures": ["linux/arm64"],
          "origin": "custom",
          "containerName": "memos",
          "interactive": false,
          "hardStop": false
        }]
        """
        let decoded = try JSONDecoder().decode([CatalogService].self, from: Data(json.utf8))
        let migrated = try XCTUnwrap(decoded.first).migrated()

        // Контейнер в docker уже носит это имя — оно становится docker-именем.
        XCTAssertEqual(migrated.resolvedName, "memos")
        XCTAssertEqual(migrated.resolvedDisplayName, "memos")
        XCTAssertNil(migrated.containerName)

        let renamed = try migrated.renamed(to: "заметки")
        XCTAssertEqual(renamed.resolvedName, "memos")
        XCTAssertEqual(renamed.resolvedDisplayName, "заметки")
    }

    func testOldRecordWithoutNameGetsFourCharacterDockerName() throws {
        let json = """
        [{
          "id": "custom-abcd1234",
          "title": "nginx",
          "summary": "nginx:alpine",
          "image": "nginx:alpine",
          "category": "app",
          "ports": [],
          "volumes": [],
          "environment": {},
          "memoryLimitMB": 256,
          "architectures": ["linux/arm64"],
          "origin": "custom",
          "interactive": false,
          "hardStop": false
        }]
        """
        let decoded = try JSONDecoder().decode([CatalogService].self, from: Data(json.utf8))
        let migrated = try XCTUnwrap(decoded.first).migrated()

        XCTAssertEqual(migrated.resolvedName, "nginx-abcd")
        XCTAssertNil(migrated.containerName)
    }

    func testMigratedRecordSurvivesWriteAndRead() throws {
        let service = try ServiceDraft(image: "nginx:alpine", displayName: "веб")
            .makeService(id: "custom-a3f1abcd")
        let data = try JSONEncoder().encode([service])
        let decoded = try XCTUnwrap(
            try JSONDecoder().decode([CatalogService].self, from: data).first
        )

        XCTAssertEqual(decoded, service)
        XCTAssertEqual(decoded.resolvedName, service.resolvedName)
        XCTAssertEqual(decoded.resolvedDisplayName, "веб")
    }

    // MARK: - Журнал

    func testLogLabelShowsBothNamesWhenTheyDiffer() throws {
        let renamed = try ServiceDraft(image: "neosmemo/memos:stable", displayName: "заметки")
            .makeService(id: "custom-a3f1abcd")

        XCTAssertEqual(renamed.logLabel, "заметки [memos-a3f1]")

        let same = service(id: "custom-aaaa1111", displayName: "memos", dockerName: "memos")
        XCTAssertEqual(same.logLabel, "memos", "одинаковые имена не дублируются")
    }

    // MARK: - Порядок карточек

    private struct Card: Equatable {
        let id: String
        let name: String
        let running: Bool
    }

    private func sorted(_ cards: [Card]) -> [Card] {
        CardOrdering.sorted(
            cards,
            running: { $0.running },
            name: { $0.name },
            id: { $0.id }
        )
    }

    func testEqualNamesAreOrderedByIdNotByChance() {
        // Соседи с одинаковым именем — тот самый случай, когда строка под
        // открытым меню переезжала и пункт доставался другой карточке.
        let first = Card(id: "custom-bbbb2222", name: "веб", running: false)
        let second = Card(id: "custom-aaaa1111", name: "веб", running: false)

        XCTAssertEqual(sorted([first, second]).map(\.id), ["custom-aaaa1111", "custom-bbbb2222"])
        // Порядок не зависит от того, в каком порядке пришли карточки.
        XCTAssertEqual(sorted([second, first]).map(\.id), ["custom-aaaa1111", "custom-bbbb2222"])
    }

    func testRunningCardsGoFirstThenByName() {
        let stopped = Card(id: "custom-1", name: "memos", running: false)
        let running = Card(id: "custom-2", name: "excalidraw", running: true)

        XCTAssertEqual(sorted([stopped, running]).map(\.id), ["custom-2", "custom-1"])
    }

    func testDuplicateIDsAreDropped() {
        // Две карточки с одним id — одна identity на две строки: нажатие на
        // одной достаётся другой. Такие дубли не показываем.
        let cards = [
            Card(id: "custom-1", name: "a", running: false),
            Card(id: "custom-1", name: "b", running: false),
            Card(id: "custom-2", name: "c", running: false),
        ]
        let unique = CardOrdering.unique(cards, id: { $0.id })
        XCTAssertEqual(unique.count, 2)
        XCTAssertEqual(unique.map(\.id), ["custom-1", "custom-2"])
        XCTAssertEqual(unique.first?.name, "a")
    }
}
