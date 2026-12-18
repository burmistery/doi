import Foundation

// Человеческие имена, иконки и цвета приложений по образу — из каталога макета
// (`docs/design/stead-ui.html`, экран «Библиотека»). Для неизвестных образов
// показываем имя контейнера/образа, иконку-коробку и индиго.
//
// Человеческое имя, заданное в форме, хранится в метке контейнера
// (`stead.name`), чтобы не зависеть от латинских имён Docker.

struct AppLook: Equatable, Sendable {
    var name: String
    var tagline: String
    var glyph: Glyph
    var tint: GlyphTint
    /// Обычный веб-порт контейнера (для «Открыть в браузере» и подписи блока).
    var webPort: Int?
    /// Интерактивное приложение (терминал, TTY).
    var interactive: Bool = false
    /// Ожидаемый размер образа в байтах (для каталога библиотеки).
    var approximateSizeBytes: Int64?
}

enum AppCatalog {
    static let humanNameLabel = "stead.name"

    private struct Entry {
        let prefixes: [String]
        let look: AppLook
    }

    private static let entries: [Entry] = [
        Entry(prefixes: ["nextcloud"], look: AppLook(
            name: "Домашнее облако",
            tagline: "Хранилище файлов",
            glyph: .cloud,
            tint: .blue,
            webPort: 80,
            approximateSizeBytes: 1_180_000_000
        )),
        Entry(prefixes: ["nginx"], look: AppLook(
            name: "Веб-сервер",
            tagline: "Отдаёт веб-страницы",
            glyph: .globe,
            tint: .indigo,
            webPort: 80,
            approximateSizeBytes: 61_000_000
        )),
        Entry(prefixes: ["postgres"], look: AppLook(
            name: "База данных",
            tagline: "Хранит данные для других приложений",
            glyph: .db,
            tint: .green,
            webPort: nil,
            approximateSizeBytes: 428_000_000
        )),
        Entry(prefixes: ["alpine", "busybox", "debian", "ubuntu"], look: AppLook(
            name: "Терминал",
            tagline: "Alpine Linux · консоль в один тап",
            glyph: .term,
            tint: .dark,
            webPort: nil,
            interactive: true,
            approximateSizeBytes: 8_000_000
        )),
        Entry(prefixes: ["minio"], look: AppLook(
            name: "Архив",
            tagline: "S3-совместимое хранилище",
            glyph: .folder,
            tint: .teal,
            webPort: 9000,
            approximateSizeBytes: 112_000_000
        )),
        Entry(prefixes: ["portainer"], look: AppLook(
            name: "Панель управления",
            tagline: "Управление контейнерами",
            glyph: .box,
            tint: .purple,
            webPort: 9000,
            approximateSizeBytes: 85_000_000
        )),
        Entry(prefixes: ["grafana"], look: AppLook(
            name: "Графики",
            tagline: "Мониторинг и графики",
            glyph: .grid,
            tint: .orange,
            webPort: 3000
        )),
        Entry(prefixes: ["ghost"], look: AppLook(
            name: "Блог",
            tagline: "Публикации и сайт",
            glyph: .globe,
            tint: .pink,
            webPort: 2368
        )),
        Entry(prefixes: ["wikijs", "wiki"], look: AppLook(
            name: "Вики",
            tagline: "База знаний",
            glyph: .layers,
            tint: .blue,
            webPort: 3000
        )),
        Entry(prefixes: ["uptime-kuma"], look: AppLook(
            name: "Мониторинг",
            tagline: "Следит за доступностью сервисов",
            glyph: .grid,
            tint: .teal,
            webPort: 3001
        )),
        Entry(prefixes: ["python"], look: AppLook(
            name: "Скрипты",
            tagline: "Python для задач и разработки",
            glyph: .term,
            tint: .orange,
            webPort: nil,
            approximateSizeBytes: 349_000_000
        )),
        Entry(prefixes: ["valkey", "redis"], look: AppLook(
            name: "Кэш",
            tagline: "Быстрое хранилище в памяти",
            glyph: .layers,
            tint: .pink,
            webPort: nil
        ))
    ]

    /// Каталог «Библиотеки» из макета: готовые приложения с образом и портом.
    struct CatalogEntry: Identifiable, Equatable, Sendable {
        var id: String { image }
        let image: String
        let look: AppLook
    }

