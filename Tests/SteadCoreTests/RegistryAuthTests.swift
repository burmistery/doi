// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Лимит Docker Hub и вход в реестр (`t_0a098f2a`).
///
/// Главное, что здесь проверяется: отказ реестра (429/401) выходит на первом же
/// ответе, а повторяются только обрывы связи. Восемь минут ожидания ради
/// «нужны учётные данные» не должны вернуться.
final class RegistryAuthTests: XCTestCase {
    private var root: URL!
    private var transport: FakeRegistryTransport!
    private var layout: ImageLayout!

    /// Docker Hub: короткое имя, как его пишет человек.
    private let hubReference = "kasmweb/doom:1.16.0"
    private let hubManifestPath = "/v2/kasmweb/doom/manifests/1.16.0"
    private let hubChallenge = #"Bearer realm="https://auth.docker.io/token",service="registry.docker.io""#

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-auth-\\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        transport = FakeRegistryTransport()
        layout = ImageLayout(root: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Клиент без задержек: тесты про поведение, а не про секунды.
    private func makeClient(
        credentials: (any RegistryCredentialSource)? = nil
    ) -> RegistryClient {
        RegistryClient(
            transport: transport,
            credentials: credentials,
            retry: RegistryRetryPolicy(attempts: 3, firstDelay: .milliseconds(1))
        )
    }

    /// Анонимный Docker Hub: `/v2/` отвечает 401 с Bearer-челленджем.
    private func serveHubChallenge() {
        transport.routes["/v2/"] = RegistryResponse(
            status: 401,
            headers: ["WWW-Authenticate": hubChallenge],
            body: Data()
        )
        transport.routes["/token"] = RegistryResponse(
            status: 200,
            headers: [:],
            body: Data(#"{"token":"hub-token"}"#.utf8)
        )
    }

    /// Манифест arm64 без слоёв: тесту хватает конфига и одного слоя.
    @discardableResult
    private func serveHubManifest(layer: Data = Data(repeating: 0xA1, count: 1024)) -> String {
        let config = ImageLayoutTests.configJSON(architecture: "arm64")
        let configDigest = SHA256.digest(of: config)
        let layerDigest = SHA256.digest(of: layer)
        let manifest = ImageLayoutTests.manifestJSON(
            config: (configDigest, Int64(config.count)),
            layers: [(layerDigest, Int64(layer.count))]
        )
        transport.blobs[configDigest] = config
        transport.blobs[layerDigest] = layer
        transport.routes[hubManifestPath] = RegistryResponse(
            status: 200,
            headers: [
                "Content-Type": "application/vnd.oci.image.manifest.v1+json",
                "Docker-Content-Digest": SHA256.digest(of: manifest),
            ],
            body: manifest
        )
        return layerDigest
    }

    private func failure(_ block: () async throws -> Void) async -> Error? {
        do {
            try await block()
            return nil
        } catch {
            return error
        }
    }

    private func ru(_ message: LocalizedMessage) -> String {
        message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    // MARK: - Лимит: падаем на первом ответе

    /// 429 на `/v2/` — это ответ, а не помеха: один запрос, точный текст,
    /// ни одного байта слоёв.
    func testDockerHubRateLimitIsReportedOnFirstAnswer() async throws {
        transport.routes["/v2/"] = RegistryResponse(
            status: 429,
            headers: [:],
            body: Data(#"{"errors":[{"code":"TOOMANYREQUESTS","message":"too many requests"}]}"#.utf8)
        )
        let started = Date()
        let error = await failure {
            _ = try await makeClient().pull(reference: hubReference, into: layout)
        }
        let elapsed = Date().timeIntervalSince(started)

        let registry = try XCTUnwrap(error as? RegistryError)
        XCTAssertEqual(registry.message.key, "registry.error.rate.limit.hub")
        XCTAssertEqual(
            ru(registry.message),
            "Docker Hub: исчерпан лимит анонимных загрузок (100 за 6 часов). "
                + "Войдите в Docker Hub или попробуйте позже."
        )
        XCTAssertEqual(transport.requestCount("/v2/"), 1, "429 не повторяем — это ответ реестра")
        XCTAssertEqual(transport.downloads.count, 0, "до слоёв дело не должно доходить")
        XCTAssertTrue(try layout.images().isEmpty)
        XCTAssertLessThan(elapsed, 5, "отказ должен быть сразу, а не через минуты")
        XCTAssertTrue(registry.needsRegistrySignIn)
        XCTAssertEqual(registry.signInTitle, .text("registry.sign.in.hub"))
        XCTAssertEqual(ru(registry.signInTitle), "Войти в Docker Hub")
    }

    /// Docker Hub отвечает 401 с `toomanyrequests` в теле — это тот же лимит,
    /// и текст должен быть про лимит, а не про закрытый образ.
    func testRateLimitBodyOnUnauthorizedIsStillRateLimit() async throws {
        transport.routes["/v2/"] = RegistryResponse(status: 401, headers: [:], body: Data())
        transport.routes["/token"] = RegistryResponse(
            status: 401,
            headers: [:],
            body: Data(#"{"errors":[{"code":"TOOMANYREQUESTS"}]}"#.utf8)
        )
        transport.routes["/v2/"] = RegistryResponse(
            status: 401,
            headers: ["WWW-Authenticate": hubChallenge],
            body: Data()
        )
        let error = await failure {
            _ = try await makeClient().pull(reference: hubReference, into: layout)
        }
        let registry = try XCTUnwrap(error as? RegistryError)
        XCTAssertTrue(ru(registry.message).hasPrefix("Docker Hub: исчерпан лимит"), ru(registry.message))
        XCTAssertEqual(transport.requestCount("/token"), 1, "и здесь повтор не нужен")
    }

    /// Лимит на адресе слоя: слои уже пошли, но отказ всё равно показываем
    /// сразу и не повторяем.
    func testRateLimitOnLayerIsNotRetried() async throws {
        serveHubChallenge()
        let digest = serveHubManifest()
        transport.routes["/v2/kasmweb/doom/blobs/\(digest)"] = RegistryResponse(
            status: 429,
            headers: [:],
            body: Data(#"{"errors":[{"code":"TOOMANYREQUESTS"}]}"#.utf8)
        )
        let error = await failure {
            _ = try await makeClient().pull(reference: hubReference, into: layout)
        }
        let registry = try XCTUnwrap(error as? RegistryError)
        guard case .rateLimited = registry else {
            return XCTFail("ожидали rateLimited, получили \(registry)")
        }
        XCTAssertEqual(transport.downloads.count, 1, "один запрос слоя, без повторов")
        XCTAssertFalse(layout.hasBlob(digest))
    }

    // MARK: - Закрытый реестр

    /// Без токена закрытый образ: «нужны учётные данные» сразу, а не таймаут.
    func testPrivateImageNeedsCredentialsRightAway() async throws {
        transport.routes["/v2/"] = RegistryResponse(
            status: 401,
            headers: ["WWW-Authenticate": #"Basic realm="private""#],
            body: Data()
        )
        let error = await failure {
            _ = try await makeClient().pull(reference: hubReference, into: layout)
        }
        let registry = try XCTUnwrap(error as? RegistryError)
        XCTAssertEqual(registry.message.key, "registry.error.unauthorized")
        XCTAssertEqual(ru(registry.message), "Этот образ в закрытом реестре — нужны учётные данные.")
        XCTAssertEqual(transport.requestCount("/v2/"), 1)
        XCTAssertEqual(transport.downloads.count, 0)
        XCTAssertTrue(registry.needsRegistrySignIn)
    }

    // MARK: - Вход в реестр повышает предел

    /// С учётными данными токен просим от своего имени (Basic), и он же уходит
    /// в манифест: Docker Hub считает такие загрузки по лимиту вошедшего.
    func testCredentialsAreSentAsBasicAndTokenIsUsed() async throws {
        serveHubChallenge()
        serveHubManifest()
        let credentials = RegistryCredentialBook([
            RegistryCredentials(server: "docker.io", login: "burmistery", token: "dckr_pat_secret"),
        ])

        _ = try await makeClient(credentials: credentials).pull(reference: hubReference, into: layout)

        let tokenRequest = try XCTUnwrap(transport.requests.first { $0.url.path == "/token" })
        let expected = "Basic " + Data("burmistery:dckr_pat_secret".utf8).base64EncodedString()
        XCTAssertEqual(tokenRequest.headers["Authorization"], expected, "токен уходит от имени вошедшего")
        XCTAssertTrue(tokenRequest.url.query?.contains("scope=repository:kasmweb/doom:pull") == true)

        let manifestRequest = try XCTUnwrap(transport.requests.first { $0.url.path == hubManifestPath })
        XCTAssertEqual(manifestRequest.headers["Authorization"], "Bearer hub-token")
        XCTAssertTrue(try layout.hasBlob(try XCTUnwrap(layout.images().first?.digest)))
    }

    /// Учётные данные, которые реестр не принял, — всё равно «нужен вход»,
    /// а не «нет сети».
    func testRejectedCredentialsAreReportedAsCredentials() async throws {
        transport.routes["/v2/"] = RegistryResponse(
            status: 401,
            headers: ["WWW-Authenticate": hubChallenge],
            body: Data()
        )
        transport.routes["/token"] = RegistryResponse(status: 401, headers: [:], body: Data())
        let credentials = RegistryCredentialBook([
            RegistryCredentials(server: "registry-1.docker.io", login: "burmistery", token: "wrong"),
        ])
        let error = await failure {
            _ = try await makeClient(credentials: credentials).pull(reference: hubReference, into: layout)
        }
        let registry = try XCTUnwrap(error as? RegistryError)
        guard case .unauthorized = registry else {
            return XCTFail("ожидали unauthorized, получили \(registry)")
        }
        XCTAssertEqual(transport.requestCount("/token"), 1, "401 не повторяем")
    }

    /// Реестр, который пускает по Basic без токен-сервиса: закрытый реестр
    /// внутри сети.
    func testBasicOnlyRegistryUsesCredentialHeader() async throws {
        transport.routes["/v2/"] = RegistryResponse(
            status: 401,
            headers: ["WWW-Authenticate": #"Basic realm="private""#],
            body: Data()
        )
        serveHubManifest()
        let credentials = RegistryCredentialBook([
            RegistryCredentials(server: "registry-1.docker.io", login: "burmistery", token: "dckr_pat_secret"),
        ])
        _ = try await makeClient(credentials: credentials).pull(reference: hubReference, into: layout)

        let manifestRequest = try XCTUnwrap(transport.requests.first { $0.url.path == hubManifestPath })
        let expected = "Basic " + Data("burmistery:dckr_pat_secret".utf8).base64EncodedString()
        XCTAssertEqual(manifestRequest.headers["Authorization"], expected)
    }

    // MARK: - Повторяем только обрыв связи

    /// Обрыв при запросе манифеста — повтор с паузой; ответ реестра — нет.
    func testNetworkBreakIsRetriedAndSucceeds() async throws {
        serveHubChallenge()
        serveHubManifest()
        transport.getInterrupts[hubManifestPath] = 2

        _ = try await makeClient().pull(reference: hubReference, into: layout)
        XCTAssertEqual(transport.requestCount(hubManifestPath), 3, "две попытки сорвались, третья прошла")
    }

    /// Три попытки и всё: без восьми минут ожидания.
    func testRetryGivesUpAfterThreeAttempts() async throws {
        serveHubChallenge()
        serveHubManifest()
        transport.getInterrupts[hubManifestPath] = 99

        let error = await failure {
            _ = try await makeClient().pull(reference: hubReference, into: layout)
        }
        let registry = try XCTUnwrap(error as? RegistryError)
        guard case .transferInterrupted = registry else {
            return XCTFail("ожидали transferInterrupted, получили \(registry)")
        }
        XCTAssertEqual(transport.requestCount(hubManifestPath), 3, "жёсткий предел — три попытки")
    }

    /// Пауза растёт вдвое и упирается в предел числа попыток.
    func testRetryPolicyBacksOffExponentially() {
        let policy = RegistryRetryPolicy(attempts: 3, firstDelay: .milliseconds(500))
        XCTAssertEqual(policy.delay(forAttempt: 1), .zero)
        XCTAssertEqual(policy.delay(forAttempt: 2), .milliseconds(500))
        XCTAssertEqual(policy.delay(forAttempt: 3), .milliseconds(1000))
        XCTAssertEqual(policy.totalDelay, .milliseconds(1500))
    }

    // MARK: - Состояние до начала загрузки

    /// План: объём и число слоёв известны до первого байта.
    func testPlanReportsSizeBeforeDownload() async throws {
        serveHubChallenge()
        let layer = Data(repeating: 0xB2, count: 4096)
        serveHubManifest(layer: layer)

        let plan = try await makeClient().plan(reference: hubReference)

        XCTAssertEqual(plan.layerCount, 1)
        XCTAssertEqual(plan.totalBytes, Int64(layer.count) + Int64(ImageLayoutTests.configJSON(architecture: "arm64").count))
        XCTAssertEqual(plan.login, nil, "анонимно — так и говорим")
        XCTAssertEqual(plan.estimatedText(), .text("registry.plan.less.than.minute"))
        XCTAssertTrue(transport.downloads.isEmpty, "план ничего не качает")
    }

    /// Объём показывается и в прогрессе: снимок с известным размером приходит до
    /// скачивания слоёв.
    func testProgressCarriesSizeBeforeLayers() async throws {
        serveHubChallenge()
        let layer = Data(repeating: 0xC3, count: 4096)
        serveHubManifest(layer: layer)
        let box = SnapshotBox()

        _ = try await makeClient().pull(reference: hubReference, into: layout) { box.append($0) }

        let sized = box.snapshots.first { $0.totalBytes > 0 }
        let snapshot = try XCTUnwrap(sized, "размер должен появиться до скачивания")
        XCTAssertGreaterThanOrEqual(snapshot.totalBytes, Int64(layer.count))
        XCTAssertEqual(snapshot.layersKnown, 1)
    }

    /// Отказ в плане (429) — до скачивания: двух гигабайт не будет.
    func testPlanFailsFastOnRateLimit() async throws {
        transport.routes["/v2/"] = RegistryResponse(status: 429, headers: [:], body: Data())
        let error = await failure {
            _ = try await makeClient().plan(reference: hubReference)
        }
        let registry = try XCTUnwrap(error as? RegistryError)
        XCTAssertTrue(ru(registry.message).hasPrefix("Docker Hub: исчерпан лимит"))
        XCTAssertTrue(transport.downloads.isEmpty)
    }

    // MARK: - Токен не попадает в текст

    func testCredentialsNeverShowToken() {
        let credentials = RegistryCredentials(server: "docker.io", login: "burmistery", token: "dckr_pat_1f2e3d4c5b6a")
        XCTAssertFalse(credentials.masked.contains("1f2e3d4c5b6a"), credentials.masked)
        XCTAssertTrue(credentials.masked.contains("burmistery"))
        XCTAssertTrue(credentials.masked.contains("5b6a"), "последние знаки — чтобы отличить токены")
        XCTAssertEqual(RegistryCredentials.maskToken("short"), "••••")
        XCTAssertEqual(credentials.host, "registry-1.docker.io")
        XCTAssertEqual(RegistryCredentials(server: "https://ghcr.io/", login: "u", token: "t").host, "ghcr.io")
    }

    func testBearerTokensAreMaskedInLogText() {
        let text = "GET /v2/x → 401, Authorization: Bearer dckr_pat_secret\nnext line"
        let masked = RegistrySecrets.maskBearer(in: text)
        XCTAssertFalse(masked.contains("dckr_pat_secret"), masked)
        XCTAssertTrue(masked.contains("Bearer ••••"))
        XCTAssertTrue(masked.contains("next line"))

        let withSecret = RegistrySecrets.mask("body: {\"token\":\"hub-token\"}", secrets: ["hub-token"])
        XCTAssertFalse(withSecret.contains("hub-token"), withSecret)
    }

    /// Отказ реестра не выдаёт токен даже если он оказался в теле ответа.
    func testUnexpectedStatusMasksToken() {
        let error = RegistryError.unexpectedStatus(
            code: 500,
            message: "{\"detail\":\"Bearer dckr_pat_secret\"}"
        )
        XCTAssertFalse(ru(error.message).contains("dckr_pat_secret"), ru(error.message))
        XCTAssertFalse(error.description.contains("dckr_pat_secret"), error.description)
    }

    /// Оценку времени показываем только когда объём уже известен.
    func testEstimateAppearsOnlyWithKnownSize() {
        let started = Date()
        let unknown = ImageDownload(reference: "kasmweb/doom:1.16.0", startedAt: started)
        XCTAssertNil(DownloadStatus.estimate(unknown, at: started.addingTimeInterval(1)))

        let known = ImageDownload(
            reference: "kasmweb/doom:1.16.0",
            startedAt: started,
            progress: PullProgress(totalBytes: 1024 * 1024 * 1024, layersKnown: 3, phase: .starting)
        )
        let text = DownloadStatus.estimate(known, at: started.addingTimeInterval(1))
        XCTAssertEqual(
            text,
            LocalizedMessage("download.estimate.minutes", .number(4)),
            "1 ГиБ при 5 МБ/с"
        )
    }
}
