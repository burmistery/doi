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

    /// Безымянную папку показываем словами: имени у неё нет. Если известен
    /// контейнер — называем по нему, иначе «без имени».
    public var title: LocalizedMessage {
        guard isAnonymous else { return LocalizedMessage("core.text.as.is", .text(volume.name)) }
        if case .automatic(let owner) = origin, let owner {
            return LocalizedMessage("volume.title.container", .text(owner))
        }
        return .text("volume.title.unnamed")
    }

    /// Строка «откуда взялась» — ответ на «я её не создавал».
    public var originText: LocalizedMessage {
        switch origin {
        case .user:
            return owners.isEmpty
                ? .text("volume.origin.user")
                : LocalizedMessage("volume.origin.user.used", .text(owners.joined(separator: ", ")))
        case .automatic(let owner):
            guard let owner else { return .text("volume.origin.automatic") }
            return LocalizedMessage("volume.origin.automatic.owner", .text(owner))
        case .leftover(let owner):
            guard let owner else { return .text("volume.origin.leftover") }
            return LocalizedMessage("volume.origin.leftover.owner", .text(owner))
        case .anonymous(let container):
            guard let container else { return .text("volume.origin.anonymous") }
            return LocalizedMessage("volume.origin.anonymous.container", .text(container))
        }
    }

    /// Размер словами. `nil` — размер ещё не спросили, и врать про него нельзя.
    public var sizeText: LocalizedMessage { VolumeSizeText.format(sizeBytes) }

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
    public static func format(_ bytes: Int64?) -> LocalizedMessage {
        guard let bytes else { return .text("volume.size.unknown") }
        guard bytes > 0 else { return .text("volume.size.empty") }
        let megabytes = Double(bytes) / 1_000_000
        if megabytes < 1 { return .text("volume.size.tiny") }
        if megabytes < 1000 {
            return LocalizedMessage("volume.size.megabytes", .number(Int(megabytes.rounded())))
        }
        let gigabytes = megabytes / 1000
        // Десятая доля — не число из каталога, а готовый формат: подставляется
        // текстом, чтобы запятая и точка были местные.
        let text = String(format: "%.1f", gigabytes)
        return LocalizedMessage("volume.size.gigabytes", .text(text))
    }
}

/// Имена папок с данными. Имя всегда читаемое: `<контейнер>-<куда>-<id4>`,
/// никогда — хеш из docker (`t_68dbd0bf`).
public enum VolumeNaming {
    /// Потолок docker на имя тома; длиннее — отказ демона.
    public static let maxLength = 255

    /// Имя, которое человек ввёл, приведённое к тому, что примет docker.
    /// Пустое — вводить нечего.
    public static func sanitizedName(_ raw: String) -> String {
        slug(raw)
    }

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
                // Имя-хеш переименовать нельзя. Если папку монтирует живой
                // контейнер — это его данные: показываем в основном списке под
                // понятной подписью. Без хозяина — отдельная группа.
                if let live = mountedBy.first {
                    origin = .automatic(owner: live)
                } else {
                    origin = .anonymous(container: nil)
                }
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
        // Сортировка по имени тома: подписью строки для именованных папок и
        // служит само имя (`volume.title` = имя), а сообщение ядра строкой для
        // сравнения больше не является.
        named.sort { $0.volume.name.localizedCaseInsensitiveCompare($1.volume.name) == .orderedAscending }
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

/// Папка, которую контейнер получил не от человека: её создал Docker по
/// `VOLUME` образа, а приложение «усыновило» её — дало читаемое имя и запомнило
/// настоящее. Docker переименовать том не умеет, поэтому читаемое имя живёт в
/// нашей записи, а монтируется всегда настоящий `dockerName`.
public struct AdoptedVolume: Codable, Equatable, Sendable {
    /// Читаемое имя для человека и настроек контейнера.
    public var displayName: String
    /// Настоящее имя тома в Docker.
    public var dockerName: String
    /// Путь внутри контейнера.
    public var destination: String

    public init(displayName: String, dockerName: String, destination: String) {
        self.displayName = displayName
        self.dockerName = dockerName
        self.destination = destination
    }
}

extension VolumeNaming {
    /// Читаемое имя для усыновлённой папки: `<контейнер>-<куда>`.
    ///
    /// `memos` + `/var/opt/memos` → `memos-data` (последний кусок пути совпал с
    /// именем контейнера, и повторять его бессмысленно); `nginx` +
    /// `/usr/share/nginx/html` → `nginx-html`; `db` + `/var/lib/postgresql/data`
    /// → `db-data`.
    public static func displayName(container: String, destination: String) -> String {
        let base = slug(container)
        let components = destination
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { slug(String($0)) }
            .filter { !$0.isEmpty }
        let tail: String
        if components.contains("data") {
            tail = "data"
        } else if let last = components.last, last != base, last != "lib", last != "var" {
            tail = last
        } else {
            tail = "data"
        }
        let name = base.isEmpty ? tail : "\(base)-\(tail)"
        return name.count <= maxLength ? name : String(name.prefix(maxLength))
    }
}

public extension VolumePlan {
    /// Кого усыновить: тома контейнера, которых нет в определении сервиса и
    /// которые завёл Docker сам (`VOLUME` образа или пропущенное монтирование).
    ///
    /// Свои чужие папки не трогаем: именованный том, созданный человеком в
    /// другом месте, — не наш, и «усыновление» переписало бы его хозяина.
    static func adoptions(
        serviceID: String,
        containerName: String,
        specVolumes: [String],
        mounts: [ContainerMount],
        volumes: [VolumeSummary],
        existing: [AdoptedVolume]
    ) -> [AdoptedVolume] {
        let covered = Set(specVolumes.compactMap { destination(of: $0) })
        let known = Set(existing.map(\.destination))
        let byName = Dictionary(
            volumes.map { ($0.name, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var result: [AdoptedVolume] = []
        for mount in mounts {
            guard let name = mount.name, !name.isEmpty,
                  let path = mount.destination, !path.isEmpty,
                  (mount.type ?? "volume") == "volume"
            else { continue }
            guard !covered.contains(path), !known.contains(path) else { continue }
            let labels = byName[name]?.labels ?? [:]
            let ours = labels[VolumeLabels.origin] == VolumeLabels.originAutomatic
                && labels[VolumeLabels.service] == serviceID
            // Анонимный том Docker — точно «создан сам»; чужой именованный не
            // наш, его не переименовываем.
            guard ours || VolumeNaming.isAnonymous(name) else { continue }
            result.append(
                AdoptedVolume(
                    displayName: VolumeNaming.displayName(container: containerName, destination: path),
                    dockerName: name,
                    destination: path
                )
            )
        }
        return result
    }

    /// Что монтировать: определение сервиса плюс усыновлённые папки на путях,
    /// которых в определении нет. Настоящее имя тома подставляется здесь —
    /// человек видит читаемое, Docker получает своё.
    static func binds(spec: [String], adopted: [AdoptedVolume]) -> [String] {
        var result = spec
        let covered = Set(spec.compactMap { destination(of: $0) })
        for volume in adopted where !covered.contains(volume.destination) {
            result.append("\(volume.dockerName):\(volume.destination)")
        }
        return result
    }
}
