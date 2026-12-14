// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Браузер реестра без сети: поддельный транспорт отвечает по адресам, а тесты
/// проверяют поведение — что спросили, что разобрали, что показали человеку.
///
/// Фикстуры сняты с живых ответов (14.12.2026): форма `tags/list` с `Link`,
/// манифест-лист `library/nginx:latest` и конфиг образа с наносекундами в дате.
final class RegistryBrowseTests: XCTestCase {
    private var transport: BrowseTransport!
    private var cache: RegistryBrowseCache!
    private let host = "registry.example.test"

    override func setUp() {
        transport = BrowseTransport()
        cache = RegistryBrowseCache()
        transport.routes["/v2/"] = RegistryResponse(
            status: 401,
            headers: [
                "WWW-Authenticate": #"Bearer realm="https://auth.example.test/token",service="registry.example.test""#,
            ],
            body: Data()
        )
        transport.routes["auth.example.test"] = RegistryResponse(
            status: 200,
            headers: [:],
            body: Data(#"{"token":"secret-token"}"#.utf8)
        )
    }

    private func makeBrowser(now: @escaping @Sendable () -> Date = Date.init) -> RegistryBrowser {
        RegistryBrowser(transport: transport, cache: cache, now: now)
    }

    /// Часы, которые двигаются только по команде теста.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_800_000_000)

        func now() -> Date {
            lock.lock(); defer { lock.unlock() }
            return current
        }

        func advance(_ seconds: TimeInterval) {
            lock.lock(); defer { lock.unlock() }
            current = current.addingTimeInterval(seconds)
        }
    }

    // MARK: - Теги

