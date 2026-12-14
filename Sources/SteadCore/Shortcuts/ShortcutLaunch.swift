// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что делать по ссылке прямо сейчас — с поправкой на состояние среды.
///
/// Ярлык нажимают при закрытом приложении, а значит и при выключенном Docker.
/// Обещать «запустилось мгновенно» нельзя, но и терять намерение человека тоже:
/// поэтому решение — отдельное правило, а не `if` в обработчике ссылки.
public enum LaunchPlan: Equatable, Sendable {
    /// Среда готова — запускаем сразу.
    case startNow
    /// Среда уже поднимается (`preparing`/`booting`): запуск в очередь, он пойдёт
    /// после готовности демона. Намерение не теряется и не требует второго тапа.
    case queueUntilReady
    /// Среда стоит или на паузе: поднимаем её обычным путём (`ensureEngineReady`),
    /// а не в обход — иначе ярлык стал бы вторым способом старта.
    case waitForEngine
    /// Уже запущено или запускается: ничего не делаем, показываем состояние.
    case alreadyRunning

    /// Нужно ли дождаться среды перед запуском.
    public var waitsForEngine: Bool {
        switch self {
        case .waitForEngine, .queueUntilReady: return true
        case .startNow, .alreadyRunning: return false
        }
    }
}

/// Правило «по ссылке при таком состоянии среды»: чистая функция.
public enum ShortcutLaunch {
    /// - Parameters:
    ///   - isRunning: контейнер (для группы — все участники) уже живёт.
    ///   - engineState: состояние среды на момент тапа.
    public static func plan(isRunning: Bool, engineState: EngineState) -> LaunchPlan {
        // Повторный тап по ярлыку не перезапускает: иначе иконка на домашнем
        // экране работала бы как «перезагрузка», и это было бы неприятной
        // неожиданностью.
        if isRunning { return .alreadyRunning }
        switch engineState {
        case .ready:
            return .startNow
        case .preparing, .booting:
            return .queueUntilReady
        case .stopped, .paused, .failed:
            return .waitForEngine
        }
    }
}

/// Итог запуска группы: сколько поднялось, кто не смог и почему.
///
/// Отчёт — часть продукта. «Группа запущена» при двух упавших участниках —
/// ложь, из-за которой человек идёт в приложение искать виновника глазами.
public struct GroupStartReport: Equatable, Sendable {
    public var groupName: String
    /// Имена запущенных участников (то, что видит человек).
    public var started: [String]
    /// Имена тех, кто не поднялся: причина у каждой карточки своя.
    public var failed: [String]

    public init(groupName: String, started: [String], failed: [String]) {
        self.groupName = groupName
        self.started = started
        self.failed = failed
    }

    /// Все участники поднялись.
    public var isComplete: Bool { failed.isEmpty }

    /// Никто не поднялся: отдельная формулировка, чтобы не «запущено 0 из 3».
    public var isTotalFailure: Bool { started.isEmpty && !failed.isEmpty }

    public var total: Int { started.count + failed.count }

    /// Текст для экрана: короткий итог с именами.
    public var message: LocalizedMessage {
        if isComplete {
            return LocalizedMessage("shortcut.group.report.full", .text(groupName), .number(total))
        }
        if isTotalFailure {
            return LocalizedMessage(
                "shortcut.group.report.none",
                .text(groupName),
                .text(failed.joined(separator: ", "))
            )
        }
        return LocalizedMessage(
            "shortcut.group.report.partial",
            .number(started.count),
            .number(total),
            .text(failed.joined(separator: ", "))
        )
    }
}

/// Сборка отчёта по группе из того, что случилось на самом деле.
public enum GroupStartReportBuilder {
    /// - Parameters:
    ///   - requested: участники в порядке группы (те, кого просили запустить).
    ///   - isLive: контейнер участника жив сейчас.
    ///   - isQueued: участник ещё в очереди запуска — он не «упал», он в работе.
    ///
    /// Участник, который не жив и не в очереди, считается неудачей: причина
    /// лежит в `startFailures` и показывается на карточке.
    public static func make(
        groupName: String,
        requested: [CatalogService],
        isLive: (CatalogService) -> Bool,
        isQueued: (CatalogService) -> Bool = { _ in false }
    ) -> GroupStartReport {
        var started: [String] = []
        var failed: [String] = []
        for service in requested {
            let name = service.resolvedDisplayName
            if isLive(service) || isQueued(service) {
                started.append(name)
            } else {
                failed.append(name)
            }
        }
        return GroupStartReport(groupName: groupName, started: started, failed: failed)
    }
}
