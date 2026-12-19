// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class ContainerRecipeTests: XCTestCase {
    func makeContainer() -> LocalContainer {
        LocalContainer(
            name: "web",
            imageReference: "nginx:alpine",
            command: ["nginx", "-g", "daemon off;"],
            arguments: [],
            environment: ["APP_ENV=prod", "DB_PASSWORD=supersecret", "API_TOKEN=tok-123", "PORT=8080"],
            mounts: [ContainerMount(volumeName: "html", containerPath: "/usr/share/nginx/html")],
            ports: [PortMapping(hostPort: 8080, containerPort: 80)],
            lanAccess: false,
            memoryLimitMB: 256,
            labels: ["tier": "web"],
            groupID: "frontend"
        )
    }

    func testRecipeRoundTripHidesSecretsAndKeepsParameters() throws {
        let container = makeContainer()
        let recipe = ContainerRecipe(container: container)
        XCTAssertEqual(recipe.group, "frontend")
        for format in [RecipeFormat.standard, .compact] {
            let text = try recipe.encode(to: format)
            XCTAssertFalse(text.contains("supersecret"), "секрет в тексте (\(format))")
            XCTAssertFalse(text.contains("tok-123"), "токен в тексте (\(format))")
            if format == .compact {
                XCTAssertTrue(text.hasPrefix("stead1:"))
                XCTAssertFalse(text.contains("="), "base64url без выравнивания")
            }
            let parsed = try ContainerRecipe.parse(from: text)
            XCTAssertEqual(parsed.version, ContainerRecipe.currentVersion)
            XCTAssertEqual(parsed.group, "frontend")
            XCTAssertEqual(parsed.containers.count, 1)
            let item = parsed.containers[0]
            XCTAssertEqual(item.name, "web")
            XCTAssertEqual(item.image, "nginx:alpine")
            XCTAssertEqual(item.command, ["nginx", "-g", "daemon off;"])
            XCTAssertEqual(item.environment, ["APP_ENV=prod", "PORT=8080"])
            XCTAssertEqual(item.ports, [PortMapping(hostPort: 8080, containerPort: 80)])
            XCTAssertEqual(item.mounts, container.mounts)
            XCTAssertFalse(item.lanAccess)
            XCTAssertEqual(item.memoryLimitMB, 256)
            XCTAssertEqual(item.labels, ["tier": "web"])
            XCTAssertFalse(text.contains("autoStart"))
            XCTAssertFalse(text.contains("автоз"))
        }
    }

    func testRecipeWithoutV1FieldsRejectedAndDefaultLanAccessOff() {
        // Формат рецепта v1 строгий: без обязательных полей (включая
        // lanAccess) рецепт не принимается, миграции нет.
        let incomplete = #"{"version":1,"containers":[{"name":"a","image":"b"}]}"#
        XCTAssertThrowsError(try ContainerRecipe.parse(from: incomplete))
        // Новый рецепт по умолчанию не открывает доступ из локальной сети.
        XCTAssertFalse(RecipeContainer(name: "a", image: "b").lanAccess)
    }

    func testRecipeImportCreatesPendingContainers() throws {
        let recipe = ContainerRecipe(container: makeContainer(), includeSecrets: true)
        let data = try JSONEncoder().encode(recipe)
        let parsed = try ContainerRecipe.parse(data: data)
        let imported = parsed.makeLocalContainers()
        XCTAssertEqual(imported.group?.name, "frontend")
        let container = try XCTUnwrap(imported.containers.first)
        XCTAssertEqual(container.state, .pending)
        XCTAssertNil(container.dockerID)
        XCTAssertEqual(container.groupID, "frontend")
        XCTAssertEqual(container.environment.count, 4)
        XCTAssertTrue(container.environment.contains("DB_PASSWORD=supersecret"))
        XCTAssertNotEqual(container.id, makeContainer().id)
    }

    func testGroupRecipe() throws {
        var second = makeContainer()
        second.name = "api"
        second.imageReference = "local/api:v1"
        let group = LocalGroup(name: "frontend")
        let recipe = ContainerRecipe(group: group, containers: [makeContainer(), second])
        let text = try recipe.encodeCompact()
        let parsed = try ContainerRecipe.parse(from: text)
        XCTAssertEqual(parsed.group, "frontend")
        XCTAssertEqual(parsed.containers.map(\.name), ["web", "api"])
        XCTAssertEqual(parsed.containers.map(\.image), ["nginx:alpine", "local/api:v1"])
    }

    func testRecipeParseErrors() throws {
        XCTAssertThrowsError(try ContainerRecipe.parse(from: "   ")) { error in
            XCTAssertEqual(error as? RecipeParseError, .empty)
        }
        XCTAssertThrowsError(try ContainerRecipe.parse(from: "stead9:abcd")) { error in
            XCTAssertEqual(error as? RecipeParseError, .invalidPrefix)
        }
        XCTAssertThrowsError(try ContainerRecipe.parse(from: "stead1:%%%")) { error in
            XCTAssertEqual(error as? RecipeParseError, .invalidBase64)
        }
        XCTAssertThrowsError(try ContainerRecipe.parse(from: "{\"version\":1}")) { error in
            guard case .invalidJSON = error as? RecipeParseError else {
                return XCTFail("ожидалась invalidJSON: \(error)")
            }
        }
        let base = try ContainerRecipe(container: makeContainer()).encode(to: .standard)
        var futureJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(base.utf8)) as? [String: Any])
        futureJSON["version"] = 99
        let future = String(decoding: try JSONSerialization.data(withJSONObject: futureJSON), as: UTF8.self)
        XCTAssertThrowsError(try ContainerRecipe.parse(from: future)) { error in
            XCTAssertEqual(error as? RecipeParseError, .unsupportedVersion(99))
        }
        var badPortJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(base.utf8)) as? [String: Any])
        var containers = try XCTUnwrap(badPortJSON["containers"] as? [[String: Any]])
        containers[0]["ports"] = [["containerPort": 70000, "protocol": "tcp"]]
        badPortJSON["containers"] = containers
        let invalidPort = String(decoding: try JSONSerialization.data(withJSONObject: badPortJSON), as: UTF8.self)
        XCTAssertThrowsError(try ContainerRecipe.parse(from: invalidPort)) { error in
            guard case .invalidField(let field, _) = error as? RecipeParseError, field.contains("ports") else {
                return XCTFail("ожидалась ошибка порта: \(error)")
            }
        }
    }

    func testSecretKeyDetection() {
        for key in ["DB_PASSWORD", "GITHUB_TOKEN", "API_KEY", "STRIPE_KEY", "AWS_SECRET_ACCESS_KEY", "AUTH_HEADER"] {
            XCTAssertTrue(ContainerRecipe.isSecretEnvironmentKey(key), key)
        }
        for key in ["APP_ENV", "PORT", "HOSTNAME", "PATH", "LANG"] {
            XCTAssertFalse(ContainerRecipe.isSecretEnvironmentKey(key), key)
        }
    }
}

