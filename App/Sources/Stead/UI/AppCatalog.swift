import Foundation

// Человеческие имена, иконки и цвета популярных приложений по образу.
// Названия локализованы; иконка из сети (Docker Hub, `RemoteIconStore`)
// всегда имеет приоритет над встроенной плиткой-глифом.
//
// Человеческое имя, заданное в форме, хранится в метке контейнера
// (`stead.name`), чтобы не зависеть от латинских имён Docker.

struct AppLook: Equatable, Sendable {
    var name: String
    var tagline: String
    var glyph: Glyph
    var tint: GlyphTint
}

enum AppCatalog {
    static let humanNameLabel = "stead.name"

    private struct Entry {
        let prefixes: [String]
        let names: [String: String]
        let taglines: [String: String]
        let glyph: Glyph
        let tint: GlyphTint
    }

    /// Язык интерфейса для названий приложений: первый поддерживаемый из
    /// предпочтений системы, иначе английский.
    private static let language: String = {
        let supported: Set<String> = ["ru", "en", "de", "fr", "es", "zh"]
        for preferred in Locale.preferredLanguages {
            let code = Locale(identifier: preferred).language.languageCode?.identifier ?? String(preferred.prefix(2))
            if supported.contains(code) { return code }
        }
        return "en"
    }()

    private static func entry(
        _ prefixes: [String],
        ru: String,
        en: String,
        taglineRu: String = "",
        taglineEn: String = "",
        glyph: Glyph,
        tint: GlyphTint,
        de: String? = nil,
        fr: String? = nil,
        es: String? = nil,
        zh: String? = nil,
        taglineDe: String? = nil,
        taglineFr: String? = nil,
        taglineEs: String? = nil,
        taglineZh: String? = nil
    ) -> Entry {
        var names = ["ru": ru, "en": en]
        var taglines = ["ru": taglineRu, "en": taglineEn]
        if let de { names["de"] = de }
        if let fr { names["fr"] = fr }
        if let es { names["es"] = es }
        if let zh { names["zh"] = zh }
        if let taglineDe { taglines["de"] = taglineDe }
        if let taglineFr { taglines["fr"] = taglineFr }
        if let taglineEs { taglines["es"] = taglineEs }
        if let taglineZh { taglines["zh"] = taglineZh }
        return Entry(prefixes: prefixes, names: names, taglines: taglines, glyph: glyph, tint: tint)
    }

