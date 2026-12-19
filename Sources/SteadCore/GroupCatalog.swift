// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Сеть Docker в виде, нужном для сверки с локальными группами.
public struct GroupNetworkInfo: Equatable, Sendable {
    public var name: String
    public var driver: String?

    public init(name: String, driver: String? = nil) {
        self.name = name
        self.driver = driver
    }
}

/// Восстановленное отображение «имя группы → имя сети Docker».
public struct GroupNetworkMapping: Equatable, Sendable {
    public var display: String
    public var network: String

    public init(display: String, network: String) {
        self.display = display
        self.network = network
    }
}

/// Группа, для которой сеть Docker создать не удалось. Сама группа при этом
/// остаётся в списке — ошибка сети не должна прятать приложение из UI.
public struct GroupNetworkFailure: Equatable, Sendable {
    public var display: String
    public var network: String
    public var message: String

    public init(display: String, network: String, message: String) {
        self.display = display
        self.network = network
        self.message = message
    }
}

public struct GroupCatalogReconcileResult: Equatable, Sendable {
    /// Все локальные группы (включая те, чью сеть создать не удалось), плюс
    /// группы, известные по отображению сетей. Отсортированы по имени.
    public var groups: [LocalGroup]
    /// Отображения, восстановленные по локальной группе при потере карты.
    public var recoveredMappings: [GroupNetworkMapping]
    /// Сети, не являющиеся группами: служебные `stead-…`, чужие сети без
    /// известного отображения и т.п. В группы они не попадают.
    public var ignoredNetworks: [String]
    /// Сети, созданные в Docker для локальных групп.
    public var createdNetworks: [GroupNetworkMapping]
    /// Ошибки `createNetwork` по локальным группам.
    public var creationFailures: [GroupNetworkFailure]
}

/// Сверка локального списка групп с сетями Docker. Чистая логика без
/// обращения к Docker и UserDefaults — тестируется в SteadCore.
public enum GroupCatalogMerge {
    private static let systemNetworks: Set<String> = ["bridge", "host", "none"]

    public static func reconcile(
        local: [LocalGroup],
        networks: [GroupNetworkInfo],
        displayNameForNetwork: @Sendable (String) -> String?,
        existingNetworkNameForGroup: @Sendable (String) -> String?,
        networkNameForGroup: @Sendable (String) -> String,
        createNetwork: @Sendable (String) async -> String?
    ) async -> GroupCatalogReconcileResult {
        var groups: [String: LocalGroup] = [:]
        var ignored: [String] = []
        var recovered: [GroupNetworkMapping] = []
        var created: [GroupNetworkMapping] = []
        var failures: [GroupNetworkFailure] = []

        // Локальные группы — источник правды: они сохраняются всегда, даже
        // если сети в Docker нет или её не удалось создать.
        for group in local {
            groups[group.name] = group
        }

        let knownNetworkNames = Set(networks.map(\.name))
        for network in networks {
            let name = network.name
            if systemNetworks.contains(name) { continue }
            if (network.driver ?? "bridge") != "bridge" { continue }
            if let display = displayNameForNetwork(name), !display.isEmpty {
                if groups[display] == nil {
                    groups[display] = LocalGroup(name: display)
                }
                continue
            }
            // Карта отображений могла потеряться: восстанавливаем её по
            // локальной группе, если её сеть совпала с сетью Docker.
            if let localGroup = local.first(where: { existingNetworkNameForGroup($0.name) == name }) {
                if groups[localGroup.name] == nil {
                    groups[localGroup.name] = localGroup
                }
                recovered.append(GroupNetworkMapping(display: localGroup.name, network: name))
                continue
            }
            // Служебная сеть `stead-…` или чужая сеть без отображения не
            // должна становиться новой группой и перезаписывать локальный список.
            ignored.append(name)
        }

        for group in local {
            if let existing = existingNetworkNameForGroup(group.name),
               knownNetworkNames.contains(existing) {
                continue
            }
            let networkName = networkNameForGroup(group.name)
            if knownNetworkNames.contains(networkName) { continue }
            if let message = await createNetwork(networkName) {
                failures.append(
                    GroupNetworkFailure(display: group.name, network: networkName, message: message)
                )
            } else {
                created.append(GroupNetworkMapping(display: group.name, network: networkName))
            }
        }

        let sorted = groups.values.sorted { $0.name < $1.name }
        return GroupCatalogReconcileResult(
            groups: sorted,
            recoveredMappings: recovered,
            ignoredNetworks: ignored.sorted(),
            createdNetworks: created,
            creationFailures: failures
        )
    }
}
