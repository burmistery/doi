// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Имя контейнера на экране (`displayName`): любое читаемое, ошибки — у поля,
/// пустое имя допустимо и показывает docker-имя.
///
/// Замечания владельца, из которых выросли эти проверки: нельзя назвать
/// контейнер произвольным именем, хотя это имя только для приложения; ошибка
/// появлялась внизу экрана, и было непонятно, что не так; из-за этого настройки
/// не сохранялись.
final class DisplayNameTests: XCTestCase {
    // MARK: - Любое имя принимается

    func testAnyReadableNameIsAccepted() throws {
        // Кириллица, пробелы, эмодзи, дефисы, точки, скобки — всё это подпись на
        // экране, а не имя контейнера в docker.
        let names = [
            "Мои заметки (тест) 🚀",
            "Мой Nginx",
            "веб.сервер_1",
            "почта - копия",
            "UPPER case",
            "«кавычки» и …",
            "🎉🎉",
        ]
        for name in names {
            let service = try ServiceDraft(image: "nginx:alpine", displayName: name)
                .makeService(id: "custom-a3f1abcd")
            XCTAssertEqual(service.resolvedDisplayName, name, "имя «\(name)» должно сохраняться как есть")
            // Docker-имя при этом остаётся допустимым: правила docker живут там.
            XCTAssertTrue(ServiceDraft.isValidName(service.resolvedName), service.resolvedName)
        }
    }

    func testDockerNameRulesAreNotAppliedToDisplayName() throws {
        // «Только латиница, без пробелов» — правило dockerName, человек его не
        // правит. К имени на экране оно не применяется.
        let service = try ServiceDraft(image: "nginx:alpine", displayName: "Мои заметки")
            .makeService(id: "custom-11112222")
        XCTAssertEqual(service.resolvedDisplayName, "Мои заметки")
        XCTAssertEqual(service.resolvedName, "nginx-1111")
        XCTAssertTrue(ServiceDraft.isValidName(service.resolvedName))

        // Обратная сторона: то же самое как docker-имя — уже неверно.
        XCTAssertFalse(ServiceDraft.isValidName("Мои заметки"))
        XCTAssertFalse(ServiceDraft.isValidName("my notes"))
    }

    func testDockerNameNeverStartsWithPunctuation() throws {
        // Свободное имя может начинаться с точки или дефиса — docker-имя при
        // этом обязано начинаться с буквы или цифры.
        for name in [".скрытая", "-копия", "_подчёркнутая", "…точки…", "веб.сервер_1", "почта - копия"] {
            let service = try ServiceDraft(image: "nginx", displayName: name)
                .makeService(id: "custom-a3f1abcd")
            XCTAssertTrue(
                ServiceDraft.isValidName(service.resolvedName),
                "«\(name)» дало недопустимое docker-имя «\(service.resolvedName)»"
            )
        }
    }

    // MARK: - Пустое имя: показываем docker-имя
    func testEmptyDisplayNameShowsDockerName() throws {
        let service = try ServiceDraft(image: "neosmemo/memos:stable")
            .makeService(id: "custom-e6de0000")
        XCTAssertNil(service.displayName)
        XCTAssertEqual(service.resolvedName, "memos-e6de")
        XCTAssertEqual(service.resolvedDisplayName, "memos-e6de")
    }

    func testFilledNameHidesDockerNameAndClearingBringsItBack() throws {
        let created = try ServiceDraft(image: "neosmemo/memos:stable", displayName: "Заметки")
            .makeService(id: "custom-e6de0000")
        XCTAssertEqual(created.resolvedDisplayName, "Заметки")
        // В docker имя осталось читаемым: кириллица в него не уходит.
        XCTAssertEqual(created.resolvedName, "memos-e6de")

        // Стёрли введённое — вернулось docker-имя, а не название образа.
        let cleared = try created.renamed(to: "   ")
        XCTAssertNil(cleared.displayName)
        XCTAssertEqual(cleared.resolvedDisplayName, "memos-e6de")
        XCTAssertEqual(cleared.resolvedName, created.resolvedName)
    }

    func testEmptyNameHintNamesTheContainer() {
        // У нового контейнера: основа из образа и четыре знака id.
        XCTAssertEqual(
            DisplayNameRule.fallback(displayName: "", image: "neosmemo/memos:stable", dockerName: nil),
            "memos-e6de"
        )
        // У существующего — его настоящее docker-имя, без выдумок.
        XCTAssertEqual(
            DisplayNameRule.fallback(displayName: "", image: "nginx", dockerName: "web-a3f1"),
            "web-a3f1"
        )
        let hint = DisplayNameRule.emptyHint(displayName: "", image: "nginx", dockerName: "web-a3f1")
        XCTAssertEqual(hint.key, "params.name.placeholder.empty")
        XCTAssertEqual(hint.placeholders, ["web-a3f1"], "имя подставляется как есть, а не переводится")
    }