    private static let entries: [Entry] = [
        entry(["nextcloud"], ru: "Домашнее облако", en: "Home cloud",
              taglineRu: "Хранилище файлов", taglineEn: "File storage",
              glyph: .cloud, tint: .blue,
              de: "Private Cloud", fr: "Cloud personnel", es: "Nube personal"),
        entry(["nginx"], ru: "Веб-сервер", en: "Web server",
              taglineRu: "Отдаёт веб-страницы", taglineEn: "Serves web pages",
              glyph: .globe, tint: .indigo,
              de: "Webserver", fr: "Serveur web", es: "Servidor web"),
        entry(["openresty"], ru: "Веб-сервер OpenResty", en: "OpenResty web server",
              taglineRu: "Веб-сервер на Nginx", taglineEn: "Nginx-based web server",
              glyph: .globe, tint: .green),
        entry(["apache", "httpd"], ru: "Веб-сервер Apache", en: "Apache web server",
              taglineRu: "Отдаёт веб-страницы", taglineEn: "Serves web pages",
              glyph: .globe, tint: .red),
        entry(["caddy"], ru: "Веб-сервер Caddy", en: "Caddy web server",
              taglineRu: "Веб-сервер с HTTPS", taglineEn: "Web server with HTTPS",
              glyph: .globe, tint: .teal),
        entry(["tomcat"], ru: "Java-приложение", en: "Java application",
              taglineRu: "Сервер приложений Java", taglineEn: "Java application server",
              glyph: .layers, tint: .orange),
        entry(["haproxy"], ru: "Балансировщик", en: "Load balancer",
              taglineRu: "Распределяет нагрузку", taglineEn: "Balances traffic",
              glyph: .grid, tint: .teal),
        entry(["traefik"], ru: "Маршрутизатор", en: "Router",
              taglineRu: "Прокси и сертификаты", taglineEn: "Proxy and certificates",
              glyph: .arrowNE, tint: .blue),
        entry(["nginx-proxy-manager", "proxy-manager"], ru: "Прокси и сертификаты", en: "Proxy and certificates",
              taglineRu: "Домены и HTTPS для приложений", taglineEn: "Domains and HTTPS for apps",
              glyph: .lock, tint: .teal),
        entry(["postgres", "postgresql"], ru: "База данных", en: "Database",
              taglineRu: "Хранит данные для других приложений", taglineEn: "Stores data for other apps",
              glyph: .db, tint: .green,
              de: "Datenbank", fr: "Base de données", es: "Base de datos"),
        entry(["mysql"], ru: "База данных MySQL", en: "MySQL database",
              taglineRu: "Хранит данные для других приложений", taglineEn: "Stores data for other apps",
              glyph: .db, tint: .blue,
              de: "MySQL-Datenbank", fr: "Base MySQL", es: "Base de datos MySQL"),
        entry(["mariadb"], ru: "База данных MariaDB", en: "MariaDB database",
              taglineRu: "Хранит данные для других приложений", taglineEn: "Stores data for other apps",
              glyph: .db, tint: .teal,
              de: "MariaDB-Datenbank", fr: "Base MariaDB", es: "Base de datos MariaDB"),
        entry(["mongo", "mongodb"], ru: "База данных MongoDB", en: "MongoDB database",
              taglineRu: "Гибкое хранилище документов", taglineEn: "Flexible document store",
              glyph: .db, tint: .green,
              de: "MongoDB-Datenbank", fr: "Base MongoDB", es: "Base de datos MongoDB"),
        entry(["redis"], ru: "Кэш Redis", en: "Redis cache",
              taglineRu: "Быстрое хранилище в памяти", taglineEn: "Fast in-memory store",
              glyph: .layers, tint: .red,
              de: "Redis-Cache", fr: "Cache Redis", es: "Caché Redis"),
        entry(["valkey"], ru: "Кэш Valkey", en: "Valkey cache",
              taglineRu: "Быстрое хранилище в памяти", taglineEn: "Fast in-memory store",
              glyph: .layers, tint: .pink),
        entry(["memcached"], ru: "Кэш Memcached", en: "Memcached cache",
              taglineRu: "Кэш в памяти", taglineEn: "In-memory cache",
              glyph: .layers, tint: .gray),
        entry(["pgadmin"], ru: "Панель PostgreSQL", en: "PostgreSQL panel",
              taglineRu: "Управление базой PostgreSQL", taglineEn: "Manage PostgreSQL",
              glyph: .sliders, tint: .blue),
        entry(["adminer"], ru: "Админка баз данных", en: "Database admin",
              taglineRu: "Просмотр и правка таблиц", taglineEn: "Browse and edit tables",
              glyph: .sliders, tint: .teal),
        entry(["phpmyadmin"], ru: "Панель MySQL", en: "MySQL panel",
              taglineRu: "Управление базой MySQL", taglineEn: "Manage MySQL",
              glyph: .sliders, tint: .orange),
        entry(["wordpress"], ru: "Блог WordPress", en: "WordPress site",
              taglineRu: "Публикации и сайт", taglineEn: "Blog and website",
              glyph: .globe, tint: .blue,
              de: "WordPress-Website", fr: "Site WordPress", es: "Sitio WordPress"),
        entry(["drupal"], ru: "Сайт Drupal", en: "Drupal site",
              taglineRu: "Публикации и сайт", taglineEn: "Blog and website",
              glyph: .globe, tint: .blue),
        entry(["joomla"], ru: "Сайт Joomla", en: "Joomla site",
              taglineRu: "Публикации и сайт", taglineEn: "Blog and website",
              glyph: .globe, tint: .orange),
        entry(["ghost"], ru: "Блог", en: "Blog",
              taglineRu: "Публикации и сайт", taglineEn: "Blog and website",
              glyph: .globe, tint: .pink),
        entry(["wikijs", "wiki"], ru: "Вики", en: "Wiki",
              taglineRu: "База знаний", taglineEn: "Knowledge base",
              glyph: .layers, tint: .blue),
        entry(["bookstack"], ru: "Вики BookStack", en: "BookStack wiki",
              taglineRu: "База знаний", taglineEn: "Knowledge base",
              glyph: .layers, tint: .orange),
        entry(["uptime-kuma"], ru: "Мониторинг", en: "Monitoring",
              taglineRu: "Следит за доступностью сервисов", taglineEn: "Checks service uptime",
              glyph: .grid, tint: .teal),
        entry(["grafana"], ru: "Графики", en: "Graphs",
              taglineRu: "Мониторинг и графики", taglineEn: "Monitoring and graphs",
              glyph: .grid, tint: .orange,
              de: "Diagramme", fr: "Graphiques", es: "Gráficos"),
        entry(["prometheus"], ru: "Сбор метрик", en: "Metrics collector",
              taglineRu: "Сбор метрик серверов", taglineEn: "Collects server metrics",
              glyph: .grid, tint: .orange),
        entry(["influxdb"], ru: "База метрик", en: "Metrics database",
              taglineRu: "Хранение метрик", taglineEn: "Stores metrics",
              glyph: .db, tint: .purple),
        entry(["telegraf"], ru: "Сборщик метрик", en: "Metrics agent",
              taglineRu: "Собирает показатели системы", taglineEn: "Collects system metrics",
              glyph: .grid, tint: .teal),
        entry(["netdata"], ru: "Мониторинг сервера", en: "Server monitoring",
              taglineRu: "Показатели сервера в реальном времени", taglineEn: "Real-time server stats",
              glyph: .grid, tint: .green),
        entry(["node-exporter"], ru: "Метрики системы", en: "System metrics",
              taglineRu: "Метрики для Prometheus", taglineEn: "Metrics for Prometheus",
              glyph: .grid, tint: .orange),
        entry(["elasticsearch"], ru: "Поиск по данным", en: "Data search",
              taglineRu: "Поисковый движок", taglineEn: "Search engine",
              glyph: .search, tint: .orange),
        entry(["kibana"], ru: "Панель логов", en: "Logs dashboard",
              taglineRu: "Просмотр логов и данных", taglineEn: "Browse logs and data",
              glyph: .grid, tint: .pink),
        entry(["logstash"], ru: "Сбор логов", en: "Log collector",
              taglineRu: "Сбор и обработка логов", taglineEn: "Collects and parses logs",
              glyph: .doc, tint: .pink),
        entry(["loki"], ru: "Хранилище логов", en: "Log storage",
              taglineRu: "Хранение логов", taglineEn: "Stores logs",
              glyph: .doc, tint: .orange),
        entry(["dozzle"], ru: "Журналы контейнеров", en: "Container logs",
              taglineRu: "Просмотр журналов в браузере", taglineEn: "View logs in browser",
              glyph: .doc, tint: .blue),
        entry(["portainer"], ru: "Панель управления", en: "Control panel",
              taglineRu: "Управление контейнерами", taglineEn: "Manage containers",
              glyph: .box, tint: .purple,
              de: "Systemsteuerung", fr: "Panneau de contrôle", es: "Panel de control"),
        entry(["minio"], ru: "Архив", en: "Archive",
              taglineRu: "S3-совместимое хранилище", taglineEn: "S3-compatible storage",
              glyph: .folder, tint: .teal,
              de: "Archiv", fr: "Archive", es: "Archivo"),
        entry(["alpine", "busybox", "debian", "ubuntu", "fedora", "centos", "rockylinux"], ru: "Терминал", en: "Terminal",
              taglineRu: "Консоль в один тап", taglineEn: "Console in one tap",
              glyph: .term, tint: .dark,
              de: "Terminal", fr: "Terminal", es: "Terminal"),
        entry(["python"], ru: "Скрипты", en: "Scripts",
              taglineRu: "Python для задач и разработки", taglineEn: "Python for tasks and development",
              glyph: .term, tint: .orange),
        entry(["node", "nodejs"], ru: "Скрипты Node.js", en: "Node.js scripts",
              taglineRu: "JavaScript для задач и разработки", taglineEn: "JavaScript for tasks and development",
              glyph: .term, tint: .green),
        entry(["golang"], ru: "Скрипты Go", en: "Go scripts",
              taglineRu: "Go для задач и разработки", taglineEn: "Go for tasks and development",
              glyph: .term, tint: .teal),
        entry(["ruby"], ru: "Скрипты Ruby", en: "Ruby scripts",
              taglineRu: "Ruby для задач и разработки", taglineEn: "Ruby for tasks and development",
              glyph: .term, tint: .red),
        entry(["php"], ru: "Скрипты PHP", en: "PHP scripts",
              taglineRu: "PHP для задач и разработки", taglineEn: "PHP for tasks and development",
              glyph: .term, tint: .indigo),
        entry(["vaultwarden", "bitwarden"], ru: "Менеджер паролей", en: "Password manager",
              taglineRu: "Хранение паролей", taglineEn: "Stores passwords",
              glyph: .lock, tint: .blue,
              de: "Passwort-Manager", fr: "Gestionnaire de mots de passe", es: "Gestor de contraseñas"),
        entry(["jellyfin"], ru: "Медиасервер", en: "Media server",
              taglineRu: "Фильмы и музыка", taglineEn: "Movies and music",
              glyph: .play, tint: .purple,
              de: "Medienserver", fr: "Serveur multimédia", es: "Servidor multimedia"),
        entry(["plex"], ru: "Медиасервер Plex", en: "Plex media server",
              taglineRu: "Фильмы и музыка", taglineEn: "Movies and music",
              glyph: .play, tint: .orange),
        entry(["emby"], ru: "Медиасервер Emby", en: "Emby media server",
              taglineRu: "Фильмы и музыка", taglineEn: "Movies and music",
              glyph: .play, tint: .green),
        entry(["transmission"], ru: "Закачки", en: "Downloads",
              taglineRu: "Скачивание торрентов", taglineEn: "Torrent downloads",
              glyph: .arrowNE, tint: .blue),
        entry(["qbittorrent"], ru: "Закачки qBittorrent", en: "qBittorrent downloads",
              taglineRu: "Скачивание торрентов", taglineEn: "Torrent downloads",
              glyph: .arrowNE, tint: .blue),
        entry(["deluge"], ru: "Закачки Deluge", en: "Deluge downloads",
              taglineRu: "Скачивание торрентов", taglineEn: "Torrent downloads",
              glyph: .arrowNE, tint: .teal),
        entry(["sonarr"], ru: "Сериалы", en: "TV shows",
              taglineRu: "Автозагрузка сериалов", taglineEn: "TV show automation",
              glyph: .play, tint: .blue),
        entry(["radarr"], ru: "Фильмы", en: "Movies",
              taglineRu: "Автозагрузка фильмов", taglineEn: "Movie automation",
              glyph: .play, tint: .orange),
        entry(["pihole"], ru: "Блокировка рекламы", en: "Ad blocking",
              taglineRu: "DNS-фильтр для всей сети", taglineEn: "Network-wide DNS filter",
              glyph: .lock, tint: .red,
              de: "Werbeblocker", fr: "Blocage de publicités", es: "Bloqueo de anuncios"),
        entry(["adguardhome"], ru: "DNS-фильтр", en: "DNS filter",
              taglineRu: "Блокировка рекламы и трекеров", taglineEn: "Blocks ads and trackers",
              glyph: .lock, tint: .green),
        entry(["wireguard"], ru: "VPN WireGuard", en: "WireGuard VPN",
              taglineRu: "Удалённый доступ к сети", taglineEn: "Remote access to network",
              glyph: .globe, tint: .red),
        entry(["openvpn"], ru: "VPN OpenVPN", en: "OpenVPN VPN",
              taglineRu: "Удалённый доступ к сети", taglineEn: "Remote access to network",
              glyph: .globe, tint: .orange),
        entry(["tailscale"], ru: "VPN Tailscale", en: "Tailscale VPN",
              taglineRu: "Удалённый доступ к сети", taglineEn: "Remote access to network",
              glyph: .globe, tint: .indigo),
        entry(["immich"], ru: "Фотоархив", en: "Photo archive",
              taglineRu: "Резервная копия фото", taglineEn: "Photo backup",
              glyph: .cloud, tint: .purple,
              de: "Fotoarchiv", fr: "Archive photo", es: "Archivo de fotos"),
        entry(["photoprism"], ru: "Фотоархив PhotoPrism", en: "PhotoPrism archive",
              taglineRu: "Фото и альбомы", taglineEn: "Photos and albums",
              glyph: .cloud, tint: .orange),
        entry(["homeassistant", "home-assistant"], ru: "Умный дом", en: "Smart home",
              taglineRu: "Управление устройствами дома", taglineEn: "Home device control",
              glyph: .grid, tint: .blue,
              de: "Smart Home", fr: "Maison connectée", es: "Casa inteligente"),
        entry(["mattermost"], ru: "Командный чат", en: "Team chat",
              taglineRu: "Переписка команды", taglineEn: "Team messaging",
              glyph: .user, tint: .blue),
        entry(["rocket.chat", "rocketchat"], ru: "Командный чат Rocket.Chat", en: "Rocket.Chat",
              taglineRu: "Переписка команды", taglineEn: "Team messaging",
              glyph: .user, tint: .red),
        entry(["synapse", "matrix"], ru: "Мессенджер Matrix", en: "Matrix messenger",
              taglineRu: "Децентрализованный чат", taglineEn: "Decentralized chat",
              glyph: .user, tint: .green),
        entry(["gitlab"], ru: "Репозиторий GitLab", en: "GitLab repository",
              taglineRu: "Код и сборки проектов", taglineEn: "Code and CI",
              glyph: .layers, tint: .orange),
        entry(["gitea"], ru: "Репозиторий Gitea", en: "Gitea repository",
              taglineRu: "Код и задачи", taglineEn: "Code and issues",
              glyph: .layers, tint: .green,
              de: "Gitea-Repository", fr: "Dépôt Gitea", es: "Repositorio Gitea"),
        entry(["jenkins"], ru: "Сборка проектов", en: "Build server",
              taglineRu: "Автоматическая сборка", taglineEn: "Automated builds",
              glyph: .gear, tint: .red),
        entry(["drone"], ru: "Сборка Drone", en: "Drone CI",
              taglineRu: "Автоматическая сборка", taglineEn: "Automated builds",
              glyph: .gear, tint: .blue),
        entry(["registry"], ru: "Реестр образов", en: "Image registry",
              taglineRu: "Собственное хранилище образов", taglineEn: "Private image registry",
              glyph: .layers, tint: .blue),
        entry(["watchtower"], ru: "Обновление образов", en: "Image updates",
              taglineRu: "Автообновление контейнеров", taglineEn: "Auto-updates containers",
              glyph: .refresh, tint: .teal),
        entry(["n8n"], ru: "Автоматизация", en: "Automation",
              taglineRu: "Сценарии без кода", taglineEn: "No-code workflows",
              glyph: .ai, tint: .pink,
              de: "Automatisierung", fr: "Automatisation", es: "Automatización"),
        entry(["node-red", "nodered"], ru: "Сценарии", en: "Flows",
              taglineRu: "Визуальные сценарии", taglineEn: "Visual workflows",
              glyph: .grid, tint: .red),
        entry(["airflow"], ru: "Планировщик задач", en: "Task scheduler",
              taglineRu: "Расписание и пайплайны", taglineEn: "Schedules and pipelines",
              glyph: .grid, tint: .teal),
        entry(["ollama"], ru: "Локальная нейросеть", en: "Local AI",
              taglineRu: "Модели на телефоне", taglineEn: "Models on device",
              glyph: .ai, tint: .purple),
        entry(["open-webui"], ru: "Чат с нейросетью", en: "AI chat",
              taglineRu: "Веб-интерфейс для моделей", taglineEn: "Web UI for models",
              glyph: .ai, tint: .indigo),
        entry(["stirling-pdf"], ru: "Работа с PDF", en: "PDF tools",
              taglineRu: "Объединение и сжатие PDF", taglineEn: "Merge and compress PDFs",
              glyph: .doc, tint: .red),
        entry(["metabase"], ru: "Аналитика", en: "Analytics",
              taglineRu: "Отчёты по данным", taglineEn: "Data reports",
              glyph: .grid, tint: .indigo),
        entry(["superset"], ru: "Аналитика Superset", en: "Superset analytics",
              taglineRu: "Дашборды и отчёты", taglineEn: "Dashboards and reports",
              glyph: .grid, tint: .blue),
        entry(["drawio", "draw.io"], ru: "Диаграммы", en: "Diagrams",
              taglineRu: "Схемы и блок-схемы", taglineEn: "Diagrams and flowcharts",
              glyph: .layers, tint: .orange),
        entry(["excalidraw"], ru: "Схемы и доски", en: "Whiteboard",
              taglineRu: "Рисование схем от руки", taglineEn: "Hand-drawn diagrams",
              glyph: .pencil, tint: .purple),
        entry(["it-tools"], ru: "Набор утилит", en: "Toolbox",
              taglineRu: "Полезные инструменты", taglineEn: "Handy utilities",
              glyph: .gear, tint: .teal),
        entry(["homepage"], ru: "Домашняя панель", en: "Home dashboard",
              taglineRu: "Ссылки на сервисы", taglineEn: "Links to services",
              glyph: .grid, tint: .blue),
        entry(["homer"], ru: "Домашняя панель Homer", en: "Homer dashboard",
              taglineRu: "Ссылки на сервисы", taglineEn: "Links to services",
              glyph: .grid, tint: .teal),
        entry(["code-server", "coder"], ru: "VS Code в браузере", en: "VS Code in browser",
              taglineRu: "Разработка с телефона", taglineEn: "Code from phone",
              glyph: .term, tint: .blue),
        entry(["openssh-server"], ru: "SSH-сервер", en: "SSH server",
              taglineRu: "Доступ к терминалу", taglineEn: "Terminal access",
              glyph: .term, tint: .dark),
        entry(["duplicati"], ru: "Резервные копии", en: "Backups",
              taglineRu: "Копии данных в хранилища", taglineEn: "Back up data",
              glyph: .cloud, tint: .green),
        entry(["syncthing"], ru: "Синхронизация файлов", en: "File sync",
              taglineRu: "Обмен файлами между устройствами", taglineEn: "Sync files across devices",
              glyph: .refresh, tint: .blue),
        entry(["filebrowser"], ru: "Файловый менеджер", en: "File manager",
              taglineRu: "Файлы в браузере", taglineEn: "Files in browser",
              glyph: .folder, tint: .teal),
        entry(["ntopng"], ru: "Мониторинг сети", en: "Network monitor",
              taglineRu: "Трафик в локальной сети", taglineEn: "Local network traffic",
              glyph: .grid, tint: .green),
        entry(["rabbitmq"], ru: "Очередь сообщений", en: "Message queue",
              taglineRu: "Обмен сообщениями между сервисами", taglineEn: "Messaging between services",
              glyph: .layers, tint: .orange),
        entry(["kafka"], ru: "Поток данных", en: "Data stream",
              taglineRu: "Поток событий", taglineEn: "Event streaming",
              glyph: .layers, tint: .dark)
    ]

