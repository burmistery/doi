// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Откуда взялась папка с данными — то, что человек должен видеть в списке.
///
/// Один и тот же список `/volumes` не говорит, создал ли том человек, образ или
/// прошлая версия приложения. Поэтому происхождение выводится из меток
/// (``VolumeLabels``) и из того, кто том сейчас монтирует.
public enum VolumeOrigin: Equatable, Sendable {
    /// Создан человеком.
    case user
    /// Создан приложением автоматически: `VOLUME` в образе, а человек ничего не
    /// указывал. `owner` — имя контейнера, для которого он заведён.
    case automatic(owner: String?)
    /// Остался после удаления контейнера: хозяина больше нет.
    case leftover(owner: String?)
    /// Безымянная папка от самого Docker (имя-хеш). Переименовать её нельзя,
    /// поэтому она показывается отдельно и не притворяется пользовательской.
    case anonymous(container: String?)
}

/// Одна строка раздела «Данные»: всё, что человеку нужно знать о папке.
public struct VolumeRow: Identifiable, Equatable, Sendable {
    public var volume: VolumeSummary
    public var origin: VolumeOrigin
    /// Контейнеры, которые том монтируют прямо сейчас.
    public var owners: [String]
    public var sizeBytes: Int64?

    public var id: String { volume.name }

    public init(
        volume: VolumeSummary,
        origin: VolumeOrigin,
        owners: [String] = [],
        sizeBytes: Int64? = nil
    ) {
        self.volume = volume
        self.origin = origin
        self.owners = owners
        self.sizeBytes = sizeBytes ?? volume.sizeBytes
    }

    /// Имя-хеш из docker человеку ничего не говорит.
    public var isAnonymous: Bool { VolumeNaming.isAnonymous(volume.name) }

    /// Безымянную папку показываем словами: имени у неё нет.
    public var title: String {
        isAnonymous ? "Папка без имени" : volume.name
    }

    /// Строка «откуда взялась» — ответ на «я её не создавал».
    public var originText: String {
        switch origin {
        case .user:
            return owners.isEmpty
                ? "создана вами"
                : "создана вами · используется в \(owners.joined(separator: ", "))"
        case .automatic(let owner):
            guard let owner else { return "создана автоматически для контейнера" }
            return "создана автоматически для \(owner)"
        case .leftover(let owner):
            guard let owner else { return "осталась после удаления контейнера" }
            return "осталась после удаления контейнера \(owner)"
        case .anonymous(let container):
            guard let container else { return "создана Docker без имени" }
            return "создана Docker без имени · нужна контейнеру \(container)"
        }
    }

    /// Размер словами. `nil` — размер ещё не спросили, и врать про него нельзя.
    public var sizeText: String { VolumeSizeText.format(sizeBytes) }

    /// Строка не в основном списке, а в группе «без владельца».
    public var isUnnamed: Bool {
        switch origin {
        case .leftover, .anonymous: return true
        case .user, .automatic: return false
        }
    }
}

/// Размер папки с данными словами: «пусто», «12 МБ», «1,4 ГБ».
public enum VolumeSizeText {
    public static func format(_ bytes: Int64?) -> String {
        guard let bytes else { return "размер неизвестен" }
        guard bytes > 0 else { return "пусто" }
        let megabytes = Double(bytes) / 1_000_000
        if megabytes < 1 { return "меньше 1 МБ" }
        if megabytes < 1000 { return "\(Int(megabytes.rounded())) МБ" }
        let gigabytes = megabytes / 1000
        return String(format: "%.1f ГБ", gigabytes)
    }
}

/// Имена папок с данными. Имя всегда читаемое: `<контейнер>-<куда>-<id4>`,
/// никогда — хеш из docker (`t_68dbd0bf`).
public enum VolumeNaming {
    /// Потолок docker на имя тома; длиннее — отказ демона.
    public static let maxLength = 255

    /// Имя-хеш, которое Docker даёт анонимному тому (64 символа hex).
    ///
    /// Порог 12 — не придирка: сокращённый id контейнера тоже hex, и он попадал
    /// в список как «имя». Человек при этом называет папки словами, а не
    /// шестнадцатеричными цифрами.
    public static func isAnonymous(_ name: String) -> Bool {
        guard name.count >= 12, name.count <= 64 else { return false }
        return name.allSatisfy(\.isHexDigit)
    }

    /// Читаемое имя для созданного автоматически тома.
    ///
    /// `destination` — путь внутри контейнера (`/var/opt/memos`): из него берётся
    /// «куда», чтобы несколько объявленных `VOLUME` у одного образа не
    /// столкнулись. `id4` приходит снаружи, чтобы имя проверялось тестом.
    public static func automaticName(container: String, destination: String, id4: String) -> String {
        let parts = [slug(container), mountSlug(destination), slug(id4)]
            .filter { !$0.isEmpty }
        let name = parts.joined(separator: "-")
        guard name.count <= maxLength else { return String(name.prefix(maxLength)) }
        return name.isEmpty ? "data-\(slug(id4))" : name
    }