final class DiagnosticsTests: XCTestCase {
    func testZipArchiveIsValidAndExcludesTokens() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stead-diag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp.appendingPathComponent("logs"), withIntermediateDirectories: true)
        let sessionURL = temp.appendingPathComponent("logs/session-20261218-100000.log")
        try Data("строка журнала\n".utf8).write(to: sessionURL)
        var bundle = DiagnosticsBundle.collect(
            engineLog: "журнал движка\n",
            qemuLog: nil,
            consoleLog: nil,
            sessionsDirectory: temp.appendingPathComponent("logs"),
            statusText: "ready",
            info: ["version": "1.0", "device": "iPhone17,1"],
            registryAccounts: [
                RegistryAccount(host: "registry-1.docker.io", login: "user", maskedToken: "••••1f2e", isDockerHub: true, allowInsecure: false)
            ]
        )
        bundle.add(path: "broken/../evil.txt", data: Data("x".utf8))
        let data = try bundle.zipData()
        // Локальный заголовок и EOCD на месте, файл открывается парсером zip.
        XCTAssertEqual(Array(data.prefix(4)), [0x50, 0x4b, 0x03, 0x04])
        let files = try ZipTestReader.read(data)
        XCTAssertEqual(Set(files.keys), ["engine.log", "status.txt", "info.json", "sessions/session-20261218-100000.log", "registries.json"])
        XCTAssertEqual(files["engine.log"], Data("журнал движка\n".utf8))
        XCTAssertEqual(files["status.txt"], Data("ready".utf8))
        let info = try XCTUnwrap(files["info.json"])
        XCTAssertTrue(String(decoding: info, as: UTF8.self).contains("iPhone17,1"))
        let registries = String(decoding: try XCTUnwrap(files["registries.json"]), as: UTF8.self)
        XCTAssertTrue(registries.contains("••••1f2e"))
        XCTAssertTrue(registries.contains("registry-1.docker.io"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("secret-token-value"))
        let out = temp.appendingPathComponent("diag.zip")
        try bundle.writeZip(to: out)
        XCTAssertEqual(try Data(contentsOf: out), data)
    }

    func testSanitizePath() {
        XCTAssertEqual(DiagnosticsBundle.sanitizePath("/engine.log"), "engine.log")
        XCTAssertEqual(DiagnosticsBundle.sanitizePath("./sessions/a.log"), "sessions/a.log")
        XCTAssertNil(DiagnosticsBundle.sanitizePath("../secret"))
        XCTAssertNil(DiagnosticsBundle.sanitizePath(""))
    }
}

enum ZipTestReader {
    static func read(_ data: Data) throws -> [String: Data] {
        let bytes = [UInt8](data)
        // Читаем локальные заголовки подряд до central directory.
        var offset = 0
        var result: [String: Data] = [:]
        while offset + 30 <= bytes.count {
            let signature = u32(bytes, offset)
            if signature != 0x04034b50 { break }
            let compressed = Int(u32(bytes, offset + 18))
            let nameLength = Int(u16(bytes, offset + 26))
            let extraLength = Int(u16(bytes, offset + 28))
            let name = String(decoding: bytes[(offset + 30)..<(offset + 30 + nameLength)], as: UTF8.self)
            let start = offset + 30 + nameLength + extraLength
            result[name] = Data(bytes[start..<(start + compressed)])
            offset = start + compressed
        }
        return result
    }

    static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
    }
}

