// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что реестр рассказал о платформах образа.
///
/// Спрашиваем это **до** скачивания: `amd64`-образ на телефоне не запустится,
/// а качается целиком — сотни мегабайт ради сырого текста Docker на старте.
/// Источники ответа — `/distribution/{name}/json` (список платформ), сырой
/// манифест-список OCI (`manifests[].platform`) и `/images/{name}/json` уже
/// скачанного образа (`Architecture`/`Os`).
public struct ImagePlatformInfo: Equatable, Sendable {
    /// Единственная архитектура, на которой работает Stead.
    ///
    /// Эмуляция `amd64` через `binfmt` + `qemu-user` возможна, но её в продукте
    /// нет — это наше решение (`docs/scenarios.md`), поэтому остальные варианты
    /// отклоняем с объяснением, а не молча.
    public static let phone = "linux/arm64"

    /// Варианты вида `linux/arm64` и `linux/amd64`; пусто — реестр ничего не
    /// сказал.
    public var variants: [String]

    public init(variants: [String]) {
        self.variants = variants.map { $0.lowercased() }
    }

    public init(os: String, architecture: String) {
        self.init(variants: ["\(os)/\(architecture)"])
    }

    /// Запустится ли образ на телефоне. `nil` — судить не о чем (реестр не
    /// ответил): тогда проверка скачиванию не мешает.
    public var runsOnPhone: Bool? {
        guard !variants.isEmpty else { return nil }
        return variants.contains(Self.phone)
    }

    /// Архитектура, из-за которой образ не подошёл: `amd64`, `arm`, `386`,
    /// `windows (arm64)`. Пусто — образ подошёл (или реестр промолчал).
    public var foreignArchitecture: String {
        guard runsOnPhone == false else { return "" }
        // В списке бывают служебные записи аттестаций (`unknown/unknown`):
        // они не про архитектуру, о них в тексте говорить нечего.
        let named = variants.first { !$0.hasPrefix("unknown/") } ?? variants[0]
        let parts = named.split(separator: "/")
        guard parts.count == 2 else { return named }
        let os = String(parts[0])
        let architecture = String(parts[1])
        // Обычный случай `linux/amd64`: про Linux говорить нечего, он и так
        // ожидается. Необычный (`windows/arm64`) называем целиком: иначе в
        // тексте вышло бы «собран для arm64» про образ, который не для этого.
        return os == "linux" ? architecture : "\(os) (\(architecture))"
    }

    /// Отказ, если образ заведомо не запустится. Неизвестность — не отказ:
    /// старые версии движка не умеют `/distribution`, и запрещать скачивание
    /// из-за этого нельзя.
    public func verify(image: String) throws {
        guard runsOnPhone != true, !variants.isEmpty else { return }
        throw ServiceDraftError.unsupportedArchitecture(image, foreignArchitecture)
    }
}

public extension ImagePlatformInfo {
    /// Демон не нашёл варианта для телефона. Так отвечает `POST /images/create`
    /// с `platform=linux/arm64`, когда в манифест-списке нет arm64:
    /// `no matching manifest for linux/arm64/v8 in the manifest list entries`.
    ///
    /// Нужен, когда `/distribution` промолчал (закрытый реестр, старый API):
    /// иначе человек получил бы сырой текст Docker вместо «образ не для этого
    /// устройства».
    static func isMissingARM64(_ message: String) -> Bool {
        message.lowercased().contains("no matching manifest for linux/arm64")
    }

    /// Разбирает ответ реестра или демона об образе. `nil` — архитектуры в
    /// ответе нет (не JSON, пустой манифест, только служебные записи).
    static func parse(_ data: Data) -> ImagePlatformInfo? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        // `/distribution/{name}/json`: все варианты списка манифестов.
        if let platforms = root["Platforms"] as? [[String: Any]], !platforms.isEmpty {
            let variants = platforms.compactMap(variant)
            return variants.isEmpty ? nil : ImagePlatformInfo(variants: variants)
        }
        // Сырой манифест-список OCI: архитектура лежит в каждом манифесте.
        if let manifests = root["manifests"] as? [[String: Any]], !manifests.isEmpty {
            let variants = manifests.compactMap { variant($0["platform"] as? [String: Any]) }
            return variants.isEmpty ? nil : ImagePlatformInfo(variants: variants)
        }
        // Один образ: `/images/{name}/json` (`Architecture`/`Os`).
        if let single = variant(root) {
            return ImagePlatformInfo(variants: [single])
        }
        // Дескриптор distribution с платформой манифеста, когда список
        // вариантов не пришёл: `Descriptor.platform`.
        if let descriptor = root["Descriptor"] as? [String: Any],
           let single = variant(descriptor["platform"] as? [String: Any]) {
            return ImagePlatformInfo(variants: [single])
        }
        return nil
    }

    /// `os/architecture` из словаря платформы; служебное `unknown` — не ответ.
    private static func variant(_ object: [String: Any]?) -> String? {
        guard let object,
              let os = (object["os"] ?? object["Os"]) as? String,
              let architecture = (object["architecture"] ?? object["Architecture"]) as? String else {
            return nil
        }
        let osName = os.lowercased()
        let archName = architecture.lowercased()
        guard !osName.isEmpty, !archName.isEmpty,
              osName != "unknown", archName != "unknown" else { return nil }
        return "\(osName)/\(archName)"
    }
}

public extension ServiceDraft {
    /// Отказ до скачивания: архитектура образа уже известна по ответу реестра,
    /// а не заявлена самим сервисом.
    func verifyArchitecture(_ platforms: ImagePlatformInfo) throws {
        try platforms.verify(image: image.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