    func testTagsFollowNextLinkAndDropRepeats() async throws {
        transport.routes["https://\(host)/v2/library/nginx/tags/list?n=100"] = RegistryResponse(
            status: 200,
            headers: ["Link": "</v2/library/nginx/tags/list?last=1-slim&n=100>; rel=\"next\""],
            body: Data(#"{"name":"library/nginx","tags":["1","1-alpine","1-slim"]}"#.utf8)
        )
        transport.routes["https://\(host)/v2/library/nginx/tags/list?last=1-slim&n=100"] = RegistryResponse(
            status: 200,
            headers: [:],
            body: Data(#"{"name":"library/nginx","tags":["1-slim","alpine"]}"#.utf8)
        )

        let tags = try await makeBrowser().tags(registry: host, repository: "library/nginx")

        XCTAssertEqual(tags, ["1", "1-alpine", "1-slim", "alpine"], "порядок реестра, повторы убраны")
        XCTAssertEqual(transport.requestCount(host: host, path: "/v2/library/nginx/tags/list"), 2, "вторая страница запрошена")
    }

    func testTagsNullMeansEmptyList() async throws {
        transport.routes["https://\(host)/v2/team/app/tags/list?n=100"] = RegistryResponse(
            status: 200,
            headers: [:],
            body: Data(#"{"name":"team/app","tags":null}"#.utf8)
        )

        let tags = try await makeBrowser().tags(registry: host, repository: "team/app")

        XCTAssertEqual(tags, [])
    }

    func testTagsOnUnknownRepositorySayRepositoryNotFound() async {
        transport.routes["https://\(host)/v2/team/ghost/tags/list?n=100"] = RegistryResponse(
            status: 404,
            headers: [:],
            body: Data(#"{"errors":[{"code":"NAME_UNKNOWN"}]}"#.utf8)
        )

        do {
            _ = try await makeBrowser().tags(registry: host, repository: "team/ghost")
            XCTFail("ожидали отказ")
        } catch let error as RegistryError {
            XCTAssertEqual(error, .repositoryNotFound("team/ghost"))
            XCTAssertTrue(error.description.contains("нет репозитория"))
        } catch {
            XCTFail("чужая ошибка: \(error)")
        }
    }

    /// ghcr.io присылает в `WWW-Authenticate` шаблон `repository:user/image:pull`.
    /// Токен по такому scope не пускает даже в публичный образ (проверено на
    /// живом ghcr: 403), поэтому scope всегда берём по своему репозиторию.
    func testTokenScopeFollowsRequestedRepositoryNotRegistryTemplate() async throws {
        transport.routes["/v2/"] = RegistryResponse(
            status: 401,
            headers: [
                "WWW-Authenticate": #"Bearer realm="https://auth.example.test/token",service="registry.example.test",scope="repository:user/image:pull""#,
            ],
            body: Data()
        )
        transport.routes["https://\(host)/v2/library/nginx/tags/list?n=100"] = RegistryResponse(
            status: 200,
            headers: [:],
            body: Data(#"{"name":"library/nginx","tags":["1"]}"#.utf8)
        )

        _ = try await makeBrowser().tags(registry: host, repository: "library/nginx")

        let tokenRequest = try XCTUnwrap(transport.requests.first { $0.url.host == "auth.example.test" })
        let query = tokenRequest.url.query ?? ""
        XCTAssertTrue(query.contains("scope=repository:library/nginx:pull"), query)
        XCTAssertFalse(query.contains("user/image"), query)
    }

    func testRateLimitIsHumanTextAndDoesNotRetry() async {
        transport.routes["/v2/"] = RegistryResponse(
            status: 429,
            headers: [:],
            body: Data(#"{"errors":[{"code":"TOOMANYREQUESTS"}]}"#.utf8)
        )

        do {
            _ = try await makeBrowser().tags(registry: host, repository: "library/nginx")
            XCTFail("ожидали отказ")
        } catch let error as RegistryError {
            XCTAssertEqual(error, .rateLimited(registry: host))
            XCTAssertTrue(error.needsRegistrySignIn)
            XCTAssertEqual(transport.requestCount(host: host, path: "/v2/"), 1, "429 не повторяется")
        } catch {
            XCTFail("чужая ошибка: \(error)")
        }
    }

    func testInterruptedConnectionIsRetriedAndThenSaysSo() async {
        // Реестр не отвечает вовсе: три обрыва подряд.
        transport.interrupts["/v2/"] = 3

        do {
            _ = try await makeBrowser().tags(registry: host, repository: "library/nginx")
            XCTFail("ожидали отказ")
        } catch let error as RegistryError {
            guard case .transferInterrupted(let reason) = error else {
                return XCTFail("ожидали обрыв связи, получили \(error)")
            }
            XCTAssertTrue(reason.contains("оборвалась"))
            XCTAssertEqual(transport.requestCount(host: host, path: "/v2/"), 3, "повторов столько, сколько в политике")
        } catch {
            XCTFail("чужая ошибка: \(error)")
        }
    }

    // MARK: - Карточка тега

    func testTagDetailTakesArm64SizeAndBuildDate() async throws {
        let indexDigest = "sha256:1111111111111111111111111111111111111111111111111111111111111111"
        let armDigest = "sha256:2222222222222222222222222222222222222222222222222222222222222222"
        let amdDigest = "sha256:3333333333333333333333333333333333333333333333333333333333333333"
        let configDigest = "sha256:4444444444444444444444444444444444444444444444444444444444444444"

        transport.routes["/v2/library/nginx/manifests/latest"] = RegistryResponse(
            status: 200,
            headers: [
                "Content-Type": "application/vnd.oci.image.index.v1+json",
                "Docker-Content-Digest": indexDigest,
            ],
            body: Data("""
            {"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json",
             "manifests":[
              {"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"\(amdDigest)","size":2291,
               "platform":{"architecture":"amd64","os":"linux"}},
              {"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"\(armDigest)","size":2293,
               "platform":{"architecture":"arm64","os":"linux"}},
              {"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:5555","size":841,
               "platform":{"architecture":"unknown","os":"unknown"}}]}
            """.utf8)
        )
        transport.routes["/v2/library/nginx/manifests/\(armDigest)"] = RegistryResponse(
            status: 200,
            headers: ["Docker-Content-Digest": armDigest],
            body: Data("""
            {"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json",
             "config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"\(configDigest)","size":8000},
             "layers":[
              {"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"sha256:a1","size":30000000},
              {"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"sha256:a2","size":35554703}]}
            """.utf8)
        )
        transport.routes["/v2/library/nginx/blobs/\(configDigest)"] = RegistryResponse(
            status: 200,
            headers: [:],
            body: Data(#"{"architecture":"arm64","os":"linux","created":"2026-12-09T21:23:15.825547579Z"}"#.utf8)
        )

        let tag = try await makeBrowser().tag(registry: host, repository: "library/nginx", tag: "latest")

        XCTAssertEqual(tag.digest, indexDigest, "digest тега — манифест-лист, как у docker pull name@digest")
        XCTAssertEqual(tag.sizeBytes, 65_554_703, "сумма слоёв arm64 — столько и скачается")
        XCTAssertEqual(tag.layerCount, 2)
        XCTAssertEqual(tag.platform, "linux/arm64")
        XCTAssertTrue(tag.runsOnIPhone)
        let created = try XCTUnwrap(tag.createdAt)
        XCTAssertEqual(created.timeIntervalSince1970, 1_796_851_395, accuracy: 1, "дата из конфига, наносекунды разобраны")
        XCTAssertEqual(transport.requestCount(host: host, path: "/v2/library/nginx/manifests/\(amdDigest)"), 0, "чужой вариант не качаем")
    }

    func testTagDetailOfAmd64OnlyImageSaysItWillNotRun() async throws {
        let digest = "sha256:7777777777777777777777777777777777777777777777777777777777777777"
        let configDigest = "sha256:8888888888888888888888888888888888888888888888888888888888888888"
        transport.routes["/v2/team/app/manifests/1.0"] = RegistryResponse(
            status: 200,
            headers: ["Docker-Content-Digest": digest],
            body: Data("""
            {"schemaVersion":2,"config":{"mediaType":"application/vnd.oci.image.config.v1+json",
             "digest":"\(configDigest)","size":500},
             "layers":[{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"sha256:b1","size":1024}]}
            """.utf8)
        )
        transport.routes["/v2/team/app/blobs/\(configDigest)"] = RegistryResponse(
            status: 200,
            headers: [:],
            body: Data(#"{"architecture":"amd64","os":"linux","created":"2026-01-02T03:04:05Z"}"#.utf8)
        )

        let tag = try await makeBrowser().tag(registry: host, repository: "team/app", tag: "1.0")

        XCTAssertFalse(tag.runsOnIPhone)
        XCTAssertEqual(tag.platform, "linux/amd64")
        XCTAssertEqual(tag.sizeBytes, 1024)
    }

    func testMissingTagSaysImageNotFound() async {
        transport.routes["/v2/library/nginx/manifests/9.9"] = RegistryResponse(
            status: 404,
            headers: [:],
            body: Data()
        )

        do {
            _ = try await makeBrowser().tag(registry: host, repository: "library/nginx", tag: "9.9")
            XCTFail("ожидали отказ")
        } catch let error as RegistryError {
            XCTAssertEqual(error, .notFound("nginx:9.9"))
            XCTAssertTrue(error.description.contains("нет в реестре"))
        } catch {
            XCTFail("чужая ошибка: \(error)")
        }
    }

    // MARK: - Каталог

    func testClosedCatalogIsNotAPlatformFailure() async {
        transport.routes["/v2/_catalog"] = RegistryResponse(status: 401, headers: [:], body: Data())

        do {
            _ = try await makeBrowser().repositories(registry: host)
            XCTFail("ожидали отказ")
        } catch let error as RegistryError {
            XCTAssertEqual(error, .catalogUnavailable(host))
            XCTAssertTrue(error.description.contains("вручную"), "человеку нужен следующий шаг, а не код ответа")
        } catch {
            XCTFail("чужая ошибка: \(error)")
        }
    }

    func testCatalogListIsParsed() async throws {
        transport.routes["/v2/_catalog"] = RegistryResponse(
            status: 200,
            headers: [:],
            body: Data(#"{"repositories":["team/app","team/db"]}"#.utf8)
        )

        let repositories = try await makeBrowser().repositories(registry: host)

        XCTAssertEqual(repositories, ["team/app", "team/db"])
    }

    // MARK: - Docker Hub

    func testSearchHitsAreParsedFromHubShape() async throws {
        transport.routes["hub.docker.com"] = RegistryResponse(
            status: 200,
            headers: [:],
            body: Data("""
            {"count":52926,"results":[
             {"repo_name":"redis/redis-stack-server","short_description":"Redis Stack Server",
              "star_count":104,"pull_count":35836508,"is_official":false},
             {"repo_name":"redis","short_description":"Redis is the world’s fastest data platform",
              "star_count":13645,"pull_count":11934981990,"is_official":true}]}
            """.utf8)
        )

        let hits = try await makeBrowser().searchDockerHub("redis")

        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(hits[1].repository, "library/redis")
        XCTAssertEqual(hits[1].starCount, 13645)
        XCTAssertEqual(hits[1].pullCount, 11_934_981_990)
        XCTAssertTrue(hits[1].official)
        XCTAssertEqual(hits[0].repository, "redis/redis-stack-server")
        XCTAssertFalse(hits[0].official)
        XCTAssertEqual(transport.requests.first?.url.host, "hub.docker.com")
    }

    func testHubRepositoryInfoHasDescriptionAndStars() async throws {
        transport.routes["hub.docker.com"] = RegistryResponse(
            status: 200,
            headers: [:],
            body: Data("""
            {"name":"nginx","namespace":"library","description":"Official build of Nginx.",
             "star_count":21447,"pull_count":13720685384,"last_updated":"2026-12-14T04:52:05.62765Z"}
            """.utf8)
        )

        let info = try await makeBrowser().info(registry: "docker.io", repository: "nginx")

        XCTAssertEqual(info.name, "nginx")
        XCTAssertEqual(info.namespace, "library")
        XCTAssertEqual(info.summary, "Official build of Nginx.")
        XCTAssertEqual(info.starCount, 21447)
        XCTAssertEqual(info.pullCount, 13_720_685_384)
        XCTAssertEqual(info.official, true)
        XCTAssertEqual(info.source, "Docker Hub")
        let updated = try XCTUnwrap(info.lastUpdated)
        XCTAssertEqual(updated.timeIntervalSince1970, 1_797_223_925, accuracy: 1)
        XCTAssertEqual(transport.requests.last?.url.path, "/v2/repositories/library/nginx")
    }

    func testOtherRegistryHasNoStoreMetadataAndNoExtraRequests() async throws {
        let info = try await makeBrowser().info(registry: host, repository: "team/app")

        XCTAssertFalse(info.hasStoreMetadata, "у не-Hub описания и звёзд нет — и выдумывать их нельзя")
        XCTAssertNil(info.starCount)
        XCTAssertNil(info.official)
        XCTAssertEqual(info.source, host)
        XCTAssertTrue(transport.requests.isEmpty, "за метаданными в чужой реестр не ходим")
    }

    func testHubMetadataRateLimitKeepsText() async {
        transport.routes["hub.docker.com"] = RegistryResponse(
            status: 429,
            headers: [:],
            body: Data(#"{"errors":[{"code":"TOOMANYREQUESTS"}]}"#.utf8)
        )

        do {
            _ = try await makeBrowser().info(registry: "docker.io", repository: "grafana")
            XCTFail("ожидали отказ")
        } catch let error as RegistryError {
            XCTAssertTrue(error.description.contains("лимит"))
        } catch {
            XCTFail("чужая ошибка: \(error)")
        }
    }

    // MARK: - Кэш

    func testTagsComeFromCacheWithinTTL() async throws {
        let clock = Clock()
        transport.routes["https://\(host)/v2/team/app/tags/list?n=100"] = RegistryResponse(
            status: 200,
            headers: [:],
            body: Data(#"{"name":"team/app","tags":["1"]}"#.utf8)
        )
        let browser = makeBrowser(now: { clock.now() })

        _ = try await browser.tags(registry: host, repository: "team/app")
        clock.advance(RegistryBrowser.tagListTTL - 1)
        _ = try await browser.tags(registry: host, repository: "team/app")

        XCTAssertEqual(transport.requestCount(host: host, path: "/v2/team/app/tags/list"), 1, "второй вход в экран — без запроса")
    }

    func testTagsAreRequestedAgainAfterTTL() async throws {
        let clock = Clock()
        transport.routes["https://\(host)/v2/team/app/tags/list?n=100"] = RegistryResponse(
            status: 200,
            headers: [:],
            body: Data(#"{"name":"team/app","tags":["1"]}"#.utf8)
        )
        let browser = makeBrowser(now: { clock.now() })

        _ = try await browser.tags(registry: host, repository: "team/app")
        clock.advance(RegistryBrowser.tagListTTL + 1)
        _ = try await browser.tags(registry: host, repository: "team/app")

        XCTAssertEqual(transport.requestCount(host: host, path: "/v2/team/app/tags/list"), 2)
    }

    // MARK: - Имена и разбор мелочей

    func testHubRepositoryNameGetsLibraryAndDisplayDropsIt() {
        XCTAssertEqual(RegistryBrowser.repositoryName(registry: "docker.io", repository: "nginx"), "library/nginx")
        XCTAssertEqual(RegistryBrowser.repositoryName(registry: "docker.io", repository: "grafana/grafana"), "grafana/grafana")
        XCTAssertEqual(RegistryBrowser.repositoryName(registry: host, repository: "Team/App/"), "team/app")
        XCTAssertEqual(
            RegistryBrowser.repositoryName(registry: "docker.io", repository: "registry-1.docker.io/library/nginx"),
            "library/nginx"
        )
        XCTAssertEqual(RegistryBrowser.displayName(of: "library/nginx"), "nginx")
        XCTAssertEqual(RegistryBrowser.displayName(of: "team/app"), "team/app")
        XCTAssertEqual(RegistryBrowser.host("index.docker.io"), "registry-1.docker.io")
    }

    func testNextPageParsesRealLinkHeader() {
        XCTAssertEqual(
            RegistryBrowser.nextPage(from: "</v2/library/nginx/tags/list?last=1-alpine-slim&n=5>; rel=\"next\""),
            "/v2/library/nginx/tags/list?last=1-alpine-slim&n=5"
        )
        XCTAssertNil(RegistryBrowser.nextPage(from: nil))
        XCTAssertNil(RegistryBrowser.nextPage(from: "<https://example.test/x>; rel=\"prev\""))
    }

    func testDatesFromRealRegistryAndHubStrings() throws {
        let nanos = try XCTUnwrap(RegistryBrowser.date(fromISO8601: "2026-12-09T21:23:15.825547579Z"))
        let micros = try XCTUnwrap(RegistryBrowser.date(fromISO8601: "2026-12-14T04:52:05.62765Z"))
        let plain = try XCTUnwrap(RegistryBrowser.date(fromISO8601: "2026-01-02T03:04:05Z"))
        XCTAssertEqual(nanos.timeIntervalSince1970, 1_796_851_395, accuracy: 1)
        XCTAssertEqual(micros.timeIntervalSince1970, 1_797_223_925, accuracy: 1)
        XCTAssertEqual(plain.timeIntervalSince1970, 1_767_323_045, accuracy: 1)
        XCTAssertNil(RegistryBrowser.date(fromISO8601: ""))
        XCTAssertNil(RegistryBrowser.date(fromISO8601: "вчера"))
    }
}

/// Транспорт по адресам: точный URL, затем путь, затем хост. Так один и тот же
/// тест видит и запрос страницы с её `Link`, и обращение к `hub.docker.com`.
private final class BrowseTransport: RegistryTransport, @unchecked Sendable {
    var routes: [String: RegistryResponse] = [:]
    /// Путь → сколько раз оборвать связь до успеха.
    var interrupts: [String: Int] = [:]
    private(set) var requests: [RegistryRequest] = []

    func get(_ request: RegistryRequest) async throws -> RegistryResponse {
        requests.append(request)
        // Foundation на Linux не сохраняет хвостовой слэш у `/v2/`: путь
        // приходит как `/v2`. Адреса сравниваем без него.
        let key = Self.normalized(request.url.path)
        if let remaining = interrupts[key] ?? interrupts[key + "/"], remaining > 0 {
            interrupts[key] = remaining - 1
            interrupts[key + "/"] = remaining - 1
            throw RegistryTransferInterrupted(reason: "тест: связь оборвалась")
        }
        if let exact = routes[request.url.absoluteString] { return exact }
        if let byPath = routes[request.url.path] { return byPath }
        if let byPath = routes[request.url.path + "/"] { return byPath }
        if let host = request.url.host, let byHost = routes[host] { return byHost }
        return RegistryResponse(status: 404, headers: [:], body: Data())
    }

    /// Сколько раз спрашивали путь: видно повтор и кэш.
    func requestCount(host: String, path: String) -> Int {
        let wanted = Self.normalized(path)
        return requests.filter { $0.url.host == host && Self.normalized($0.url.path) == wanted }.count
    }

    private static func normalized(_ path: String) -> String {
        var value = path
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        return value
    }
}