    private static func matchEntry(for image: String) -> Entry? {
        let normalized = image.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutDigest = normalized.split(separator: "@").first.map(String.init) ?? normalized
        let withoutTag = withoutDigest.split(separator: ":").first.map(String.init) ?? withoutDigest
        let lastComponent = withoutTag.split(separator: "/").last.map(String.init) ?? withoutTag
        for entry in entries {
            for prefix in entry.prefixes
            where lastComponent == prefix
                || withoutTag == prefix
                || withoutTag.hasPrefix(prefix + "/")
                || normalized.hasPrefix(prefix) {
                return entry
            }
        }
        return nil
    }

    private static func localized(_ values: [String: String]) -> String {
        if let exact = values[language], !exact.isEmpty { return exact }
        if let english = values["en"], !english.isEmpty { return english }
        if let russian = values["ru"], !russian.isEmpty { return russian }
        return values.values.first ?? ""
    }

    static func look(for image: String) -> AppLook? {
        guard let entry = matchEntry(for: image) else { return nil }
        return AppLook(
            name: localized(entry.names),
            tagline: localized(entry.taglines),
            glyph: entry.glyph,
            tint: entry.tint
        )
    }

    private static func isBuiltInName(_ value: String, for image: String) -> Bool {
        guard let entry = matchEntry(for: image) else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return entry.names.values.contains { $0.compare(trimmed, options: .caseInsensitive) == .orderedSame }
    }

    /// Человеческое имя: пользовательская метка `stead.name`, иначе
    /// локализованное встроенное имя популярного образа, иначе имя контейнера.
    static func displayName(name: String, image: String, labels: [String: String]) -> String {
        if let custom = labels[humanNameLabel]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty,
           !isBuiltInName(custom, for: image) {
            return custom
        }
        if let look = look(for: image), !look.name.isEmpty {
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
    /// берём первый веб-порт, иначе — первый проброшенный порт.
    static func webHostPort(ports: [Int], image: String) -> Int? {
        if let web = ports.first(where: { common.contains($0) }) { return web }
        if let first = ports.first { return first }
        return nil
    }
}
