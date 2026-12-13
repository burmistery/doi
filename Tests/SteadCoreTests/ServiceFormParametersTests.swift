// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Переменные среды, память и интерактивный режим добавляются из списка
/// параметров и попадают в сервис — или не попадают, если пункт не добавлен.
///
/// Проверка идёт до тела `POST /containers/create`: «добавил через список, а
/// значение не ушло» видно здесь, без устройства.
final class ServiceFormParametersTests: XCTestCase {
    private func parameter(_ field: ContainerParameter.Field) throws -> ContainerParameter {
        let parameter = ContainerParameterCatalog.parameter(id: field.rawValue)
        return try XCTUnwrap(parameter)
    }

    /// Базовый экран: имя, образ, порт, папка. Ни переменных, ни памяти сверх
    /// обычного лимита, ни терминала.
    func testEmptyFormKeepsOnlyBaseFields() {
        let form = ServiceFormParameters()

        XCTAssertTrue(form.selected.isEmpty)
        XCTAssertEqual(form.effectiveEnvironment, [])
        XCTAssertEqual(form.effectiveMemoryMB, ServiceDraft.defaultMemoryMB)
        XCTAssertFalse(form.effectiveInteractive)
        XCTAssertEqual(form.effectiveShell, "")
    }

    func testAddedEnvironmentReachesTheContainer() throws {
        var form = ServiceFormParameters()
        form.add(try parameter(.environment))
        // Добавленный пункт сразу даёт строку для ввода.
        XCTAssertEqual(form.environment, [""])

        form.environment = ["TZ=Europe/Moscow", "  ", "LANG=C"]

        var draft = ServiceDraft(image: "busybox")
        form.apply(to: &draft)
        XCTAssertEqual(draft.environment, ["TZ=Europe/Moscow", "LANG=C"])

        let service = try draft.makeService(id: "custom-env")
        XCTAssertEqual(service.environment, ["TZ": "Europe/Moscow", "LANG": "C"])

        let request = try ContainerCreateSpec(
            image: service.imageReference,
            environment: service.environment,
            memoryMB: service.memoryLimitMB
        ).request()
        XCTAssertEqual(request.environment, ["LANG=C", "TZ=Europe/Moscow"])
    }

    func testMemoryLimitOnlyAppliesWhenAdded() throws {
        var form = ServiceFormParameters()
        form.memoryMB = 512
        // Пункт не добавлен — значение не уходит: действует обычный лимит.
        XCTAssertEqual(form.effectiveMemoryMB, ServiceDraft.defaultMemoryMB)

        form.add(try parameter(.memory))
        form.memoryMB = 512
        XCTAssertEqual(form.effectiveMemoryMB, 512)

        var draft = ServiceDraft(image: "busybox")
        form.apply(to: &draft)
        let service = try draft.makeService(id: "custom-memory")
        XCTAssertEqual(service.memoryLimitMB, 512)

        let request = try ContainerCreateSpec(
            image: service.imageReference,
            memoryMB: service.memoryLimitMB
        ).request()
        XCTAssertEqual(request.hostConfig.memoryBytes, 512_000_000)
    }

    func testInteractiveTurnsTheTerminalOnAndOff() throws {
        var form = ServiceFormParameters()
        form.add(try parameter(.interactive))
        // Добавил пункт — режим сразу включён, иначе пункт ничего не делает.
        XCTAssertTrue(form.interactive)
        XCTAssertTrue(form.effectiveInteractive)

        form.shell = "/bin/sh"
        var draft = ServiceDraft(image: "busybox")
        form.apply(to: &draft)
        XCTAssertTrue(draft.interactive)
        XCTAssertEqual(draft.shell, "/bin/sh")
        let service = try draft.makeService(id: "custom-it")
        XCTAssertTrue(service.interactive)

        // Убрали пункт — терминал выключен, оболочка не осталась висеть.
        form.remove(id: ContainerParameter.Field.interactive.rawValue)
        XCTAssertFalse(form.interactive)
        XCTAssertEqual(form.effectiveShell, "")
        draft = ServiceDraft(image: "busybox")
        form.apply(to: &draft)
        XCTAssertFalse(draft.interactive)
        XCTAssertEqual(draft.shell, "")
    }

    func testRemovedEnvironmentDoesNotLeakIntoTheService() throws {
        var form = ServiceFormParameters()
        form.add(try parameter(.environment))
        form.environment = ["SECRET=1"]
        form.remove(id: ContainerParameter.Field.environment.rawValue)

        XCTAssertEqual(form.environment, [])
        var draft = ServiceDraft(image: "busybox")
        form.apply(to: &draft)
        XCTAssertEqual(draft.environment, [])
        XCTAssertTrue(try draft.makeService(id: "custom-empty").environment.isEmpty)
    }

    /// Переменных среды можно добавить сколько угодно: каждый выбор — ещё одна
    /// пара «ключ=значение» в том же пункте. Остальные пункты стоят по одному.
    func testEnvironmentIsRepeatableOtherFieldsAreNot() throws {
        var form = ServiceFormParameters()
        form.add(try parameter(.environment))
        form.add(try parameter(.environment))
        XCTAssertEqual(form.selected, [ContainerParameter.Field.environment.rawValue])
        XCTAssertEqual(form.environment.count, 2)

        form.add(try parameter(.memory))
        form.add(try parameter(.memory))
        XCTAssertEqual(
            form.selected,
            [
                ContainerParameter.Field.environment.rawValue,
                ContainerParameter.Field.memory.rawValue
            ]
        )
    }

    /// Правка сохранённого сервиса: в форме сразу видно, что у него задано.
    func testExistingServiceIsShownWithItsAddedFields() throws {
        let service = try ServiceDraft(
            image: "busybox",
            environment: ["TZ=Europe/Moscow"],
            memoryMB: 512,
            interactive: true,
            shell: "/bin/sh",
            options: ContainerOptions(dns: ["1.1.1.1"])
        ).makeService(id: "custom-saved")

        let form = ServiceFormParameters(service: service)
        XCTAssertEqual(
            form.selected,
            [
                ContainerOptions.Key.dns.rawValue,
                ContainerParameter.Field.environment.rawValue,
                ContainerParameter.Field.memory.rawValue,
                ContainerParameter.Field.interactive.rawValue
            ]
        )
        XCTAssertEqual(form.environment, ["TZ=Europe/Moscow"])
        XCTAssertEqual(form.memoryMB, 512)
        XCTAssertTrue(form.interactive)
        XCTAssertEqual(form.shell, "/bin/sh")
    }

    /// Сервис без этих полей не показывает лишних пунктов: базовый экран правки
    /// такой же короткий, как экран создания.
    func testPlainServiceShowsNoExtraFields() throws {
        let service = try ServiceDraft(image: "nginx:alpine").makeService(id: "custom-plain")
        let form = ServiceFormParameters(service: service)
        XCTAssertTrue(form.selected.isEmpty)
        XCTAssertEqual(form.memoryMB, ServiceDraft.defaultMemoryMB)
    }
}