final class ResourcePlannerTests: XCTestCase {
    func testPlanMemoryStepsAndLimits() {
        let plan = ResourcePlanner.plan(
            availableMemoryBytes: 3_000 << 20,
            totalMemoryBytes: 8 << 30,
            processorCount: 6,
            maxMemoryMB: 2048,
            swapMB: 4096,
            tbSizeMB: 256
        )
        // 3000 - (512 + 256) = 2232 → шаг 512 → 2048 (не выше конфигурации)
        XCTAssertEqual(plan.memoryMB, 2048)
        XCTAssertEqual(plan.cpus, 6)
        XCTAssertEqual(plan.swapMB, 4096)

        let low = ResourcePlanner.plan(
            availableMemoryBytes: 900 << 20,
            totalMemoryBytes: 2 << 30,
            processorCount: 1,
            maxMemoryMB: 1536,
            swapMB: 4096,
            tbSizeMB: 256
        )
        XCTAssertEqual(low.memoryMB, 1024, "минимум 1024 МБ")
        XCTAssertEqual(low.cpus, 2, "минимум 2 vCPU")

        let stepped = ResourcePlanner.plan(
            availableMemoryBytes: 2900 << 20,
            totalMemoryBytes: 8 << 30,
            processorCount: 16,
            maxMemoryMB: 4096,
            swapMB: 16384,
            tbSizeMB: 256
        )
        // 2900 - 768 = 2132 → 2048; vCPU не больше 8; swap не больше 8192
        XCTAssertEqual(stepped.memoryMB, 2048)
        XCTAssertEqual(stepped.cpus, 8)
        XCTAssertEqual(stepped.swapMB, 8192)
        XCTAssertEqual(stepped.memoryMB % ResourcePlanner.memoryStepMB, 0)
    }
}

final class StateDiskResizeTests: XCTestCase {
    func testResizeExtendsSparseAndRejectsShrink() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stead-disk-\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("hello".utf8).write(to: url)
        let extended = try StateDisk.resize(url, toBytes: 1_000_000)
        XCTAssertEqual(extended, 1_000_000)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.size] as? NSNumber)?.uint64Value, 1_000_000)
        XCTAssertEqual(try Data(contentsOf: url).prefix(5), Data("hello".utf8))
        XCTAssertThrowsError(try StateDisk.resize(url, toBytes: 10))
        XCTAssertThrowsError(try StateDisk.resize(url, toGB: 0))
        let same = try StateDisk.resize(url, toBytes: 1_000_000)
        XCTAssertEqual(same, 1_000_000)
        let bytes = try StateDisk.resize(url, toGB: 1)
        XCTAssertEqual(bytes, 1024 * 1024 * 1024)
        // Разреженность: физический размер остаётся маленьким (файл не заполнен).
        let physical = (try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
        XCTAssertLessThan(Int64(physical), 32 * 1024 * 1024)
    }
}

final class DockerHubCatalogTests: XCTestCase {
    final class FakeHTTP: CatalogHTTPClient, @unchecked Sendable {
        var calls: [String] = []
        var fail = false
        var responder: ((String) -> Data?)?
        let payload: Data
        init(payload: Data = Data()) { self.payload = payload }
        func get(_ url: String) async throws -> Data {
            calls.append(url)
            if fail { throw CatalogError.network("нет сети") }
            if let responder, let data = responder(url) { return data }
            return payload
        }
    }

    private func makeCategoryDataFixture(
        page: Int? = nil,
        pageSize: Int? = nil,
        total: Int? = nil
    ) -> Data {
        var items: [Any] = [""]
        func add(_ value: Any) -> Int {
            items.append(value)
            return items.count - 1
        }
        func object(_ pairs: [(String, Int)]) -> Int {
            var raw: [String: Any] = [:]
            for (key, valueIndex) in pairs {
                let keyIndex = add(key)
                raw["_\(keyIndex)"] = valueIndex
            }
            return add(raw)
        }
        let publisher = object([("name", add("library"))])
        let nginx = object([
            ("id", add("library/nginx")),
            ("name", add("nginx")),
            ("slug", add("nginx")),
            ("publisher", publisher),
            ("short_description", add("Official build of Nginx.")),
            ("pull_count", add("1B+")),
            ("star_count", add(21448)),
            ("badge", add("official")),
        ])
        let ombi = object([
            ("id", add("linuxserver/ombi")),
            ("name", add("ombi")),
            ("slug", add("ombi")),
            ("publisher", object([("name", add("linuxserver"))])),
            ("short_description", add("Ombi media request manager")),
            ("pull_count", add("500K")),
            ("star_count", add(120)),
        ])
        // Docker Sandboxes и compose — не обычные образы, в каталог не попадают.
        let sandbox = object([
            ("id", add("sbx/foo")),
            ("name", add("foo")),
            ("slug", add("foo")),
            ("publisher", object([("name", add("sbx"))])),
            ("short_description", add("Docker Sandbox")),
            ("pull_count", add("12")),
            ("star_count", add(0)),
        ])
        let compose = object([
            ("id", add("docker/compose")),
            ("name", add("compose")),
            ("slug", add("compose")),
            ("publisher", object([("name", add("docker"))])),
            ("short_description", add("Docker Compose")),
            ("pull_count", add("100")),
            ("star_count", add(0)),
        ])
        let results = add([nginx, ombi, sandbox, compose] as [Any])
        var searchPairs: [(String, Int)] = [("results", results)]
        if let total {
            searchPairs.append(("total", add(total)))
        }
        let searchResults = object(searchPairs)
        var dataPairs: [(String, Int)] = [("searchResults", searchResults)]
        if let page, let pageSize {
            let paging = object([
                ("page", add(page)),
                ("pageSize", add(pageSize)),
            ])
            dataPairs.append(("paging", paging))
        }
        let data = object(dataPairs)
        let route = object([("data", data)])
        let routeKey = add("routes/_layout.categories.$category")
        items[0] = ["_\(routeKey)": route]
        return try! JSONSerialization.data(withJSONObject: items)
    }

