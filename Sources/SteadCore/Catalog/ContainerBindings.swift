// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Привязки сервисов к контейнерам (`bindings.json`) после сброса rw-слоя.
///
/// Файл при сбросе не переписывается (критерий этапа 1: `bindings.json`
/// остаётся побайтно цел), но id, которого нет в снимке Docker, больше не
/// действует: старт и остановка не должны пытаться работать с чужим id, а
/// контейнеры-сироты не удаляются молча. После следующего запуска сервиса
/// привязка перезаписывается новым контейнером.
public enum ContainerBindings {
    /// Только живые привязки: `serviceID → containerID`, где контейнер есть
    /// в текущем снимке Docker.
    public static func live(
        _ bindings: [String: String],
        containers: [ContainerSummary]
    ) -> [String: String] {
        let ids = Set(containers.map(\.id))
        return bindings.filter { ids.contains($0.value) }
    }

    /// Есть ли контейнер с этим id в снимке.
    public static func isLive(_ containerID: String, in containers: [ContainerSummary]) -> Bool {
        containers.contains { $0.id == containerID }
    }

    /// Услуги с устаревшей привязкой — для журнала и сверки.
    public static func staleServiceIDs(
        _ bindings: [String: String],
        containers: [ContainerSummary]
    ) -> [String] {
        let ids = Set(containers.map(\.id))
        return bindings.filter { !ids.contains($0.value) }.keys.sorted()
    }
}