    static let catalog: [CatalogEntry] = [
        CatalogEntry(image: "nextcloud:29", look: AppLook(
            name: "Домашнее облако", tagline: "Хранилище файлов",
            glyph: .cloud, tint: .blue, webPort: 80, approximateSizeBytes: 1_180_000_000)),
        CatalogEntry(image: "nginx:1.27", look: AppLook(
            name: "Веб-сервер", tagline: "Отдаёт веб-страницы",
            glyph: .globe, tint: .indigo, webPort: 80, approximateSizeBytes: 61_000_000)),
        CatalogEntry(image: "postgres:16", look: AppLook(
            name: "База данных", tagline: "Хранит данные для других приложений",
            glyph: .db, tint: .green, webPort: nil, approximateSizeBytes: 428_000_000)),
        CatalogEntry(image: "minio/minio:latest", look: AppLook(
            name: "Архив", tagline: "S3-совместимое хранилище",
            glyph: .folder, tint: .teal, webPort: 9000, approximateSizeBytes: 112_000_000)),
        CatalogEntry(image: "portainer/portainer-ce:latest", look: AppLook(
            name: "Панель управления", tagline: "Управление контейнерами",
            glyph: .box, tint: .purple, webPort: 9000, approximateSizeBytes: 85_000_000)),
        CatalogEntry(image: "grafana/grafana:latest", look: AppLook(
            name: "Графики", tagline: "Мониторинг и графики",
            glyph: .grid, tint: .orange, webPort: 3000, approximateSizeBytes: 418_000_000)),
        CatalogEntry(image: "ghost:5", look: AppLook(
            name: "Блог", tagline: "Публикации и сайт",
            glyph: .globe, tint: .pink, webPort: 2368, approximateSizeBytes: 512_000_000)),
        CatalogEntry(image: "alpine:3.20", look: AppLook(
            name: "Терминал", tagline: "Alpine Linux · консоль",
            glyph: .term, tint: .dark, webPort: nil, interactive: true, approximateSizeBytes: 8_000_000)),
        CatalogEntry(image: "python:3.12-alpine", look: AppLook(
            name: "Скрипты", tagline: "Python для задач и разработки",
            glyph: .term, tint: .orange, webPort: nil, approximateSizeBytes: 49_000_000)),
        CatalogEntry(image: "valkey/valkey:8", look: AppLook(
            name: "Кэш", tagline: "Быстрое хранилище в памяти",
            glyph: .layers, tint: .pink, webPort: nil, approximateSizeBytes: 34_000_000))
    ]

    static func look(for image: String) -> AppLook? {
        let normalized = image.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutTag = normalized.split(separator: ":").first.map(String.init) ?? normalized
        let lastComponent = withoutTag.split(separator: "/").last.map(String.init) ?? withoutTag
        for entry in entries {
            for prefix in entry.prefixes where lastComponent == prefix || withoutTag == prefix || withoutTag.hasPrefix(prefix + "/") || normalized.hasPrefix(prefix) {
                return entry.look
            }
        }
        return nil
    }

    /// Человеческое имя: метка `stead.name`, потом каталог, потом имя контейнера.
    static func displayName(name: String, image: String, labels: [String: String]) -> String {
        if let custom = labels[humanNameLabel]?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        if let look = look(for: image) {
            return look.name
        }
        if !name.isEmpty { return name }
        return image
    }

    static func glyph(for image: String) -> Glyph {
        look(for: image)?.glyph ?? .box
    }

    static func tint(for image: String) -> GlyphTint {
        look(for: image)?.tint ?? .indigo
    }

    /// Короткая подпись под портом на блоке: «nginx», «alpine 3.20», «minio».
    static func shortNote(for image: String) -> String {
        var cleaned = image
        if let at = cleaned.firstIndex(of: "@") {
            cleaned = String(cleaned[..<at])
        }
        let parts = cleaned.split(separator: "/").map(String.init)
        let name = parts.first == "library" && parts.count > 1 ? parts[1] : (parts.last ?? cleaned)
        if let colon = name.lastIndex(of: ":") {
            let base = String(name[..<colon])
            let tag = String(name[name.index(after: colon)...])
            if tag.lowercased() == "latest" { return base }
            return "\(base) \(tag)"
        }
        return name
    }
}

// MARK: - Форматирование

enum SteadFormat {
    static func bytes(_ value: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: value)
    }

    static func duration(seconds: Int) -> String {
        if seconds < 60 { return "\(seconds) с" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) мин" }
        let hours = minutes / 60
        let restMinutes = minutes % 60
        if hours < 24 {
            return restMinutes == 0 ? "\(hours) ч" : "\(hours) ч \(restMinutes) мин"
        }
        let days = hours / 24
        let restHours = hours % 24
        return restHours == 0 ? "\(days) дн" : "\(days) дн \(restHours) ч"
    }
}

/// Веб-порты, по которым приложение считается веб-приложением (5.4).
enum WebPorts {
    static let common: Set<Int> = [80, 443, 3000, 3001, 5000, 8000, 8080, 8443, 9000, 8090, 2368]

    /// Порт для кнопки «Открыть в браузере»: из проброшенных портов контейнера
    /// берём первый веб-порт, иначе — объявленный порт образа.
    static func webHostPort(ports: [Int], image: String) -> Int? {
        if let web = ports.first(where: { common.contains($0) }) { return web }
        if let look = AppCatalog.look(for: image), look.webPort != nil, let first = ports.first { return first }
        return nil
    }
}
