// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import AppIntents
import SteadCore

/// Интенты для «Команд»: то, из чего человек делает ярлык на домашнем экране.
///
/// iOS не позволяет приложению положить иконку самому, но позволяет объявить
/// действия — они сразу видны в «Командах», без импорта файлов, и человек
/// добавляет нужное иконкой («+» → «Добавить на экран „Домой“»). Всё остальное
/// (перетаскивание контейнера на рабочий стол, WebClip с `stead://`) iOS не даёт;
/// поэтому основной путь — здесь.
///
/// Интенты не заводят второго пути в модель: они собирают ту же ссылку
/// `stead://…` и отдают её `AppModel.handle`, где живут правила «уже запущено»,
/// «среда грузится — в очередь» и «контейнер удалён — вот причина».

// MARK: - Сущности

/// Контейнер (сервис) как значение параметра интента.
///
/// `id` — стабильный идентификатор сервиса: переименование не ломает уже
/// созданный ярлык.
struct SteadContainerEntity: AppEntity, Sendable {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Контейнер Stead"
    static let defaultQuery = SteadContainerQuery()

    /// `CatalogService.id`.
    var id: String
    /// Имя на экране: переименование не меняет `id`.
    var title: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)")
    }
}

/// Группа как значение параметра интента.
struct SteadGroupEntity: AppEntity, Sendable {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Группа Stead"
    static let defaultQuery = SteadGroupQuery()

    var id: String
    var title: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)")
    }
}

// MARK: - Запросы значений

/// Список контейнеров для выбора в «Командах».
///
/// Порядок — как в приложении: карточки, а не алфавит, чтобы человек искал
/// привычное место.
struct SteadContainerQuery: EntityQuery, Sendable {
    func entities(for identifiers: [String]) async throws -> [SteadContainerEntity] {
        let services = await MainActor.run { AppModel.shared.allServices }
        return services
            .filter { identifiers.contains($0.id) }
            .map { SteadContainerEntity(id: $0.id, title: $0.resolvedDisplayName) }
    }

    func suggestedEntities() async throws -> [SteadContainerEntity] {
        let services = await MainActor.run { AppModel.shared.allServices }
        return services.map { SteadContainerEntity(id: $0.id, title: $0.resolvedDisplayName) }
    }
}

struct SteadGroupQuery: EntityQuery, Sendable {
    func entities(for identifiers: [String]) async throws -> [SteadGroupEntity] {
        let groups = await MainActor.run { AppModel.shared.groups }
        return groups
            .filter { identifiers.contains($0.id) }
            .map { SteadGroupEntity(id: $0.id, title: $0.name) }
    }

    func suggestedEntities() async throws -> [SteadGroupEntity] {
        let groups = await MainActor.run { AppModel.shared.groups }
        return groups.map { SteadGroupEntity(id: $0.id, title: $0.name) }
    }
}

// MARK: - Действия

/// «Запустить контейнер»: открывает приложение и поднимает выбранный контейнер.
///
/// С открытием приложения — осознанно: человек тапает ярлык на домашнем экране и
/// ждёт увидеть прогресс запуска, а не молчание в фоне.
struct StartContainerIntent: AppIntent, Sendable {
    static let title: LocalizedStringResource = "Запустить контейнер Stead"
    static let description = IntentDescription(
        "Открывает Stead и запускает выбранный контейнер."
    )
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Контейнер")
    var container: SteadContainerEntity

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let title = container.title
        await MainActor.run {
            AppModel.shared.handle(
                SteadDeepLink(kind: .container, id: container.id, action: .start)
            )
        }
        return .result(value: title)
    }

    static var parameterSummary: some ParameterSummary {
        Summary("Запустить \(\.$container)")
    }
}

/// «Запустить группу»: все участники, с отчётом о частичных сбоях.
struct StartGroupIntent: AppIntent, Sendable {
    static let title: LocalizedStringResource = "Запустить группу Stead"
    static let description = IntentDescription(
        "Открывает Stead и запускает все контейнеры выбранной группы."
    )
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Группа")
    var group: SteadGroupEntity

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let title = group.title
        await MainActor.run {
            AppModel.shared.handle(
                SteadDeepLink(kind: .group, id: group.id, action: .start)
            )
        }
        return .result(value: title)
    }

    static var parameterSummary: some ParameterSummary {
        Summary("Запустить \(\.$group)")
    }
}

/// «Статус среды»: текст для условий в автоматизациях.
///
/// Возвращает слова, а не код: в «Командах» результат показывается человеку и
/// сравнивается в условиях, поэтому `ready`/`booting`/`failed` — с подписью.
struct EnvironmentStatusIntent: AppIntent, Sendable {
    static let title: LocalizedStringResource = "Статус среды Stead"
    static let description = IntentDescription(
        "Возвращает состояние Docker в Stead: готов, грузится или ошибка."
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let status = await MainActor.run { () -> String in
            let model = AppModel.shared
            let running = model.allServices.filter { model.isContainerLive(serviceID: $0.id) }
            let state = model.engineState
            return "\(state.rawValue): \(running.count)"
        }
        return .result(value: status)
    }
}

/// Что видно в «Командах» без настройки: два действия, которые нужны чаще всего.
///
/// `AppShortcutsProvider` — штатный способ показать действия сразу после
/// установки; больше четырёх подсказок iOS всё равно не покажет.
struct SteadShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartContainerIntent(),
            phrases: [
                "Запустить контейнер в \(.applicationName)",
                "Start a container in \(.applicationName)",
            ],
            shortTitle: "Запустить контейнер",
            systemImageName: "play.circle"
        )
        AppShortcut(
            intent: StartGroupIntent(),
            phrases: [
                "Запустить группу в \(.applicationName)",
                "Start a group in \(.applicationName)",
            ],
            shortTitle: "Запустить группу",
            systemImageName: "square.stack.3d.up"
        )
        AppShortcut(
            intent: EnvironmentStatusIntent(),
            phrases: [
                "Статус среды \(.applicationName)",
                "Environment status of \(.applicationName)",
            ],
            shortTitle: "Статус среды",
            systemImageName: "gauge.with.dots.needle.bottom.50percent"
        )
    }
}