    /// «Куда» из пути монтирования: `/var/opt/memos` → `var-opt-memos`,
    /// `/data` → `data`. Корень `/` даёт `root`.
    static func mountSlug(_ destination: String) -> String {
        let parts = destination
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { slug(String($0)) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? "root" : parts.joined(separator: "-")
    }

    /// Только то, что допускает docker в имени: латиница, цифры, `-`, `_`, `.`.
    /// Всё остальное (кириллица, пробелы, слэши) становится `-`, повторы
    /// схлопываются, края обрезаются.
    static func slug(_ raw: String) -> String {
        var result = ""
        for scalar in raw.lowercased().unicodeScalars {
            let isAllowed = (scalar.isASCII && CharacterSet.alphanumerics.contains(scalar))
                || scalar == "-" || scalar == "_" || scalar == "."
            if isAllowed {
                result.unicodeScalars.append(scalar)
            } else if result.last != "-" {
                result.append("-")
            }
        }
        while result.hasPrefix("-") { result.removeFirst() }
        while result.hasSuffix("-") || result.hasSuffix(".") { result.removeLast() }
        return result
    }
}

/// Кто из сервисов ещё жив: по id сервиса — его название для подписи.
public struct VolumeServiceOwner: Equatable, Sendable {
    public var id: String
    public var title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// Разбор списка папок с данными на два списка: те, у кого есть хозяин
/// (`named`), и те, что остались без него (`unnamed`).
///
/// Безымянные тома Docker и остатки от удалённых контейнеров не попадают в
/// основной список вовсе — иначе человек видит `d1fe33…` и не понимает, что это
/// и откуда (`t_68dbd0bf`).
public struct VolumeInventory: Equatable, Sendable {
    public var named: [VolumeRow]
    public var unnamed: [VolumeRow]

    public init(named: [VolumeRow] = [], unnamed: [VolumeRow] = []) {
        self.named = named
        self.unnamed = unnamed
    }

    /// Собирает строки из того, что ответил демон.
    ///
    /// - parameters:
    ///   - sizes: размеры из `GET /system/df`; отсутствие означает «не знаем».
    ///   - services: живые сервисы приложения: по метке `stead.service` видно,
    ///     что автоматический том ещё нужен своему сервису, даже если контейнер
    ///     сейчас не создан.
    public static func build(
        volumes: [VolumeSummary],
        containers: [ContainerSummary],
        sizes: [String: Int64] = [:],
        services: [VolumeServiceOwner] = []
    ) -> VolumeInventory {
        var owners: [String: [String]] = [:]
        for container in containers {
            for mount in container.mounts {
                guard let name = mount.name, !name.isEmpty else { continue }
                if (mount.type ?? "volume") != "volume" { continue }
                let display = container.displayName
                if !(owners[name] ?? []).contains(display) {
                    owners[name, default: []].append(display)
                }
            }
        }
        let serviceTitles = Dictionary(
            services.map { ($0.id, $0.title) },
            uniquingKeysWith: { first, _ in first }
        )

        var named: [VolumeRow] = []
        var unnamed: [VolumeRow] = []
        for volume in volumes {
            let labels = volume.labels ?? [:]
            let originRaw = labels[VolumeLabels.origin]
            let serviceID = labels[VolumeLabels.service]
            let containerHint = labels[VolumeLabels.container]
            let mountedBy = (owners[volume.name] ?? []).sorted()
            let origin: VolumeOrigin
            if VolumeNaming.isAnonymous(volume.name) && originRaw != VolumeLabels.originUser {
                // Имя-хеш переименовать нельзя: показываем отдельной группой,
                // даже если контейнер её ещё монтирует.
                origin = .anonymous(container: mountedBy.first ?? containerHint)
            } else if originRaw == VolumeLabels.originAutomatic || serviceID != nil {
                if let live = mountedBy.first {
                    origin = .automatic(owner: live)
                } else if let serviceID, let title = serviceTitles[serviceID] {
                    origin = .automatic(owner: containerHint ?? title)
                } else {
                    origin = .leftover(owner: containerHint)
                }
            } else {
                origin = .user
            }
            let row = VolumeRow(
                volume: volume,
                origin: origin,
                owners: mountedBy,
                sizeBytes: volume.sizeBytes ?? sizes[volume.name]
            )
            if row.isUnnamed {
                unnamed.append(row)
            } else {
                named.append(row)
            }
        }
        named.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        unnamed.sort { $0.volume.name < $1.volume.name }
        return VolumeInventory(named: named, unnamed: unnamed)
    }
}

/// План автоматических папок для контейнера: какие пути образ объявляет как
/// `VOLUME`, какие из них уже закрыты человеком и какие имена заводить.
public enum VolumePlan {
    /// Куда монтируется запись вида `имя:/путь`, `/хост:/путь`, `имя:/путь:ro`.
    /// `nil` — записи без пути (такое не проходит проверку формы, но список
    /// могли получить из старого проекта).
    public static func destination(of binding: String) -> String? {
        let parts = binding.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        let path = parts[1].trimmingCharacters(in: .whitespaces)
        return path.hasPrefix("/") ? path : nil
    }

    /// Метки автоматической папки: происхождение, сервис, контейнер и путь.
    /// По `service` + `mount` папка находится снова при пересоздании
    /// контейнера, поэтому данные не теряются и мусор не плодится.
    public static func labels(serviceID: String, container: String, destination: String) -> [String: String] {
        [
            VolumeLabels.origin: VolumeLabels.originAutomatic,
            VolumeLabels.service: serviceID,
            VolumeLabels.container: container,
            VolumeLabels.mount: destination,
        ]
    }

    /// Папка этого сервиса на этом пути, если она уже заведена.
    public static func existingVolume(
        for serviceID: String,
        destination: String,
        in volumes: [VolumeSummary]
    ) -> VolumeSummary? {
        volumes.first { volume in
            let labels = volume.labels ?? [:]
            return labels[VolumeLabels.origin] == VolumeLabels.originAutomatic
                && labels[VolumeLabels.service] == serviceID
                && labels[VolumeLabels.mount] == destination
        }
    }
}
