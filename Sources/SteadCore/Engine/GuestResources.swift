// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Ресурсы виртуальной машины: RAM гостя и число ядер.
///
/// Пользователь их не выбирает — ресурсы фиксированные: 2048 МБ и 2 vCPU.
/// Прежние сохранённые значения (`GuestResourceStore`) игнорируются при старте.
public struct GuestResources: Equatable, Sendable, Codable {
    /// Фиксированная память гостя для любого запуска движка.
    public static let fixedMemoryMB = 2048
    /// Фиксированное число vCPU гостя для любого запуска движка.
    public static let fixedCPUCount = 2
    /// Единственная конфигурация ВМ, которую использует приложение.
    public static let fixed = GuestResources(
        memoryMB: fixedMemoryMB,
        cpuCount: fixedCPUCount
    )

    /// Два ядра — прежнее значение по умолчанию: его же писал снимок.
    public static let defaultCPUCount = fixedCPUCount
    /// Меньше одного ядра гостя не бывает.
    public static let minimumCPUCount = 1
    /// Больше четырёх ядер под TCI гостю не даём: прежний ползунок кончался
    /// здесь, а лишние vCPU в однопоточном эмуляторе только переключаются.
    public static let maximumCPUCount = 4

    public var memoryMB: Int
    public var cpuCount: Int

    public init(memoryMB: Int, cpuCount: Int = GuestResources.defaultCPUCount) {
        self.memoryMB = memoryMB
        self.cpuCount = cpuCount
    }

    /// Гигабайты для сообщения: «2», «3», «1.5».
    ///
    /// Подстановка идёт текстом, потому что в шаблоне стоит `%@ ГБ`: число
    /// с дробной частью не влезает в `%d`, а единица «ГБ» склоняется по-разному
    /// в русском и английском.
    public static func gigabytes(_ memoryMB: Int) -> String {
        if memoryMB % 1024 == 0 {
            return String(memoryMB / 1024)
        }
        return String(format: "%.1f", Double(memoryMB) / 1024.0)
    }
}

/// Почему запрошенные ресурсы не приняты.
///
/// Отказ ничего не исправляет молча: недопустимое значение не сохраняется,
/// прежнее остаётся, а человек видит причину у поля.
public enum ResourceRejection: Equatable, Sendable {
    case memoryBelowMinimum(requestedMB: Int, minimumMB: Int)
    case memoryAboveLimit(requestedMB: Int, limitMB: Int)
    case memoryNotOnStep(requestedMB: Int, stepMB: Int)
    case cpuBelowMinimum(requested: Int, minimum: Int)
    case cpuAboveLimit(requested: Int, limit: Int)

    /// Текст для экрана у поля.
    public var message: LocalizedMessage {
        switch self {
        case .memoryBelowMinimum(_, let minimumMB):
            return LocalizedMessage("resources.memory.minimum", .number(minimumMB))
        case .memoryAboveLimit(_, let limitMB):
            return LocalizedMessage("resources.memory.limit", .number(limitMB))
        case .memoryNotOnStep(_, let stepMB):
            return LocalizedMessage("resources.memory.step", .number(stepMB))
        case .cpuBelowMinimum(_, let minimum):
            return LocalizedMessage("resources.cpu.minimum", .number(minimum))
        case .cpuAboveLimit(_, let limit):
            return LocalizedMessage("resources.cpu.limit", .number(limit))
        }
    }
}

/// Итог проверки запрошенных ресурсов.
public enum ResourceDecision: Equatable, Sendable {
    case accepted(GuestResources)
    case rejected(ResourceRejection)

    public var accepted: GuestResources? {
        if case .accepted(let resources) = self { return resources }
        return nil
    }

    public var rejection: ResourceRejection? {
        if case .rejected(let rejection) = self { return rejection }
        return nil
    }
}

/// Правила выбора RAM и ядер: честный предел и применение без сброса настройки.
public enum ResourcePolicy {
    /// Порог предупреждения — проверенная граница: 1024 МБ поднимается
    /// (рабочий дефолт), с 1536 МБ система убивала приложение за нехватку
    /// памяти. Всё выше 1024 — предупреждаем честно, а не только у 2560.
    public static let highMemoryWarningThresholdMB = 1536

