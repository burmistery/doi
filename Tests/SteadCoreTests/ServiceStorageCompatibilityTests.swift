// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Старые записи `custom-services.json` читаются, а новые параметры переживают
/// запись и чтение. Битый decode здесь стоит всех сервисов сразу: хранилище
/// отдаёт пустой список (`CustomServiceStore.load`).
final class ServiceStorageCompatibilityTests: XCTestCase {
    /// Реальная форма записи до появления параметров: ни `options`, ни
    /// `startAfterCreate` в файле нет.
    private let oldRecord = """
    [
      {
        "id": "custom-abcd1234",
        "title": "nginx",
        "summary": "nginx:alpine",
        "image": "nginx:alpine",
        "category": "app",
        "ports": ["8082:80"],
        "volumes": ["data:/var/lib/data"],
        "environment": {"TZ": "Europe/Moscow"},
        "memoryLimitMB": 256,
        "architectures": ["linux/arm64"],
        "origin": "custom",
        "interactive": false,
        "hardStop": false
      }
    ]
    """

    func testOldRecordWithoutOptionsDecodes() throws {
        let services = try JSONDecoder().decode([CatalogService].self, from: Data(oldRecord.utf8))
        XCTAssertEqual(services.count, 1)
        let service = try XCTUnwrap(services.first)
        XCTAssertEqual(service.id, "custom-abcd1234")
        XCTAssertEqual(service.ports, ["8082:80"])
        XCTAssertNil(service.options)
        // Старая запись не знала про «запускать сразу» — считаем, что да:
        // именно так вёл себя прежний каталог.
        XCTAssertTrue(service.startsAfterCreate)
    }

    func testOptionsSurviveWriteAndRead() throws {
        let service = try ServiceDraft(
            image: "app:1",
            ports: ["8082:80"],
            options: ContainerOptions(
                hostname: "app.local",
                capAdd: ["NET_ADMIN"],
                dns: ["1.1.1.1"],
                cpus: "0.5",
                restart: "on-failure:2"
            )
        ).makeService(id: "custom-1")

        let data = try JSONEncoder().encode([service])
        let decoded = try JSONDecoder().decode([CatalogService].self, from: data)
        let restored = try XCTUnwrap(decoded.first)

        XCTAssertEqual(restored, service)
        XCTAssertEqual(restored.options?.hostname, "app.local")
        XCTAssertEqual(restored.options?.dns, ["1.1.1.1"])
        XCTAssertEqual(restored.options?.capAdd, ["NET_ADMIN"])
        XCTAssertEqual(restored.options?.cpus, "0.5")
        XCTAssertEqual(restored.options?.restart, "on-failure:2")
    }

    func testServiceWithoutOptionsEncodesNoOptionsKey() throws {
        let service = try ServiceDraft(image: "nginx").makeService(id: "custom-2")
        let data = try JSONEncoder().encode(service)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(json["options"])
    }

    func testBundledCatalogStillLoads() throws {
        // Параметры не должны ломать поставляемый каталог: он читается тем же
        // декодером, что и пользовательские записи. Список сервисов в сборке
        // намеренно пуст — важно, что загрузка не падает.
        let catalog = try Catalog.bundled()
        XCTAssertTrue(catalog.services.allSatisfy { $0.options == nil })
    }
}
