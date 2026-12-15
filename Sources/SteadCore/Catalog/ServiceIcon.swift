// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Иконка сервиса по его образу: SF Symbol выбирается по категории образа.
///
/// Интернет не нужен: категория определяется по имени образа (`nginx:alpine`,
/// `docker.io/library/postgres:16`, `ghcr.io/owner/code-server:latest`).
/// Каталог поставляемых сервисов пуст, поэтому это единственный источник
/// подсказки для карточек и списка образов.
public enum ServiceIcon {
    /// Категория образа. Имена символов — только системные SF Symbols.
    public enum Kind: String, CaseIterable, Sendable {
        case web
        case code
        case database
        case files
        case media
        case download
        case monitoring
        case network
        case mail
        case terminal
        case registry
        case generic

        /// Имя SF Symbol для категории.
        public var symbol: String {
            switch self {
            case .web: return "globe"
            case .code: return "chevron.left.forwardslash.chevron.right"
            case .database: return "cylinder"
            case .files: return "folder"
            case .media: return "play.rectangle"
            case .download: return "arrow.down.circle"
            case .monitoring: return "chart.xyaxis.line"
            case .network: return "network"
            case .mail: return "envelope"
            case .terminal: return "terminal"
            case .registry: return "shippingbox"
            case .generic: return "shippingbox"
            }
        }
    }

    /// Имя SF Symbol для образа. Неизвестный образ получает нейтральную иконку.
    public static func symbol(for image: String) -> String {
        kind(for: image).symbol
    }

    /// Категория образа по его ссылке.
    public static func kind(for image: String) -> Kind {
        let tokens = tokens(of: image)
        guard !tokens.isEmpty else { return .generic }
        for rule in rules {
            if !rule.keywords.isDisjoint(with: tokens) {
                return rule.kind
            }
        }
        return .generic
    }

    /// Правила в порядке приоритета: частные продукты раньше общих слов
    /// («web», «db»), чтобы `nextcloud` не стал браузером.
    private static let rules: [(kind: Kind, keywords: Set<String>)] = [
        (.files, [
            "nextcloud", "owncloud", "filebrowser", "seafile", "syncthing",
            "sftp", "ftp", "ftps", "smb", "samba", "nas", "files", "storage",
            "minio", "backup", "duplicati", "restic", "rsync", "webdav",
        ]),
        (.code, [
            "git", "gitea", "gitlab", "gogs", "forgejo", "code", "vscode",
            "code-server", "openvscode", "coder", "node", "npm", "deno", "bun",
            "python", "pypi", "golang", "rust", "cargo", "java", "maven",
            "gradle", "php", "composer", "ruby", "rails", "dotnet", "swift",
            "compiler", "build", "jenkins", "drone", "woodpecker", "runner",
            "ci", "dev", "develop", "editor", "ide",
        ]),
        (.database, [
            "postgres", "postgresql", "postgis", "mysql", "mariadb", "mongo",
            "mongodb", "redis", "valkey", "sqlite", "influx", "influxdb",
            "clickhouse", "cassandra", "cockroach", "cockroachdb", "elasticsearch",
            "opensearch", "meilisearch", "typesense", "qdrant", "neo4j", "db",
            "database", "sql",
        ]),
        (.media, [
            "jellyfin", "plex", "emby", "photoprism", "immich", "photos",
            "photo", "video", "film", "media", "music", "navidrome",
            "audiobookshelf", "airsonic", "stream", "ffmpeg", "handbrake",
            "kodi", "mpd", "transcode",
        ]),
        (.download, [
            "transmission", "qbittorrent", "deluge", "aria2", "jackett",
            "sonarr", "radarr", "prowlarr", "lidarr", "sabnzbd", "nzbget",
            "download", "torrent",
        ]),
        (.monitoring, [
            "prometheus", "grafana", "uptime", "netdata", "loki",
            "alertmanager", "zabbix", "nagios", "diagnostics", "speedtest",
            "health", "monitor", "monitoring", "exporters", "exporter",
        ]),
        (.network, [
            "wireguard", "tailscale", "zerotier", "pihole", "pi-hole",
            "adguard", "unbound", "dnsmasq", "dns", "vpn", "proxy", "router",
            "tor", "caddy", "traefik", "haproxy", "envoy", "iptables",
        ]),
        (.mail, [
            "mail", "smtp", "imap", "postfix", "dovecot", "mailhog",
            "mailpit", "roundcube", "stalwart", "envelope", "mailserver",
        ]),
        (.terminal, [
            "alpine", "busybox", "debian", "ubuntu", "fedora", "archlinux",
            "shell", "bash", "zsh", "terminal", "toolbox", "debug",
            "interactive", "ttyd", "sshd", "ssh", "init", "scratch",
        ]),
        (.registry, ["registry", "harbor", "distribution"]),
        (.web, [
            "nginx", "apache", "httpd", "wordpress", "ghost", "hugo",
            "jekyll", "web", "browser", "chrome", "chromium", "firefox",
            "safari", "brave", "excalidraw", "drawio", "gotify", "apprise",
            "site", "website", "http",
        ]),
        (.generic, ["docker", "container", "app", "service"]),
    ]

    /// Слова из имени образа: без реестра, тега и digest, по разделителям.
    private static func tokens(of image: String) -> Set<String> {
        var name = image.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let at = name.firstIndex(of: "@") {
            name = String(name[..<at])
        }
        // Тег отделяем только у последнего компонента: `registry:5000/app:1`.
        if let slash = name.lastIndex(of: "/") {
            let head = String(name[..<slash])
            var tail = String(name[name.index(after: slash)...])
            if let colon = tail.firstIndex(of: ":") {
                tail = String(tail[..<colon])
            }
            name = head + "/" + tail
        } else if let colon = name.firstIndex(of: ":") {
            name = String(name[..<colon])
        }
        let base = name.split(separator: "/").last.map(String.init) ?? name
        return Set(
            base.split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { !$0.isEmpty }
        )
    }
}