    /// Предупреждение о близости к пределу iOS для выбранного размера RAM.
    /// `nil` — значение с запасом.
    public static func highMemoryWarning(memoryMB: Int) -> LocalizedMessage? {
        guard memoryMB >= highMemoryWarningThresholdMB else { return nil }
        return LocalizedMessage("resources.memory.warning")
    }

    /// Проверяет запрос против бюджета устройства. Ничего не подрезает:
    /// недопустимое значение отклоняется с причиной.
    public static func evaluate(
        memoryMB: Int,
        cpuCount: Int,
        budget: MemoryBudget
    ) -> ResourceDecision {
        if memoryMB < MemoryBudget.minimumGuestMemoryMB {
            return .rejected(.memoryBelowMinimum(
                requestedMB: memoryMB,
                minimumMB: MemoryBudget.minimumGuestMemoryMB
            ))
        }
        if memoryMB % MemoryBudget.memoryStepMB != 0 {
            return .rejected(.memoryNotOnStep(
                requestedMB: memoryMB,
                stepMB: MemoryBudget.memoryStepMB
            ))
        }
        if !budget.fits(guestMemoryMB: memoryMB) {
            return .rejected(.memoryAboveLimit(
                requestedMB: memoryMB,
                limitMB: budget.maxGuestMemoryMB
            ))
        }
        if cpuCount < GuestResources.minimumCPUCount {
            return .rejected(.cpuBelowMinimum(
                requested: cpuCount,
                minimum: GuestResources.minimumCPUCount
            ))
        }
        if cpuCount > GuestResources.maximumCPUCount {
            return .rejected(.cpuAboveLimit(
                requested: cpuCount,
                limit: GuestResources.maximumCPUCount
            ))
        }
        return .accepted(GuestResources(memoryMB: memoryMB, cpuCount: cpuCount))
    }

    /// Что сказать человеку о принятом изменении: оно применится при
    /// следующем запуске движка, потому что смена RAM/ядер — это новая
    /// конфигурация ВМ, а снимок и живой процесс остаются на прежней.
    public static func pendingNotice(
        running: GuestResources,
        requested: GuestResources
    ) -> LocalizedMessage? {
        let memoryChanged = running.memoryMB != requested.memoryMB
        let cpuChanged = running.cpuCount != requested.cpuCount
        switch (memoryChanged, cpuChanged) {
        case (false, false):
            return nil
        case (true, false):
            return LocalizedMessage(
                "resources.pending.memory",
                .text(GuestResources.gigabytes(requested.memoryMB)),
                .text(GuestResources.gigabytes(running.memoryMB))
            )
        case (false, true):
            return LocalizedMessage(
                "resources.pending.cpu",
                .number(requested.cpuCount),
                .number(running.cpuCount)
            )
        case (true, true):
            return LocalizedMessage(
                "resources.pending.both",
                .text(GuestResources.gigabytes(requested.memoryMB)),
                .number(requested.cpuCount),
                .text(GuestResources.gigabytes(running.memoryMB)),
                .number(running.cpuCount)
            )
        }
    }

    /// Новый размер не поднялся — вернуться к последнему рабочему значению.
    /// `nil` — возвращаться некуда или запрошенное и так рабочее.
    ///
    /// Автоматический откат не выбирает максимум устройства и значения выше
    /// рабочего дефолта: он сам упирается в jetsam. Если рабочего значения
    /// в проверенной границе нет — честнее предложить меньшее, а не поднимать
    /// память туда, где систему она уже убивала.
    public static func rollback(
        failed: GuestResources,
        working: GuestResources?,
        budget: MemoryBudget
    ) -> GuestResources? {
        guard let working, working != failed else { return nil }
        guard working.memoryMB <= budget.recommendedGuestMemoryMB else { return nil }
        guard budget.fits(guestMemoryMB: working.memoryMB),
              working.cpuCount >= GuestResources.minimumCPUCount,
              working.cpuCount <= GuestResources.maximumCPUCount else { return nil }
        return working
    }