    func testParseSearchResponse() throws {
        let json = """
        {"count":5,"results":[
          {"repo_name":"nginx","short_description":"Official build of Nginx","pull_count":1000,"star_count":50,"is_official":true,"is_automated":false},
          {"repo_name":"sbx/foo","short_description":"Docker Sandbox","pull_count":9999999,"star_count":5,"is_official":false},
          {"repo_name":"compose","short_description":"Compose","pull_count":9000000,"star_count":1,"is_official":false},
          {"repo_name":"bitnami/redis","short_description":"Redis","pull_count":500,"star_count":10,"is_official":false,"is_automated":true},
          {"repo_name":"sandbox","short_description":"Sandbox type","pull_count":9000000,"star_count":1,"is_official":false}
        ]}
        """
        let repos = try DockerHubCatalog.parseSearchResponse(Data(json.utf8))
        XCTAssertEqual(repos.count, 2)
        XCTAssertEqual(repos.map(\.reference), ["nginx", "bitnami/redis"])
        XCTAssertTrue(repos[0].isOfficial)
        XCTAssertEqual(repos[0].pullCount, 1000)
        XCTAssertEqual(repos[1].namespace, "bitnami")
        XCTAssertEqual(repos[1].pullCount, 500)
        XCTAssertEqual(repos[1].reference, "bitnami/redis")
        XCTAssertTrue(DockerHubCatalog.isExcludedRepository(namespace: "sbx", name: "foo"))
        XCTAssertTrue(DockerHubCatalog.isExcludedRepository(namespace: "", name: "compose"))
        XCTAssertFalse(DockerHubCatalog.isExcludedRepository(namespace: "library", name: "nginx"))
    }

    func testParseCategoriesResponsePreservesOrderAndFiltersNonImages() throws {
        let json = """
        [{"name":"Web servers","slug":"web-servers"},
         {"name":"SBX","slug":"sbx"},
         {"name":"Databases & storage","slug":"databases-and-storage"},
         {"name":"Compose","slug":"compose"},
         {"name":"Networking","slug":"networking"},
         {"name":"Sandboxes","slug":"sandboxes"}]
        """
        let categories = try DockerHubCatalog.parseCategoriesResponse(Data(json.utf8))
        XCTAssertEqual(
            categories.map(\.id),
            ["web-servers", "databases-and-storage", "networking"]
        )
        XCTAssertEqual(
            categories.map(\.title),
            ["Web servers", "Databases & storage", "Networking"]
        )
        XCTAssertEqual(categories[2].query, "Networking")
        XCTAssertTrue(DockerHubCatalog.isExcludedCategory(slug: "sbx", title: "SBX"))
        XCTAssertTrue(DockerHubCatalog.isExcludedCategory(slug: "docker-compose", title: "Docker Compose"))
        XCTAssertFalse(DockerHubCatalog.isExcludedCategory(slug: "databases-and-storage", title: "Databases & storage"))
        XCTAssertThrowsError(try DockerHubCatalog.parseCategoriesResponse(Data("{}".utf8)))
        XCTAssertThrowsError(try DockerHubCatalog.parseCategoriesResponse(Data("[]".utf8)))
    }

    func testParseCategoryDataTurboStream() throws {
        let fixture = makeCategoryDataFixture()
        let repos = try DockerHubCatalog.parseCategoryRepositoriesResponse(slug: "web-servers", data: fixture)
        XCTAssertEqual(repos.map(\.reference), ["nginx", "linuxserver/ombi"])
        XCTAssertTrue(repos[0].isOfficial)
        XCTAssertEqual(repos[0].namespace, "library")
        XCTAssertEqual(repos[0].pullCount, 1_000_000_000)
        XCTAssertEqual(repos[0].starCount, 21448)
        XCTAssertEqual(repos[0].shortDescription, "Official build of Nginx.")
        XCTAssertFalse(repos[1].isOfficial)
        XCTAssertEqual(repos[1].pullCount, 500_000)
        XCTAssertThrowsError(try DockerHubCatalog.parseCategoryRepositoriesResponse(
            slug: "web-servers",
            data: Data("{}".utf8)
        ))
    }

    func testCategoryPageURLAndPagingParser() throws {
        XCTAssertEqual(
            DockerHubCatalog.categoryDataURL(slug: "web-servers"),
            "https://hub.docker.com/categories/web-servers.data"
        )
        XCTAssertEqual(
            DockerHubCatalog.categoryDataURL(slug: "web-servers", page: 1),
            "https://hub.docker.com/categories/web-servers.data"
        )
        XCTAssertEqual(
            DockerHubCatalog.categoryDataURL(slug: "web-servers", page: 2),
            "https://hub.docker.com/categories/web-servers.data?page=2"
        )
        XCTAssertTrue(
            DockerHubCatalog.searchURL(query: "nginx", page: 2).contains("page=2")
        )

        let page2 = try DockerHubCatalog.parseCategoryRepositoriesPage(
            slug: "web-servers",
            data: makeCategoryDataFixture(page: 2, pageSize: 30, total: 22582),
            page: 2
        )
        XCTAssertEqual(page2.page, 2)
        XCTAssertEqual(page2.pageSize, 30)
        XCTAssertEqual(page2.total, 22582)
        XCTAssertEqual(page2.rawCount, 4)
        XCTAssertEqual(page2.repositories.map(\.reference), ["nginx", "linuxserver/ombi"])
        XCTAssertTrue(page2.hasMore)

        let lastPage = try DockerHubCatalog.parseCategoryRepositoriesPage(
            slug: "web-servers",
            data: makeCategoryDataFixture(page: 2, pageSize: 30, total: 60),
            page: 2
        )
        XCTAssertEqual(lastPage.page, 2)
        XCTAssertEqual(lastPage.total, 60)
        XCTAssertFalse(lastPage.hasMore, "2 * 30 < 60 — следующей страницы нет")
    }

