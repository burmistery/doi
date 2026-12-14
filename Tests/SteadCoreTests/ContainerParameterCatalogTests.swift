// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Каталог параметров: у каждого пункта есть объяснение, опасные помечены, а
/// мёртвых пунктов — тех, что ничего не настраивают — нет.
///
/// Текст живёт в каталоге строк, поэтому тест держит ключи и аргументы, а не
/// формулировку: правка перевода не должна ронять ядро. Смысловые проверки
/// (короткое объяснение, без терминов ядра) смотрят русский текст из того же
/// каталога, что и приложение.
final class ContainerParameterCatalogTests: XCTestCase {
    private var catalog: StringsCatalog { StringsCatalog.bundled() }

    private func text(_ message: LocalizedMessage) -> String {
        message.text(using: catalog, language: StringsCatalog.sourceLanguage)
    }

    func testBasicBlockIsMinimal() {
        // Базовый экран — имя, образ, порт и папка. Переменные среды, память и
        // «запускать сразу» туда не входят: первый экран должен быть коротким.
        XCTAssertEqual(ContainerParameterCatalog.basic.count, 4)
        let ids = Set(ContainerParameterCatalog.basic.map(\.id))
        XCTAssertEqual(ids, ["image", "name", "ports", "volumes"])
        XCTAssertTrue(ContainerParameterCatalog.basic.allSatisfy(\.isBasic))
    }

    func testAdvancedBlockHasTwentyFiveParameters() {
        XCTAssertEqual(ContainerParameterCatalog.advanced.count, 25)
        XCTAssertTrue(ContainerParameterCatalog.advanced.allSatisfy { !$0.isBasic })
        XCTAssertEqual(ContainerParameterCatalog.all.count, 29)
    }

    /// Название и объяснение — ключи схемы `container.param.<id>.<что>`, и они
    /// есть в каталоге: иначе на экране вместо текста окажется ключ.
    func testEveryParameterHasTitleAndHelpKeys() {
        for parameter in ContainerParameterCatalog.all {
            XCTAssertEqual(
                parameter.title.key,
                "container.param.\(parameter.id).title",
                "название «\(parameter.id)»"
            )
            XCTAssertEqual(
                parameter.help.key,
                "container.param.\(parameter.id).help",
                "объяснение «\(parameter.id)»"
            )
            XCTAssertTrue(parameter.title.values.isEmpty, "название без подстановок")
        }
    }

    /// Описание расширенного параметра начинается словами «Обычно не нужно»:
    /// человек сразу видит, что это редкая настройка.
    func testAdvancedHelpStartsWithHint() {
        for parameter in ContainerParameterCatalog.advanced {
            XCTAssertEqual(parameter.helpWithHint.key, "container.param.extraHint")
            // Объяснение — вложенное сообщение: перевод решает, где стоит приписка.
            XCTAssertEqual(parameter.helpWithHint.values, [.message(parameter.help)])
        }
        // У базовых полей такой приписки нет: они нужны.
        for parameter in ContainerParameterCatalog.basic {
            XCTAssertEqual(parameter.helpWithHint, parameter.help)
        }
    }

    /// Приписка и объяснение не разъезжаются: в обоих языках первая строка —
    /// подсказка, а дальше идёт ровно текст объяснения.
    func testHintComesFirstAndHelpFollowsInEveryLanguage() {
        let parameter = ContainerParameterCatalog.advanced[0]
        let hint = catalog.text("container.param.extraHint", language: StringsCatalog.sourceLanguage)
            .components(separatedBy: "\n").first
        for language in catalog.languages {
            let rendered = parameter.helpWithHint.text(using: catalog, language: language)
            let firstLine = rendered.components(separatedBy: "\n").first
            let help = parameter.help.text(using: catalog, language: language)
            let expectedHint = catalog.text("container.param.extraHint", language: language)
                .components(separatedBy: "\n").first
            XCTAssertEqual(firstLine, expectedHint, "язык \(language)")
            XCTAssertNotEqual(hint, "", "приписка не пустая")
            XCTAssertTrue(rendered.hasSuffix(help), "объяснение целиком: \(rendered)")
        }
    }

    func testEveryAdvancedParameterMapsToARealOption() {
        let keys = Set(ContainerOptions.Key.allCases.map(\.rawValue))
        for parameter in ContainerParameterCatalog.advanced {
            let key = ContainerParameterCatalog.parameter(id: parameter.id)?.key
            XCTAssertNotNil(key, "у пункта «\(parameter.id)» нет поля модели")
            XCTAssertEqual(key?.rawValue, parameter.id, "идентификатор должен совпадать с флагом")
        }
        // И наоборот: каждое поле модели есть в форме — иначе параметр можно
        // задать из кода, но не из интерфейса.
        let catalogIDs = Set(ContainerParameterCatalog.advanced.map(\.id))
        XCTAssertEqual(keys, catalogIDs)
    }

    func testEveryParameterHasShortHelp() {
        for parameter in ContainerParameterCatalog.all {
            let help = text(parameter.help)
            let sentences = help
                .split(whereSeparator: { $0 == "." || $0 == "!" || $0 == "?" })
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            XCTAssertFalse(help.isEmpty, "у «\(parameter.id)» нет объяснения")
            XCTAssertLessThanOrEqual(
                sentences.count, 4,
                "у «\(parameter.id)» объяснение длиннее четырёх предложений"
            )
            // Текст для человека, а не выдержка из документации ядра.
            for word in ["cgroup", "namespace", "seccomp"] {
                XCTAssertFalse(
                    help.lowercased().contains(word),
                    "в объяснении «\(parameter.id)» есть слово \(word)"
                )
            }
        }
    }

    func testRiskyParametersAreMarked() {
        let risky = Set(ContainerParameterCatalog.advanced.filter(\.risky).map(\.id))
        for id in ["privileged", "cap-add", "security-opt", "read-only", "sysctl"] {
            XCTAssertTrue(risky.contains(id), "«\(id)» ослабляет защиту и должен быть помечен")
        }
        // Безобидные — не помечаем: иначе пометка перестаёт что-то значить.
        for id in ["dns", "hostname", "workdir", "cpus"] {
            XCTAssertFalse(risky.contains(id), "«\(id)» не опасен")
        }
    }

    func testIDsAreUnique() {
        let ids = ContainerParameterCatalog.all.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count)
    }

    func testEveryKeyHasAHumanTitle() {
        for key in ContainerOptions.Key.allCases {
            let title = ContainerParameterCatalog.title(for: key)
            XCTAssertEqual(title.key, "container.param.\(key.rawValue).title")
            XCTAssertNotEqual(
                text(title), key.rawValue,
                "название должно быть человеческим: \(key.rawValue)"
            )
        }
    }

    func testGroupsAreNotEmpty() {
        for group in ContainerParameter.Group.allCases {
            XCTAssertEqual(group.title.key, "container.param.group.\(group.rawValue).title")
            XCTAssertNotNil(catalog.entries[group.title.key], "нет заголовка группы «\(group.rawValue)»")
            guard group != .basic else { continue }
            XCTAssertFalse(
                ContainerParameterCatalog.parameters(in: group).isEmpty,
                "группа «\(group.rawValue)» пустая"
            )
        }
    }
}