    /// Сообщение об откате: что пытались поднять, что вернули, снимки целы.
    public static func rollbackNotice(
        failed: GuestResources,
        restored: GuestResources
    ) -> LocalizedMessage {
        LocalizedMessage(
            "resources.rollback",
            .text(GuestResources.gigabytes(failed.memoryMB)),
            .number(failed.cpuCount),
            .text(GuestResources.gigabytes(restored.memoryMB)),
            .number(restored.cpuCount)
        )
    }
}

/// Хранилище выбранных ресурсов и последней рабочей конфигурации.
///
/// Один ключ на запись и чтение (`steadGuestResources`). Прежний ключ только
/// для памяти (`steadGuestMemoryMB`) читается как запасной путь миграции, но
/// больше не пишется — иначе значения снова разошлись бы по двум файлам.
public struct GuestResourceStore {
    public static let resourcesKey = "steadGuestResources"
    public static let workingKey = "steadGuestResourcesWorking"
    public static let proposalKey = "steadGuestMemoryProposal"
    public static let legacyMemoryKey = "steadGuestMemoryMB"
    public static let legacyCPUKey = "steadGuestCPUs"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Ресурсы движка теперь фиксированные. Старый выбор человека и прежние
    /// ключи миграции больше не читаются: при первом обращении молча заменяем
    /// их на фиксированную конфигурацию, без вопросов и без подрезки.
    public func load(budget: MemoryBudget) -> GuestResources {
        let fixed = GuestResources.fixed
        save(fixed)
        defaults.removeObject(forKey: Self.legacyMemoryKey)
        defaults.removeObject(forKey: Self.legacyCPUKey)
        defaults.removeObject(forKey: Self.proposalKey)
        defaults.removeObject(forKey: Self.workingKey)
        return fixed
    }

    public func save(_ resources: GuestResources) {
        guard let data = try? JSONEncoder().encode(resources) else { return }
        defaults.set(data, forKey: Self.resourcesKey)
    }

    /// Конфигурация, с которой движок последний раз дошёл до готовности:
    /// к ней возвращаемся, если новый размер не поднялся.
    public func loadWorking() -> GuestResources? {
        guard let data = defaults.data(forKey: Self.workingKey) else { return nil }
        return try? JSONDecoder().decode(GuestResources.self, from: data)
    }

    public func saveWorking(_ resources: GuestResources) {
        guard let data = try? JSONEncoder().encode(resources) else { return }
        defaults.set(data, forKey: Self.workingKey)
    }

    /// Запись «с этим значением не поднялось, предлагаю меньшее». Выбор
    /// человека она не переписывает: меньшее значение сохраняется отдельно и
    /// только после его согласия.
    public func loadProposal() -> MemoryProposal? {
        guard let data = defaults.data(forKey: Self.proposalKey) else { return nil }
        guard let proposal = try? JSONDecoder().decode(MemoryProposal.self, from: data) else {
            return nil
        }
        guard proposal.proposedMB < proposal.failedMB else { return nil }
        return proposal
    }

    public func saveProposal(_ proposal: MemoryProposal) {
        guard let data = try? JSONEncoder().encode(proposal) else { return }
        defaults.set(data, forKey: Self.proposalKey)
    }

    public func clearProposal() {
        defaults.removeObject(forKey: Self.proposalKey)
    }
}

/// «С [failedMB] МБ память не поднялась; предлагаю [proposedMB]».
///
/// Хранится отдельно от выбранных ресурсов: приложение не переписывает выбор
/// человека без согласия, а держит предложение и рабочий объём на время подъёма.
public struct MemoryProposal: Codable, Equatable, Sendable {
    public var failedMB: Int
    public var proposedMB: Int

    public init(failedMB: Int, proposedMB: Int) {
        self.failedMB = failedMB
        self.proposedMB = proposedMB
    }

    /// Честное сообщение о неудачном подъёме и предложенном меньшем объёме.
    public var notice: LocalizedMessage {
        LocalizedMessage(
            "boot.memory.reduced",
            .number(failedMB),
            .number(proposedMB)
        )
    }
}