    func testSearchPageParserCountNextAndHasMore() throws {
        let json = """
        {"count":120,"next":"https://hub.docker.com/v2/search/repositories/?query=nginx&page=2","page_size":50,"results":[
          {"repo_name":"nginx","short_description":"Official build of Nginx","pull_count":1000,"star_count":50,"is_official":true},
          {"repo_name":"acme/app","short_description":"Custom","pull_count":5,"star_count":1,"is_official":false}
        ]}
        """
        let page = try DockerHubCatalog.parseSearchPage(Data(json.utf8), page: 1)
        XCTAssertEqual(page.page, 1)
        XCTAssertEqual(page.pageSize, 50)
        XCTAssertEqual(page.total, 120)
        XCTAssertEqual(page.repositories.map(\.reference), ["nginx", "acme/app"])
        XCTAssertEqual(page.next, "https://hub.docker.com/v2/search/repositories/?query=nginx&page=2")
        XCTAssertTrue(page.hasMore)

        let lastJSON = """
        {"count":120,"next":null,"page_size":50,"results":[
          {"repo_name":"nginx","short_description":"Nginx","pull_count":1000,"star_count":50,"is_official":true}
        ]}
        """
        let last = try DockerHubCatalog.parseSearchPage(Data(lastJSON.utf8), page: 3)
        XCTAssertEqual(last.total, 120)
        XCTAssertNil(last.next)
        XCTAssertFalse(last.hasMore, "3 * 50 >= 120 и next отсутствует — страниц больше нет")

        let countOnly = try DockerHubCatalog.parseSearchPage(Data(lastJSON.utf8), page: 1)
        XCTAssertTrue(countOnly.hasMore, "без next, но 1 * 50 < 120 — есть ещё")
    }

    func testCatalogPagingMergeAppendsOnlyNewReferences() {
        let nginx = CatalogRepository(name: "nginx", namespace: "library", isOfficial: true)
        let ombi = CatalogRepository(name: "ombi", namespace: "linuxserver")
        let redis = CatalogRepository(name: "redis", namespace: "library", isOfficial: true)
        let merged = CatalogPaging.merge(
            existing: [nginx, ombi],
            incoming: [ombi, redis, nginx]
        )
        XCTAssertEqual(merged.map(\.reference), ["nginx", "linuxserver/ombi", "redis"])
        XCTAssertEqual(merged.map(\.reference), [nginx.reference, ombi.reference, redis.reference])
    }

    func testParsePullCountAndRepositoryPath() {
        XCTAssertEqual(DockerHubCatalog.parsePullCount("1.2B+"), 1_200_000_000)
        XCTAssertEqual(DockerHubCatalog.parsePullCount("500K"), 500_000)
        XCTAssertEqual(DockerHubCatalog.parsePullCount("1234"), 1234)
        XCTAssertEqual(DockerHubCatalog.parsePullCount(NSNumber(value: 42)), 42)
        XCTAssertEqual(DockerHubCatalog.parsePullCount("—"), 0)

        XCTAssertEqual(DockerHubCatalog.repositoryPath(for: "nginx")?.owner, "library")
        XCTAssertEqual(DockerHubCatalog.repositoryPath(for: "nginx")?.name, "nginx")
        XCTAssertEqual(DockerHubCatalog.repositoryPath(for: "nginx:1.27")?.name, "nginx")
        XCTAssertEqual(DockerHubCatalog.repositoryPath(for: "nginx@sha256:abc")?.name, "nginx")
        XCTAssertEqual(DockerHubCatalog.repositoryPath(for: "docker.io/library/nginx:1.27")?.owner, "library")
        XCTAssertEqual(DockerHubCatalog.repositoryPath(for: "bitnami/redis:7")?.owner, "bitnami")
        XCTAssertEqual(DockerHubCatalog.repositoryPath(for: "bitnami/redis")?.name, "redis")
        XCTAssertNil(DockerHubCatalog.repositoryPath(for: "ghcr.io/team/app"))
        XCTAssertNil(DockerHubCatalog.repositoryPath(for: "registry.example.com/team/app"))
        XCTAssertNil(DockerHubCatalog.repositoryPath(for: "localhost:5000/app"))
        XCTAssertNil(DockerHubCatalog.repositoryPath(for: ""))
    }

