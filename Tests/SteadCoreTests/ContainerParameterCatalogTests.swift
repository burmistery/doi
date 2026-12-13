// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Каталог параметров: у каждого пункта есть объяснение, опасные помечены, а
/// мёртвых пунктов — тех, что ничего не настраивают — нет.
final class ContainerParameterCatalogTests: XCTestCase {
    func testBasicBlockIsMinimal() {
        // Базовый экран — имя, образ, порт и папка. Переменные среды, память и
        // «запускать сразу» туда не входят: первый экран должен быть коротким.
        XCTAssertEqual(ContainerParameterCatalog.basic.count, 4)
        let ids = Set(ContainerParameterCatalog.basic.map(\.id))
        XCTAssertEqual(ids, ["image", "name", "ports", "volumes"])
        XCTAssertTrue(ContainerParameterCatalog.basic.allSatisfy(\.isBasic))
    }

    func testAdvancedBlockHasTwentyFourParameters() {
        XCTAssertEqual(ContainerParameterCatalog.advanced.count, 24)
        XCTAssertTrue(ContainerParameterCatalog.advanced.allSatisfy { !$0.isBasic })
        // 4 базовых, 24 параметра docker run и 3 «своих» поля формы.
        XCTAssertEqual(ContainerParameterCatalog.all.count, 31)
    }

    /// Переменные среды, память и интерактивный режим — в списке добавления
    /// параметров, а не на базовом экране: этого просил владелец.
    func testFormFieldsAreInThePickerList() {
        let fields = ContainerParameterCatalog.formFields
        XCTAssertEqual(Set(fields.map(\.id)), ["environment", "memory", "interactive"])
        XCTAssertEqual(Set(fields.compactMap(\.field)), Set(ContainerParameter.Field.allCases))
        for parameter in fields {
            XCTAssertNil(parameter.key, "у «\(parameter.title)» нет флага docker run")
            XCTAssertFalse(parameter.isBasic, "«\(parameter.title)» не базовое поле")
            XCTAssertFalse(parameter.title.isEmpty)
            // В списке видно и то, что пункт — редкая настройка.
            XCTAssertTrue(parameter.helpWithHint.hasPrefix("Обычно не нужно."))
        }
        // Пункты есть в общем каталоге и в своих группах — иначе список их не покажет.
        for parameter in fields {
            XCTAssertEqual(ContainerParameterCatalog.parameter(id: parameter.id), parameter)
            XCTAssertTrue(ContainerParameterCatalog.parameters(in: parameter.group).contains(parameter))
        }
        // Базовый экран их не содержит.
        let basicIDs = Set(ContainerParameterCatalog.basic.map(\.id))
        XCTAssertTrue(basicIDs.isDisjoint(with: Set(fields.map(\.id))))
    }

    /// Каждый пункт списка добавления можно выбрать: у него есть либо поле
    /// модели параметров, либо «своё» поле формы.
    func testEveryPickerItemIsSelectable() {
        for group in ContainerParameter.Group.allCases where group != .basic {
            for parameter in ContainerParameterCatalog.parameters(in: group) {
                XCTAssertTrue(
                    parameter.key != nil || parameter.field != nil,
                    "пункт «\(parameter.title)» некуда положить"
                )
            }
        }
    }

    /// Описание расширенного параметра начинается словами «Обычно не нужно»:
    /// человек сразу видит, что это редкая настройка.
    func testAdvancedHelpStartsWithHint() {
        for parameter in ContainerParameterCatalog.advanced {
            let firstLine = parameter.helpWithHint
                .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
                .first.map(String.init) ?? ""
            XCTAssertEqual(firstLine, "Обычно не нужно.", "у «\(parameter.title)» нет подсказки")
            XCTAssertTrue(parameter.helpWithHint.hasSuffix(parameter.help))
        }
        // У базовых полей такой приписки нет: они нужны.
        for parameter in ContainerParameterCatalog.basic {
            XCTAssertEqual(parameter.helpWithHint, parameter.help)
        }
    }

    func testEveryAdvancedParameterMapsToARealOption() {
        let keys = Set(ContainerOptions.Key.allCases.map(\.rawValue))
        for parameter in ContainerParameterCatalog.advanced {
            let key = ContainerParameterCatalog.parameter(id: parameter.id)?.key
            XCTAssertNotNil(key, "у пункта «\(parameter.title)» нет поля модели")
            XCTAssertEqual(key?.rawValue, parameter.id, "идентификатор должен совпадать с флагом")
        }
        // И наоборот: каждое поле модели есть в форме — иначе параметр можно
        // задать из кода, но не из интерфейса.
        let catalogIDs = Set(ContainerParameterCatalog.advanced.map(\.id))
        XCTAssertEqual(keys, catalogIDs)
    }

    func testEveryParameterHasShortHelp() {
        for parameter in ContainerParameterCatalog.all {
            let sentences = parameter.help
                .split(whereSeparator: { $0 == "." || $0 == "!" || $0 == "?" })
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            XCTAssertFalse(parameter.help.isEmpty, "у «\(parameter.title)» нет объяснения")
            XCTAssertLessThanOrEqual(
                sentences.count, 4,
                "у «\(parameter.title)» объяснение длиннее четырёх предложений"
            )
            // Текст для человека, а не выдержка из документации ядра.
            for word in ["cgroup", "namespace", "seccomp"] {
                XCTAssertFalse(
                    parameter.help.lowercased().contains(word),
                    "в объяснении «\(parameter.title)» есть слово \(word)"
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
            XCTAssertFalse(title.isEmpty)
            XCTAssertNotEqual(title, key.rawValue, "название должно быть человеческим: \(key.rawValue)")
        }
    }

    func testGroupsAreNotEmpty() {
        for group in ContainerParameter.Group.allCases where group != .basic {
            XCTAssertFalse(
                ContainerParameterCatalog.parameters(in: group).isEmpty,
                "группа «\(group.title)» пустая"
            )
        }
    }
}
