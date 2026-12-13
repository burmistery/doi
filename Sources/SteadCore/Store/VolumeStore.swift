// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Том приложения: каталог `Store/volumes/<имя>/` на iPhone.
///
/// Раньше том был именованным томом docker и лежал внутри `docker-data.img`
/// (ext4 в `/var/lib/docker`): наружу его не достать, а на iPhone места под
/// 64-гигабайтный образ уже нет. Теперь хозяин тома — приложение, а гость
/// видит каталог через один общий проброс (`-virtfs`, `/mnt/stead-volumes`).
///
/// Следствие, названное в решении (`docs/iphone-side-data.md`, 3.2): такие тома
/// **не** видны в `docker volume ls`. Их список читается из хранилища, поэтому
/// он есть и при выключенном движке.
public struct AppVolume: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    /// Когда том создан (ISO8601); nil у тома, каталог которого нашли на диске
    /// без записи в индексе.
    public var createdAt: String?

    public var id: String { name }

    public init(name: String, createdAt: String? = nil) {
        self.name = name
        self.createdAt = createdAt
    }
}

/// Почему том не создан/не удалён. Тексты — для человека, а не для лога:
/// отказ по имени показывается прямо в форме сервиса.
public enum VolumeStoreError: Error, Equatable, CustomStringConvertible {
    case badName(String)
    case exists(String)
    case missing(String)
    case io(String)

    public var description: String {
        switch self {
        case .badName(let name):
            return "недопустимое имя тома «\(name)»: буквы, цифры, «_», «.», «-», первая — буква или цифра"
        case .exists(let name):
            return "том «\(name)» уже есть"
        case .missing(let name):
            return "тома «\(name)» нет"
        case .io(let reason):
            return reason
        }
    }
}

/// Каталоги томов в песочнице приложения.
///
///     Store/volumes/<имя>/   данные тома
///     Store/volumes.json     список томов для интерфейса
///
/// Индекс — удобство, а не источник правды: каталог на диске переживает битый
/// `volumes.json`, поэтому список читается как объединение обоих.
public struct VolumeStore: Sendable {
    public static let directoryName = "volumes"
    public static let indexFileName = "volumes.json"
    /// Максимальная длина имени: длиннее не бывает ни у docker, ни у ФС.
    public static let maxNameLength = 255

    /// Корень хранилища (`Store`), а не каталог томов: рядом лежит индекс.
    public let storeRoot: URL

    public init(storeRoot: URL) {
        self.storeRoot = storeRoot
    }

    public var directory: URL {
        storeRoot.appendingPathComponent(Self.directoryName, isDirectory: true)
    }

    public var indexURL: URL {
        storeRoot.appendingPathComponent(Self.indexFileName, isDirectory: false)
    }

    /// Каталог тома. Имя проверяется: `../` и разделители путей не должны
    /// превращать том в запись куда угодно в песочнице.
    public func directory(for name: String) throws -> URL {
        try Self.validate(name: name)
        return directory.appendingPathComponent(name, isDirectory: true)
    }