    func testCategoriesTTLAndOfflineFallback() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stead-catalog-cats-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let payload = Data("""
        [{"name":"Web servers","slug":"web-servers"},{"name":"Networking","slug":"networking"}]
        """.utf8)
        let http = FakeHTTP(payload: payload)
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)

        let fresh = await client.loadCategories()
        XCTAssertFalse(fresh.offline)
        XCTAssertEqual(fresh.categories.map(\.id), ["web-servers", "networking"])
        XCTAssertEqual(http.calls, [DockerHubCatalog.categoriesURL])

        let cached = await client.loadCategories()
        XCTAssertTrue(cached.fromCache)
        XCTAssertEqual(http.calls.count, 1)
        XCTAssertEqual(cached.categories.map(\.id), ["web-servers", "networking"])

        http.fail = true
        let offline = await client.loadCategories(refresh: true)
        XCTAssertTrue(offline.offline)
        XCTAssertTrue(offline.fromCache)
        XCTAssertEqual(offline.categories.map(\.id), ["web-servers", "networking"])
        XCTAssertNotNil(offline.error)
    }

    func testOfflineCategoryLoadUsesCacheOnly() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stead-catalog-cat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let cacheURL = DockerHubCatalog.cacheFileURL(root: temp)
        let http = FakeHTTP(payload: makeCategoryDataFixture())
        let client = DockerHubCatalogClient(cacheURL: cacheURL, http: http, ttl: 24 * 60 * 60)
        let category = CatalogCategory(id: "web-servers", title: "Web servers", query: "Web servers")

        let fresh = await client.load(category: category)
        XCTAssertFalse(fresh.offline)
        XCTAssertEqual(fresh.repositories.map(\.reference), ["nginx", "linuxserver/ombi"])
        XCTAssertEqual(http.calls, [DockerHubCatalog.categoryDataURL(slug: "web-servers")])
        let cacheOnDisk = await client.readCache()
        XCTAssertNotNil(cacheOnDisk)

        let cached = await client.load(category: category)
        XCTAssertTrue(cached.fromCache)
        XCTAssertEqual(http.calls.count, 1)

        http.fail = true
        let offline = await client.load(category: category, refresh: true)
        XCTAssertTrue(offline.offline)
        XCTAssertTrue(offline.fromCache)
        XCTAssertEqual(offline.repositories.map(\.reference), ["nginx", "linuxserver/ombi"])
        XCTAssertNotNil(offline.error)
        XCTAssertEqual(offline.categoryID, "web-servers")
    }

    func testCategorySecondPageURLAndNoCacheWrite() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stead-catalog-cat-p2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let cacheURL = DockerHubCatalog.cacheFileURL(root: temp)
        let fixture = makeCategoryDataFixture(page: 2, pageSize: 30, total: 22582)
        let http = FakeHTTP(payload: fixture)
        let client = DockerHubCatalogClient(cacheURL: cacheURL, http: http, ttl: 24 * 60 * 60)
        let category = CatalogCategory(id: "web-servers", title: "Web servers", query: "Web servers")

        let result = await client.load(category: category, page: 2)
        XCTAssertEqual(http.calls, ["https://hub.docker.com/categories/web-servers.data?page=2"])
        XCTAssertFalse(result.offline)
        XCTAssertFalse(result.fromCache)
        XCTAssertEqual(result.page, 2)
        XCTAssertEqual(result.total, 22582)
        XCTAssertEqual(result.repositories.map(\.reference), ["nginx", "linuxserver/ombi"])
        XCTAssertTrue(result.hasMore)
        let cache = await client.readCache()
        XCTAssertNil(cache, "вторая страница не перезаписывает кэш первой")

        http.fail = true
        let failed = await client.load(category: category, page: 3)
        XCTAssertTrue(failed.offline)
        XCTAssertNotNil(failed.error)
        XCTAssertTrue(failed.repositories.isEmpty)
        XCTAssertFalse(failed.hasMore)
    }

    func testFreshCacheReportsHasMore() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stead-catalog-cat-cache-more-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let http = FakeHTTP(payload: makeCategoryDataFixture())
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)
        let category = CatalogCategory(id: "web-servers", title: "Web servers", query: "Web servers")
        let live = await client.load(category: category)
        XCTAssertFalse(live.hasMore, "старый ответ без paging — дополнительных страниц не обещаем")
        let cached = await client.load(category: category)
        XCTAssertTrue(cached.fromCache)
        XCTAssertTrue(cached.hasMore, "свежий кэш первой страницы разрешает догрузку из сети")
        XCTAssertEqual(cached.page, 1)
    }

    func testSearchSecondPageURLAndFirstPageCache() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stead-catalog-search-p2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let firstPayload = Data("""
        {"count":120,"next":"https://hub.docker.com/v2/search/repositories/?query=nginx&page=2","page_size":50,"results":[
          {"repo_name":"nginx","short_description":"Nginx","pull_count":1000,"star_count":50,"is_official":true}
        ]}
        """.utf8)
        let secondPayload = Data("""
        {"count":120,"next":"https://hub.docker.com/v2/search/repositories/?query=nginx&page=3","page_size":50,"results":[
          {"repo_name":"acme/nginx","short_description":"Custom Nginx","pull_count":5,"star_count":1,"is_official":false}
        ]}
        """.utf8)
        let http = FakeHTTP(payload: firstPayload)
        http.responder = { url in
            url.contains("page=2") ? secondPayload : firstPayload
        }
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)

        let first = await client.search(query: "nginx")
        XCTAssertEqual(http.calls[0], DockerHubCatalog.searchURL(query: "nginx"))
        XCTAssertTrue(first.hasMore)
        XCTAssertEqual(first.total, 120)
        XCTAssertEqual(first.page, 1)

        let second = await client.search(query: "nginx", page: 2)
        XCTAssertTrue(http.calls[1].contains("page=2"), http.calls[1])
        XCTAssertEqual(second.page, 2)
        XCTAssertTrue(second.hasMore)
        XCTAssertEqual(second.repositories.map(\.reference), ["acme/nginx"])

        let cache = await client.readCache()
        XCTAssertEqual(cache?.searches["nginx"]?.map(\.reference), ["nginx"], "кэш хранит первую страницу")
        let cached = await client.search(query: "nginx")
        XCTAssertTrue(cached.fromCache)
        XCTAssertTrue(cached.hasMore)
        XCTAssertEqual(cached.repositories.map(\.reference), ["nginx"])
    }

    func testSearchClientCacheStaleAndOffline() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stead-catalog-search-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let payload = Data("""
        {"count":2,"results":[
          {"repo_name":"nginx","short_description":"Nginx","pull_count":1000,"star_count":50,"is_official":true},
          {"repo_name":"acme/app","short_description":"Custom","pull_count":5,"star_count":1,"is_official":false}
        ]}
        """.utf8)
        let http = FakeHTTP(payload: payload)
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)
        http.responder = { url in
            XCTAssertTrue(url.contains("page_size=50"), url)
            XCTAssertTrue(url.contains("query=ghcr.io%2Fteam%2Fapp"), url)
            return payload
        }

        let first = await client.search(query: "ghcr.io/team/app")
        XCTAssertFalse(first.offline)
        XCTAssertEqual(first.repositories.map(\.reference), ["nginx", "acme/app"])
        XCTAssertEqual(http.calls.count, 1)

        let second = await client.search(query: "  ghcr.io/team/app ")
        XCTAssertTrue(second.fromCache)
        XCTAssertEqual(http.calls.count, 1)
        XCTAssertEqual(second.repositories.map(\.reference), ["nginx", "acme/app"])

        http.fail = true
        let offline = await client.search(query: "ghcr.io/team/app", refresh: true)
        XCTAssertTrue(offline.offline)
        XCTAssertTrue(offline.fromCache)
        XCTAssertEqual(offline.repositories.map(\.reference), ["nginx", "acme/app"])
        XCTAssertNotNil(offline.error)
    }

    func testSearchEmptyQueryDoesNotHitNetwork() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stead-catalog-empty-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let http = FakeHTTP()
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)
        let result = await client.search(query: "   ")
        XCTAssertTrue(result.repositories.isEmpty)
        XCTAssertTrue(http.calls.isEmpty)
    }

    func testImageInfoOfficialPathCacheAndOffline() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stead-catalog-info-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let json = """
        {"name":"nginx","namespace":"library","description":"Official build of Nginx.",
         "full_description":"# Nginx\\nEXPOSE 80\\nENV NGINX_VERSION=1.27",
         "pull_count":13743569149,"star_count":21451,
         "last_updated":"2026-12-14T19:52:22.854967Z","is_automated":false}
        """
        let http = FakeHTTP(payload: Data(json.utf8))
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)

        let fresh = await client.imageInfo(reference: "nginx:latest")
        XCTAssertEqual(http.calls, ["https://hub.docker.com/v2/repositories/library/nginx/"])
        let info = try XCTUnwrap(fresh.info)
        XCTAssertFalse(fresh.offline)
        XCTAssertTrue(info.fullDescription.contains("EXPOSE 80"))
        XCTAssertEqual(info.description, "Official build of Nginx.")
        XCTAssertEqual(info.pullCount, 13_743_569_149)
        XCTAssertEqual(info.starCount, 21_451)
        XCTAssertNotNil(info.lastUpdated)
        XCTAssertTrue(info.isOfficial)
        XCTAssertFalse(info.isAutomated)

        let cached = await client.imageInfo(reference: "nginx:latest")
        XCTAssertTrue(cached.fromCache)
        XCTAssertEqual(http.calls.count, 1)

        http.fail = true
        let offline = await client.imageInfo(reference: "nginx:latest", refresh: true)
        XCTAssertTrue(offline.offline)
        XCTAssertTrue(offline.fromCache)
        XCTAssertEqual(offline.info?.fullDescription, info.fullDescription)
        XCTAssertNotNil(offline.error)
    }

    func testImageInfoRejectsNonDockerHubReference() async {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stead-catalog-info-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let http = FakeHTTP(payload: Data("{}".utf8))
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)
        let result = await client.imageInfo(reference: "ghcr.io/team/app")
        XCTAssertNil(result.info)
        XCTAssertNotNil(result.error)
        XCTAssertTrue(http.calls.isEmpty)
    }

    func testVersionedCacheIgnoresOldAlphabeticalCategories() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stead-catalog-old-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let oldURL = temp.appendingPathComponent("catalog-cache.json")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let oldCache = CatalogCache(
            updatedAt: Date(),
            categories: [
                CatalogCategory(id: "ai-ml", title: "AI/ML", query: "AI/ML"),
                CatalogCategory(id: "web-servers", title: "Web servers", query: "Web servers"),
            ],
            categoriesUpdatedAt: Date()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(oldCache).write(to: oldURL)

        let cacheURL = DockerHubCatalog.cacheFileURL(root: temp)
        XCTAssertEqual(cacheURL.lastPathComponent, "catalog-cache-v2.json")
        let payload = Data("""
        [{"name":"Web servers","slug":"web-servers"},{"name":"AI/ML","slug":"ai-ml"}]
        """.utf8)
        let http = FakeHTTP(payload: payload)
        let client = DockerHubCatalogClient(cacheURL: cacheURL, http: http)
        let oldRead = await client.readCache()
        XCTAssertNil(oldRead, "старый catalog-cache.json не должен читаться новым клиентом")

        let fresh = await client.loadCategories()
        XCTAssertFalse(fresh.fromCache)
        XCTAssertFalse(fresh.offline)
        XCTAssertEqual(fresh.categories.map(\.id), ["web-servers", "ai-ml"])
        XCTAssertEqual(http.calls, [DockerHubCatalog.categoriesURL])

        let saved = await client.readCache()
        XCTAssertEqual(saved?.categories.map(\.id), ["web-servers", "ai-ml"])
    }
}

