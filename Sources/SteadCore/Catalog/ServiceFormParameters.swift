// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что человек добавил из списка параметров и что ввёл в «свои» поля формы.
///
/// Владелец просил убрать переменные среды, память и интерактивный режим с
/// базового экрана: базовый экран — имя, образ, порт и папка, а всё остальное
/// добавляется через «+ Добавить параметр». Здесь решается, что из этого попадёт
/// в сервис: поле, которое не добавили, значений не даёт вовсе.
///
/// Модель живёт в ядре, а не в форме: «добавил через список — значение ушло в
/// `docker inspect`» проверяется тестами на Linux, без сборки приложения.
public struct ServiceFormParameters: Equatable, Sendable {
    /// Идентификаторы добавленных пунктов каталога — в порядке добавления.
    public private(set) var selected: [String]
    /// Переменные среды строками `КЛЮЧ=значение`; в сервис идут, только если
    /// пункт «Переменные среды» добавлен.
    public var environment: [String]
    /// Лимит памяти в мебибайтах: действует, только если пункт добавлен.
    public var memoryMB: Int
    /// Интерактивный режим: терминал у контейнера.
    public var interactive: Bool
    /// Оболочка терминала; пусто — `/bin/sh`.
    public var shell: String

    public init(
        selected: [String] = [],
        environment: [String] = [],
        memoryMB: Int = ServiceDraft.defaultMemoryMB,
        interactive: Bool = false,
        shell: String = ""
    ) {
        self.selected = selected
        self.environment = environment
        self.memoryMB = memoryMB
        self.interactive = interactive
        self.shell = shell
    }

    /// Что показать в форме при правке сервиса: только то, что у него задано.
    ///
    /// Память считается заданной, если она отличается от обычного лимита:
    /// отличить «256 по умолчанию» от «человек выбрал 256» в записи нельзя, и
    /// лишний пункт на экране хуже, чем пропущенный: значение при этом не
    /// теряется — оно остаётся обычным лимитом.
    public init(service: CatalogService) {
        var selected = service.options?.assignedKeys.map(\.rawValue) ?? []
        if !service.environment.isEmpty {
            selected.append(ContainerParameter.Field.environment.rawValue)
        }
        if service.memoryLimitMB != ServiceDraft.defaultMemoryMB {
            selected.append(ContainerParameter.Field.memory.rawValue)
        }
        if service.interactive {
            selected.append(ContainerParameter.Field.interactive.rawValue)
        }
        self.init(
            selected: selected,
            environment: service.environment
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" },
            memoryMB: service.memoryLimitMB,
            interactive: service.interactive,
            shell: service.shell ?? ""
        )
    }

    /// Пункт добавлен в форму.
    public func isSelected(id: String) -> Bool {
        selected.contains(id)
    }

    /// «Своё» поле добавлено: от этого зависит, уходит ли его значение в сервис.
    public func isSelected(_ field: ContainerParameter.Field) -> Bool {
        isSelected(id: field.rawValue)
    }

    /// Добавляет пункт из списка параметров.
    ///
    /// Добавленный пункт сразу что-то значит: у переменных среды появляется
    /// строка для ввода, интерактивный режим включается, память остаётся на
    /// обычном лимите, пока человек его не поменял.
    ///
    /// «Переменные среды» можно добавлять сколько угодно раз: каждый выбор —
    /// ещё одна пара «ключ=значение», а не второй пункт формы. Остальные пункты
    /// появляются один раз.
    public mutating func add(_ parameter: ContainerParameter) {
        if !isSelected(id: parameter.id) { selected.append(parameter.id) }
        switch parameter.field {
        case .environment:
            // Переменных среды сколько угодно: повторный выбор — ещё одна пара,
            // а не второй пункт формы.
            environment.append("")
        case .interactive:
            interactive = true
        case .memory, .none:
            break
        }
    }

    /// Убирает пункт вместе со значением: иначе значение ушло бы в запрос
    /// невидимым, а память и интерактив остались бы включёнными без пункта.
    public mutating func remove(id: String) {
        selected.removeAll { $0 == id }
        guard let field = ContainerParameter.Field(rawValue: id) else { return }
        switch field {
        case .environment:
            environment = []
        case .memory:
            memoryMB = ServiceDraft.defaultMemoryMB
        case .interactive:
            interactive = false
            shell = ""
        }
    }

    /// Переменные среды, которые действительно пойдут в контейнер.
    public var effectiveEnvironment: [String] {
        guard isSelected(.environment) else { return [] }
        return environment.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// Лимит памяти: без добавленного пункта — обычный.
    public var effectiveMemoryMB: Int {
        isSelected(.memory) ? memoryMB : ServiceDraft.defaultMemoryMB
    }

    /// Интерактивный режим: без добавленного пункта выключен.
    public var effectiveInteractive: Bool {
        isSelected(.interactive) && interactive
    }

    /// Оболочка терминала: нужна только интерактивному контейнеру.
    public var effectiveShell: String {
        effectiveInteractive ? shell : ""
    }

    /// Переносит добавленное в черновик сервиса.
    ///
    /// Один переход вместо пяти присваиваний в форме: забытое поле здесь было
    /// бы невидимой настройкой, которая уходит в `docker inspect`.
    public func apply(to draft: inout ServiceDraft) {
        draft.environment = effectiveEnvironment
        draft.memoryMB = effectiveMemoryMB
        draft.interactive = effectiveInteractive
        draft.shell = effectiveShell
    }
}