    // MARK: - Длина и невидимые символы

    func testLimitIsSixtyFourCharacters() throws {
        let fits = String(repeating: "я", count: 64)
        XCTAssertNoThrow(try ServiceDraft(image: "nginx", displayName: fits).makeService(id: "x"))
        XCTAssertNil(DisplayNameRule.problem(fits))

        let tooLong = String(repeating: "я", count: 65)
        let problem = try XCTUnwrap(DisplayNameRule.problem(tooLong))
        // Текст для человека: предел, сколько ввёл и что сделать. Формулировку
        // держит каталог, ядро — только ключ и числа.
        XCTAssertEqual(problem.key, "service.draft.name.too.long")
        XCTAssertEqual(problem.values, [.number(64), .number(65)])

        XCTAssertThrowsError(try ServiceDraft(image: "nginx", displayName: tooLong).makeService(id: "x")) {
            XCTAssertEqual($0 as? ServiceDraftError, .displayNameTooLong(65))
        }
    }

    func testExcessIsCutAtLimitInsteadOfAccepted() {
        let long = String(repeating: "a", count: 70)
        let limited = DisplayNameRule.limited(long)
        XCTAssertEqual(limited.value.count, 64)
        XCTAssertTrue(limited.truncated, "лишнее должно быть отброшено, а не сохранено")

        let short = DisplayNameRule.limited("короткое имя")
        XCTAssertEqual(short.value, "короткое имя")
        XCTAssertFalse(short.truncated)
    }

    func testControlCharactersAreRejected() {
        // Перенос строки ломал бы подпись карточки и строку журнала.
        XCTAssertNotNil(DisplayNameRule.problem("имя\nвторая строка"))
        XCTAssertNil(DisplayNameRule.problem("имя вторая строка"))
    }

    // MARK: - Сохранение при предупреждениях

    func testDuplicateDisplayNameSavesWithWarningOnly() throws {
        let name = "Мои заметки (тест) 🚀"
        let first = try ServiceDraft(image: "nginx:alpine", displayName: name)
            .makeService(id: "custom-aaaa1111", taken: [])
        let second = try ServiceDraft(image: "nginx:alpine", displayName: name)
            .makeService(id: "custom-bbbb2222", taken: [first.resolvedName])

        // Обе записи существуют: уникальность подписи не требуется.
        XCTAssertEqual(first.resolvedDisplayName, name)
        XCTAssertEqual(second.resolvedDisplayName, name)
        XCTAssertNotEqual(first.resolvedName, second.resolvedName)
        XCTAssertTrue(ServiceDraft.isValidName(second.resolvedName))

        // Совпадение называется словами — но это предупреждение, не отказ.
        let warning = ContainerName.duplicateWarning(
            for: second.resolvedDisplayName,
            among: [first, second],
            ignoringID: second.id
        )
        XCTAssertNotNil(warning)
        XCTAssertFalse(warning?.contains("не сохран") == true, warning ?? "")
    }

    func testEmptyNameSavesWithoutError() throws {
        // Пустое имя не блокирует сохранение: запись создаётся, docker-имя выдано.
        let service = try ServiceDraft(image: "neosmemo/memos:stable").makeService(
            id: "custom-e6de0000",
            taken: []
        )
        XCTAssertNil(service.displayName)
        XCTAssertEqual(service.resolvedName, "memos-e6de")
        XCTAssertEqual(service.logLabel, "memos-e6de", "пустое имя не дублирует docker-имя")
    }

    func testReadableNameSurvivesWriteAndRead() throws {
        // Перезапуск приложения: имя хранится в `custom-services.json`, поэтому
        // эмодзи и кириллица должны пережить запись и чтение без потерь.
        let created = try ServiceDraft(image: "neosmemo/memos:stable", displayName: "Мои заметки (тест) 🚀")
            .makeService(id: "custom-e6de0000")
        let data = try JSONEncoder().encode([created])
        let decoded = try XCTUnwrap(try JSONDecoder().decode([CatalogService].self, from: data).first)

        XCTAssertEqual(decoded, created)
        XCTAssertEqual(decoded.resolvedDisplayName, "Мои заметки (тест) 🚀")
        XCTAssertEqual(decoded.resolvedName, created.resolvedName)
    }

    // MARK: - Старые записи

    func testMigratedRecordKeepsOneNameForBothFields() throws {
        let json = """
        [{
          "id": "custom-abcd1234",
          "title": "memos",
          "summary": "neosmemo/memos:stable",
          "image": "neosmemo/memos:stable",
          "category": "app",
          "ports": [],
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

        // Старое имя становится docker-именем; показывается оно же, потому что
        // displayName пуст — это и есть правило «пусто → имя контейнера».
        XCTAssertEqual(migrated.resolvedName, "memos")
        XCTAssertNil(migrated.displayName)
        XCTAssertNil(migrated.containerName)
        XCTAssertEqual(migrated.resolvedDisplayName, "memos")
    }
}