final class GroupCatalogMergeTests: XCTestCase {
    func testCreateNetworkFailureKeepsLocalGroup() async {
        let local = LocalGroup(name: "Медиа", createdAt: Date(timeIntervalSince1970: 100), lanAccess: true)
        let result = await GroupCatalogMerge.reconcile(
            local: [local],
            networks: [],
            displayNameForNetwork: { $0 == "stead-abc" ? "Медиа" : nil },
            existingNetworkNameForGroup: { $0 == "Медиа" ? "stead-abc" : nil },
            networkNameForGroup: { $0 == "Медиа" ? "stead-abc" : $0 },
            createNetwork: { _ in "сеть недоступна" }
        )
        XCTAssertEqual(result.groups, [local], "локальная группа не должна пропадать из-за ошибки createNetwork")
        XCTAssertEqual(result.creationFailures.map(\.display), ["Медиа"])
        XCTAssertEqual(result.creationFailures.map(\.network), ["stead-abc"])
        XCTAssertEqual(result.creationFailures.map(\.message), ["сеть недоступна"])
        XCTAssertTrue(result.ignoredNetworks.isEmpty)
    }

    func testServiceNetworkWithoutMappingDoesNotBecomeGroup() async {
        let local = LocalGroup(name: "Media", createdAt: Date(timeIntervalSince1970: 50))
        let result = await GroupCatalogMerge.reconcile(
            local: [local],
            networks: [
                GroupNetworkInfo(name: "Media", driver: "bridge"),
                GroupNetworkInfo(name: "stead-deadbeef1234", driver: "bridge"),
                GroupNetworkInfo(name: "bridge", driver: "bridge"),
            ],
            // Карта отображений потеряна: displayGroupName ничего не знает.
            displayNameForNetwork: { _ in nil },
            existingNetworkNameForGroup: { $0 == "Media" ? "Media" : nil },
            networkNameForGroup: { $0 },
            createNetwork: { _ in "не должна вызываться" }
        )
        XCTAssertEqual(result.groups.map(\.name), ["Media"])
        XCTAssertEqual(result.recoveredMappings, [GroupNetworkMapping(display: "Media", network: "Media")])
        XCTAssertEqual(result.ignoredNetworks, ["stead-deadbeef1234"])
        XCTAssertTrue(result.creationFailures.isEmpty)
    }