    /// Готовит каталог томов (сам каталог `Store/volumes` уже создаёт
    /// `ImageStore.prepare`, но первый запуск после обновления мог его не иметь).
    public func prepare() throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw VolumeStoreError.io("не удалось создать каталог томов: \(error.localizedDescription)")
        }
    }

    /// Создаёт том: каталог и запись в индексе.
    ///
    /// Том с таким именем не пересоздаётся: `create` поверх существующего
    /// каталога молча стирал бы данные, поэтому это ошибка, а не «уже готово».
    @discardableResult
    public func create(name raw: String, now: Date = Date()) throws -> AppVolume {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = try directory(for: name)
        let manager = FileManager.default
        guard !manager.fileExists(atPath: target.path) else {
            throw VolumeStoreError.exists(name)
        }
        do {
            try prepare()
            try manager.createDirectory(at: target, withIntermediateDirectories: false)
        } catch let error as VolumeStoreError {
            throw error
        } catch {
            throw VolumeStoreError.io("не удалось создать том \(name): \(error.localizedDescription)")
        }
        let volume = AppVolume(name: name, createdAt: Self.timestamp(now))
        do {
            var records = records()
            records.removeAll { $0.name == name }
            records.append(volume)
            try write(records)
        } catch {
            // Запись в индекс не удалась — каталог без записи остался бы томом,
            // которого нет в списке и не удалить из интерфейса.
            try? manager.removeItem(at: target)
            throw VolumeStoreError.io("не удалось записать список томов: \(error.localizedDescription)")
        }
        return volume
    }

    /// Убирает том вместе с данными.
    public func remove(name raw: String) throws {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = try directory(for: name)
        let manager = FileManager.default
        let hasDirectory = manager.fileExists(atPath: target.path)
        let hasRecord = records().contains { $0.name == name }
        guard hasDirectory || hasRecord else {
            throw VolumeStoreError.missing(name)
        }
        if hasDirectory {
            do {
                try manager.removeItem(at: target)
            } catch {
                throw VolumeStoreError.io("не удалось удалить том \(name): \(error.localizedDescription)")
            }
        }
        try write(records().filter { $0.name != name })
    }

    /// Сбрасывает том: данные пропадают, каталог остаётся пустым.
    ///
    /// Удалять и создавать заново нельзя: проброс в госте монтируется один раз
    /// на запуск движка, и на пустое место контейнер уже не встанет — пустой
    /// каталог на месте безопаснее.
    @discardableResult
    public func reset(name raw: String, now: Date = Date()) throws -> AppVolume {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = try directory(for: name)
        let manager = FileManager.default
        do {
            if manager.fileExists(atPath: target.path) {
                for child in try manager.contentsOfDirectory(at: target, includingPropertiesForKeys: nil) {
                    try manager.removeItem(at: child)
                }
            } else {
                try manager.createDirectory(at: target, withIntermediateDirectories: true)
            }
        } catch {
            throw VolumeStoreError.io("не удалось очистить том \(name): \(error.localizedDescription)")
        }
        let existing = records().first { $0.name == name }
        let volume = existing ?? AppVolume(name: name, createdAt: Self.timestamp(now))
        if existing == nil {
            var records = records()
            records.append(volume)
            try write(records)
        }
        return volume
    }

    /// Тома на iPhone: каталоги на диске плюс записи индекса.
    ///
    /// Каталог — источник правды: битый или потерянный `volumes.json` не должен
    /// прятать том, в котором уже лежат данные.
    public func list() -> [AppVolume] {
        let manager = FileManager.default
        let records = Dictionary(records().map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var names = Set<String>()
        if let entries = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries {
                let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                let name = entry.lastPathComponent
                if isDirectory, (try? Self.validate(name: name)) != nil {
                    names.insert(name)
                }
            }
        }
        names.formUnion(records.keys)
        return names.sorted { $0 < $1 }.map { name in
            records[name] ?? AppVolume(name: name)
        }
    }

    /// Список томов для интерфейса: те же строки, что отдаёт `GET /volumes`,
    /// чтобы экран не знал двух типов тома.
    public func summaries() -> [VolumeSummary] {
        list().map { volume in
            VolumeSummary(
                name: volume.name,
                driver: "stead",
                mountpoint: (try? directory(for: volume.name).path) ?? directory.path,
                createdAt: volume.createdAt,
                labels: ["stead.storage": "iphone"]
            )
        }
    }

    // MARK: Имя и индекс

    /// Правила имени — как у docker (`[a-zA-Z0-9][a-zA-Z0-9_.-]*`), потому что
    /// имя уходит в `binds` и в путь гостя без экранирования.
    public static func validate(name raw: String) throws {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= maxNameLength else {
            throw VolumeStoreError.badName(raw)
        }
        guard !name.contains("/"), !name.contains("\\"), name != ".", name != ".." else {
            throw VolumeStoreError.badName(raw)
        }
        let chars = Array(name)
        guard let first = chars.first, first.isASCII, first.isLetter || first.isNumber else {
            throw VolumeStoreError.badName(raw)
        }
        for char in chars.dropFirst() {
            let allowed = char.isASCII && (char.isLetter || char.isNumber || char == "_" || char == "." || char == "-")
            guard allowed else { throw VolumeStoreError.badName(raw) }
        }
    }

    private func records() -> [AppVolume] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        guard let decoded = try? JSONDecoder().decode([AppVolume].self, from: data) else { return [] }
        return decoded
    }

    /// Атомарная запись: приложение убивают когда угодно, и половина JSON
    /// означала бы список без томов. `Data.write(.atomic)` сам пишет во
    /// временный файл и переименовывает его — отдельный `tmp` не нужен.
    private func write(_ records: [AppVolume]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(records.sorted { $0.name < $1.name })
        try data.write(to: indexURL, options: .atomic)
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

/// Мост между именем тома в сервисе и путём в госте.
///
/// Один общий проброс (один `-virtfs` на движок), тома — подкаталоги:
/// `data:/data` превращается в `binds: ["/mnt/stead-volumes/data:/data"]`.
public enum VolumeBind {
    /// Где гость монтирует общий проброс (`guest/init/stead-volumes`).
    public static let guestRoot = "/mnt/stead-volumes"

    /// `<имя>:<путь>[:режим]` → `<guestRoot>/<имя>:<путь>[:режим]`.
    ///
    /// Источник, который не является именем тома (абсолютный путь хоста,
    /// готовая строка bind'а), возвращается как есть: на iPhone такого пути
    /// нет, и честная ошибка docker полезнее, чем тихо подменённый каталог.
    public static func guestBind(_ specification: String) -> String {
        let parts = specification.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return specification }
        let name = String(parts[0]).trimmingCharacters(in: .whitespaces)
        guard (try? VolumeStore.validate(name: name)) != nil else { return specification }
        return ([guestRoot + "/" + name] + parts.dropFirst().map(String.init)).joined(separator: ":")
    }

    /// Все тома сервиса — в один список `binds` для `HostConfig`.
    public static func binds(_ specifications: [String]) -> [String] {
        specifications
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map(guestBind)
    }
}
