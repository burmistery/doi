import SwiftUI
import UIKit

/// Иконки образов с Docker Hub: страница образа содержит ссылку на логотип
/// (`repo-logos/...`). Скачиваем его один раз, храним в кэше на диске и в
/// памяти и раздаём плиткам в «Библиотеке» и «Приложениях».
@MainActor
final class RemoteIconStore: ObservableObject {
    static let shared = RemoteIconStore()

    /// Меняется после каждого успешного скачивания/чтения из кэша, чтобы
    /// SwiftUI перерисовал плитки.
    @Published private(set) var revision = 0

    private var images: [String: UIImage] = [:]
    private var loading: Set<String> = []
    private var failed: Set<String> = []
    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        session = URLSession(configuration: config)
    }

    func image(for reference: String) -> UIImage? {
        let key = Self.key(reference)
        guard !key.isEmpty else { return nil }
        if let cached = images[key] { return cached }
        if let disk = Self.readCache(key: key) {
            images[key] = disk
            return disk
        }
        return nil
    }

    func load(_ reference: String) {
        let key = Self.key(reference)
        guard !key.isEmpty, images[key] == nil, !loading.contains(key), !failed.contains(key) else { return }
        if let disk = Self.readCache(key: key) {
            images[key] = disk
            revision += 1
            return
        }
        loading.insert(key)
        Task { [weak self] in
            guard let self else { return }
            let image = await self.fetchIcon(reference: reference)
            self.loading.remove(key)
            if let image {
                self.images[key] = image
                Self.writeCache(image, key: key)
                self.revision += 1
            } else {
                self.failed.insert(key)
            }
        }
    }

    private func fetchIcon(reference: String) async -> UIImage? {
        guard let pageURL = Self.hubPageURL(for: reference) else { return nil }
        guard let (htmlData, response) = try? await session.data(from: pageURL),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let html = String(data: htmlData, encoding: .utf8) else { return nil }
        guard let logoString = Self.findLogoURL(in: html),
              let resolved = URL(string: logoString, relativeTo: pageURL)?.absoluteURL else { return nil }
        guard let (imageData, imageResponse) = try? await session.data(from: resolved),
              let imageHTTP = imageResponse as? HTTPURLResponse, (200..<300).contains(imageHTTP.statusCode),
              let image = UIImage(data: imageData), image.size.width > 0, image.size.height > 0 else {
            return nil
        }
        return image
    }

    // MARK: - Разбор ссылки и кэш

    /// `nextcloud:29` → `https://hub.docker.com/_/nextcloud`,
    /// `linuxserver/plex:latest` → `https://hub.docker.com/r/linuxserver/plex`.
    static func hubPageURL(for reference: String) -> URL? {
        var cleaned = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let at = cleaned.firstIndex(of: "@") { cleaned = String(cleaned[..<at]) }
        let parts = cleaned.split(separator: "/").map(String.init)
        guard var last = parts.last, !last.isEmpty else { return nil }
        if let colon = last.lastIndex(of: ":") {
            last = String(last[..<colon])
        }
        guard !last.isEmpty else { return nil }
        if parts.count >= 2 {
            let owner = parts[0]
            // Имя с доменом реестра (ghcr.io, quay.io) — не Docker Hub.
            if owner.contains(".") || owner.contains(":") { return nil }
            let repo = last.lowercased()
            let namespace = owner.lowercased()
            return URL(string: "https://hub.docker.com/r/\(namespace)/\(repo)")
        }
        return URL(string: "https://hub.docker.com/_/\(last.lowercased())")
    }

    static func findLogoURL(in html: String) -> String? {
        let patterns = [
            "https://[A-Za-z0-9._/-]*repo-logos[A-Za-z0-9._/-]*\\.(?:png|jpg|jpeg|svg|webp)",
            "https://[A-Za-z0-9._/-]*cloudfront\\.net[A-Za-z0-9._/-]*logo[A-Za-z0-9._/-]*\\.(?:png|jpg|jpeg|svg|webp)"
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(html.startIndex..<html.endIndex, in: html)
            if let match = regex.firstMatch(in: html, options: [], range: range),
               let matchRange = Range(match.range, in: html) {
                return String(html[matchRange])
            }
        }
        return nil
    }

    private static func key(_ reference: String) -> String {
        var cleaned = reference.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let at = cleaned.firstIndex(of: "@") { cleaned = String(cleaned[..<at]) }
        return cleaned.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }

    private static func cacheDirectory() -> URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("stead-icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func diskURL(key: String) -> URL? {
        cacheDirectory()?.appendingPathComponent(key + ".img")
    }

    private static func readCache(key: String) -> UIImage? {
        guard let url = diskURL(key: key), let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    private static func writeCache(_ image: UIImage, key: String) {
        guard let url = diskURL(key: key), let data = image.pngData() else { return }
        try? data.write(to: url, options: .atomic)
    }
}