    func testMappedNetworkRestoresGroupAndKeepsLocalFields() async {
        var local = LocalGroup(name: "Медиа", createdAt: Date(timeIntervalSince1970: 100), lanAccess: true)
        local.lanAccess = true
        let result = await GroupCatalogMerge.reconcile(
            local: [local],
            networks: [GroupNetworkInfo(name: "stead-abc", driver: "bridge")],
            displayNameForNetwork: { $0 == "stead-abc" ? "Медиа" : nil },
            existingNetworkNameForGroup: { $0 == "Медиа" ? "stead-abc" : nil },
            networkNameForGroup: { $0 },
            createNetwork: { _ in "не должна вызываться" }
        )
        XCTAssertEqual(result.groups, [local])
        XCTAssertTrue(result.recoveredMappings.isEmpty)
        XCTAssertTrue(result.ignoredNetworks.isEmpty)
        XCTAssertTrue(result.createdNetworks.isEmpty)
    }
}

final class ContainerCloneRulesTests: XCTestCase {
    func testCloneReplacesHumanNameLabelWithSameSuffix() {
        let labels = ["stead.name": "Web server", "com.example.keep": "1"]
        let copy = ContainerCloneRules.clonedLabels(
            labels,
            sourceName: "nginx",
            cloneName: "nginx-2"
        )
        XCTAssertEqual(copy["stead.name"], "Web server-2")
        XCTAssertEqual(copy["com.example.keep"], "1")
    }

    func testCloneDoesNotAddHumanNameLabelWhenMissing() {
        let labels = ["com.example.keep": "1"]
        let copy = ContainerCloneRules.clonedLabels(
            labels,
            sourceName: "nginx",
            cloneName: "nginx-1"
        )
        XCTAssertNil(copy["stead.name"], "если метки не было, клон не должен её добавлять")
        XCTAssertEqual(copy["com.example.keep"], "1")
    }

    func testCloneFallsBackToCloneSuffixWhenCloneNameIsCustom() {
        let copy = ContainerCloneRules.clonedLabels(
            ["stead.name": "Веб-сервер"],
            sourceName: "nginx",
            cloneName: "my-web-3"
        )
        XCTAssertEqual(copy["stead.name"], "Веб-сервер-3")
    }
}
