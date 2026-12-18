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
            autoStart: true,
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
            XCTAssertTrue(item.autoStart)
            XCTAssertEqual(item.memoryLimitMB, 256)
            XCTAssertEqual(item.labels, ["tier": "web"])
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
        var calls = 0
        var fail = false
        let payload: Data
        init(payload: Data) { self.payload = payload }
        func get(_ url: String) async throws -> Data {
            calls += 1
            if fail { throw CatalogError.network("нет сети") }
            return payload
        }
    }

    func testParseSearchResponse() throws {
        let json = """
        {"count":2,"results":[
          {"repo_name":"nginx","short_description":"Official build of Nginx","pull_count":1000,"star_count":50,"is_official":true,"is_automated":false},
          {"repo_name":"bitnami/redis","short_description":"Redis","pull_count":500,"star_count":10,"is_official":false,"is_automated":true}
        ]}
        """
        let repos = try DockerHubCatalog.parseSearchResponse(Data(json.utf8))
        XCTAssertEqual(repos.count, 2)
        XCTAssertEqual(repos[0].reference, "nginx")
        XCTAssertTrue(repos[0].isOfficial)
        XCTAssertEqual(repos[0].pullCount, 1000)
        XCTAssertEqual(repos[1].namespace, "bitnami")
        XCTAssertEqual(repos[1].reference, "bitnami/redis")
    }

    func testOfflineUsesCacheAndStaticCategories() async throws {
        XCTAssertFalse(DockerHubCatalog.categories.isEmpty)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stead-catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let cacheURL = DockerHubCatalog.cacheFileURL(root: temp)
        let payload = Data("""
        {"results":[{"repo_name":"postgres","short_description":"PostgreSQL","pull_count":900,"star_count":20,"is_official":true}]}
        """.utf8)
        let http = FakeHTTP(payload: payload)
        let client = DockerHubCatalogClient(cacheURL: cacheURL, http: http, ttl: 24 * 60 * 60)
        let category = try XCTUnwrap(DockerHubCatalog.category(id: "databases"))

        let fresh = await client.load(category: category)
        XCTAssertFalse(fresh.offline)
        XCTAssertEqual(fresh.repositories.map(\.reference), ["postgres"])
        XCTAssertEqual(http.calls, 1)
        // Кэш написан и читается с диска.
        let cacheOnDisk = await client.readCache()
        XCTAssertNotNil(cacheOnDisk)

        // Второй раз без refresh — из кэша, сеть не дёргается.
        let cached = await client.load(category: category)
        XCTAssertTrue(cached.fromCache)
        XCTAssertEqual(http.calls, 1)
        XCTAssertEqual(cached.repositories.map(\.reference), ["postgres"])

        // Сеть пропала, но с refresh: возвращается устаревший кэш без ошибки.
        http.fail = true
        let offline = await client.load(category: category, refresh: true)
        XCTAssertTrue(offline.offline)
        XCTAssertTrue(offline.fromCache)
        XCTAssertEqual(offline.repositories.map(\.reference), ["postgres"])
        XCTAssertNotNil(offline.error)
        XCTAssertEqual(offline.categoryID, "databases")
    }

    func testOfflineWithoutCacheStillReturnsCategories() async {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stead-catalog-empty-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let http = FakeHTTP(payload: Data())
        http.fail = true
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)
        let category = try! XCTUnwrap(DockerHubCatalog.category(id: "web"))
        let result = await client.load(category: category)
        XCTAssertTrue(result.offline)
        XCTAssertTrue(result.repositories.isEmpty)
        XCTAssertFalse(DockerHubCatalog.categories.isEmpty)
    }
}
