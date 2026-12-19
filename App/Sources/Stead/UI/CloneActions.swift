import Foundation
import SteadCore

/// Имена копий: «оригинал-1», «оригинал-2» и т.д. — первое свободное.
enum CloneNaming {
    private static let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")

    static func nextAppName(base raw: String, existing: Set<String>) -> String {
        let source = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var safe = String((source.isEmpty ? "container" : source).unicodeScalars.map { scalar in
            allowed.contains(scalar) ? Character(scalar) : "-"
        })
        while safe.first == "-" || safe.first == "." { safe.removeFirst() }
        if safe.isEmpty { safe = "container" }
        if safe.count > 56 { safe = String(safe.prefix(56)) }
        var index = 1
        while true {
            let candidate = "\(safe)-\(index)"
            if !existing.contains(candidate) { return candidate }
            index += 1
        }
    }

    static func nextGroupName(base raw: String, existing: Set<String>) -> String {
        let source = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = source.isEmpty ? "Группа" : source
        var index = 1
        while true {
            let candidate = "\(base)-\(index)"
            if !existing.contains(candidate) { return candidate }
            index += 1
        }
    }
}

extension EngineController {
    /// Копия приложения без экрана ввода имени: имя `<оригинал>-1/-2`.
    /// Возвращает nil при успехе или текст ошибки.
    @MainActor
    func cloneContainerDirect(_ row: ContainerRow) -> String? {
        guard canLocalOperate else {
            return operationError ?? "Дождитесь завершения текущей операции"
        }
        guard let localID = row.localID,
              let local = localContainers.first(where: { $0.id == localID }) else {
            return "клон возможен только для контейнера, созданного в приложении"
        }
        let base = local.name.isEmpty ? row.displayName : local.name
        let name = CloneNaming.nextAppName(base: base, existing: Set(localContainers.map(\.name)))
        let id = cloneContainer(row, newName: name)
        if id == nil {
            return operationError ?? "Не удалось создать копию"
        }
        return nil
    }

    /// Копия группы без экрана ввода имени: имя `<группа>-1/-2`.
    @MainActor
    func cloneGroupDirect(_ group: LocalGroup) async -> String? {
        let name = CloneNaming.nextGroupName(base: group.name, existing: Set(containerGroups.map(\.name)))
        return await cloneGroup(name: group.name, to: name)
    }
}
