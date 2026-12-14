// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Файл настроек: круг «экспорт → импорт» без потерь, политика секретов и
/// понятные отказы на чужом и битом файле.
final class SharingTests: XCTestCase {
    private var catalog: StringsCatalog { StringsCatalog.bundled() }
    private var ru: String { StringsCatalog.sourceLanguage }

    // MARK: - Заготовки

    private func service(
        id: String = "custom-1",
        name: String = "Заметки",
        environment: [String: String] = ["MEMOS_PORT": "5230", "MEMOS_SECRET": "s3cr3t"]
    ) -> CatalogService {
        CatalogService(
            id: id,
            title: name,
            summary: "memos:0.22",
            image: "memos:0.22",
            category: .app,
            ports: ["8082:80"],
            volumes: ["notes:/var/opt/memos"],
            environment: environment,
            memoryLimitMB: 256,
            origin: .custom,
            registry: "docker.io",
            displayName: name,
            dockerName: "zapiski-1a2b",
            interactive: true,
            hardStop: true,
            shell: "/bin/sh",
            options: ContainerOptions(dns: ["1.1.1.1"], restart: "on-failure:3")
        )
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Секреты

    /// Главное требование: в экспорте по умолчанию нет значений переменных.
    /// Проверка грепом по самому файлу, как в приёмке карточки.
    func testExportOmitsSecretValuesByDefault() throws {
        let data = try ConfigExporter.json(for: service(), appVersion: "0.4 (1)")
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(text.contains("s3cr3t"), "значение секрета в файле: \(text)")
        XCTAssertFalse(text.contains("5230"), "значение переменной в файле: \(text)")
        // Ключи остались — на другой стороне знают, что заполнять.
        XCTAssertTrue(text.contains("MEMOS_SECRET"))
        XCTAssertTrue(text.contains("MEMOS_PORT"))
        XCTAssertEqual(ServiceConfigFile.Secrets.omit.rawValue, "omit")
        XCTAssertTrue(text.contains("\"omit\""))
    }

    func testExportIncludesValuesOnlyOnExplicitFlag() throws {
        let data = try ConfigExporter.json(for: service(), includeSecrets: true)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains("s3cr3t"))
        let file = try ConfigImporter.parse(data)
        guard case .success(let parsed) = file else { return XCTFail("файл не разобран") }
        XCTAssertEqual(parsed.file.secrets, .include)
        XCTAssertEqual(parsed.file.service.environment["MEMOS_SECRET"], "s3cr3t")
    }

    // MARK: - Круг «экспорт → импорт»

    func testExportImportRoundTripKeepsRecipe() throws {
        let original = service()
        let data = try ConfigExporter.json(for: original, imageDigest: "sha256:abc")
        guard case .success(let parsed) = ConfigImporter.parse(data) else {
            return XCTFail("файл не разобран")
        }
        XCTAssertTrue(parsed.unknownFields.isEmpty)

        guard case .success(let imported) = ConfigImporter.service(
            from: parsed.file,
            id: "custom-2",
            taken: ["zapiski-1a2b"]
        ) else { return XCTFail("сервис не собран") }

        XCTAssertEqual(imported.image, original.image)
        XCTAssertEqual(imported.registry, original.registry)
        XCTAssertEqual(imported.ports, original.ports)
        XCTAssertEqual(imported.volumes, original.volumes)
        XCTAssertEqual(imported.memoryLimitMB, original.memoryLimitMB)
        XCTAssertEqual(imported.displayName, original.displayName)
        XCTAssertEqual(imported.interactive, original.interactive)
        XCTAssertEqual(imported.hardStop, original.hardStop)
        XCTAssertEqual(imported.shell, original.shell)
        XCTAssertEqual(imported.options, original.options)
        // Идентификаторы — этого устройства: из файла они не приходят.
        XCTAssertEqual(imported.id, "custom-2")
        XCTAssertNotEqual(imported.resolvedName, original.resolvedName)
    }

    /// Сервис без секретов в файле: создаётся, но переменные названы поимённо.
    func testImportReportNamesVariablesWithoutValues() throws {
        let data = try ConfigExporter.json(for: service())
        guard case .success(let parsed) = ConfigImporter.parse(data),
              case .success(let imported) = ConfigImporter.service(from: parsed.file, id: "custom-3")
        else { return XCTFail("импорт не прошёл") }

        let report = ConfigImporter.report(
            for: parsed.file,
            service: imported,
            unknownFields: parsed.unknownFields
        )
        XCTAssertTrue(report.imported)
        XCTAssertEqual(report.missingEnvironment, ["MEMOS_PORT", "MEMOS_SECRET"])
        XCTAssertTrue(report.notes.contains(.text("config.note.secrets.omitted")))
    }

    // MARK: - Отказы

    func testBrokenJSONIsRejectedWithExplanation() {
        let data = Data("{ not json".utf8)
        guard case .failure(let error) = ConfigImporter.parse(data) else {
            return XCTFail("битый файл принят")
        }
        guard case .malformedJSON = error else { return XCTFail("отказ не тот: \(error)") }
        XCTAssertEqual(error.message.key, "config.error.malformed")
    }

    func testForeignFileIsNamedAsForeign() throws {
        let data = Data(#"{"hello":"world"}"#.utf8)
        guard case .failure(let error) = ConfigImporter.parse(data) else {
            return XCTFail("чужой файл принят")
        }
        XCTAssertEqual(error, .notSteadFile(nil))
        XCTAssertEqual(error.message.key, "config.error.not.stead")
    }

    func testFutureSchemaIsRejectedWithNumbers() throws {
        var object = try jsonObject(try ConfigExporter.json(for: service()))
        object["schemaVersion"] = 2
        let data = try JSONSerialization.data(withJSONObject: object)
        guard case .failure(let error) = ConfigImporter.parse(data) else {
            return XCTFail("файл из будущего принят")
        }
        XCTAssertEqual(error, .futureSchema(2, 1))
        XCTAssertEqual(error.message.placeholders, ["2", "1"])
    }

    func testMissingImageIsNamed() throws {
        var object = try jsonObject(try ConfigExporter.json(for: service()))
        var recipe = try XCTUnwrap(object["service"] as? [String: Any])
        recipe.removeValue(forKey: "image")
        object["service"] = recipe
        let data = try JSONSerialization.data(withJSONObject: object)
        guard case .failure(let error) = ConfigImporter.parse(data) else {
            return XCTFail("файл без образа принят")
        }
        XCTAssertEqual(error, .missingField("service.image"))
    }

    /// Неизвестные поля не теряются молча: о них говорит отчёт.
    func testUnknownFieldsAreReported() throws {
        var object = try jsonObject(try ConfigExporter.json(for: service()))
        object["futureKnob"] = true
        var recipe = try XCTUnwrap(object["service"] as? [String: Any])
        recipe["gpu"] = "all"
        object["service"] = recipe
        let data = try JSONSerialization.data(withJSONObject: object)
        guard case .success(let parsed) = ConfigImporter.parse(data) else {
            return XCTFail("файл с лишним полем отвергнут")
        }
        XCTAssertEqual(parsed.unknownFields, ["futureKnob", "service.gpu"])
    }

    /// Кривой порт в файле — отказ с названием значения, а не молчаливое создание.
    func testBadPortInFileIsRejected() throws {
        var object = try jsonObject(try ConfigExporter.json(for: service()))
        var recipe = try XCTUnwrap(object["service"] as? [String: Any])
        recipe["ports"] = ["не порт"]
        object["service"] = recipe
        let data = try JSONSerialization.data(withJSONObject: object)
        guard case .success(let parsed) = ConfigImporter.parse(data) else {
            return XCTFail("разбор не дошёл до рецепта")
        }
        guard case .failure(let error) = ConfigImporter.service(from: parsed.file, id: "custom-4") else {
            return XCTFail("сервис с кривым портом собран")
        }
        guard case .invalid(let reason) = error else { return XCTFail("ошибка не про поле: \(error)") }
        XCTAssertTrue(reason.key.hasPrefix("service.draft"))
    }

    // MARK: - «Поделиться»

    private func endpoints(
        _ pairs: [(String, String)],
        port: Int = 8082,
        lastKnown: [(String, String)] = []
    ) -> ServiceEndpoints {
        ServiceEndpoints.make(
            port: port,
            routes: pairs.map { NetworkRoute(interface: $0.0, address: $0.1) },
            lastKnown: lastKnown.map { NetworkRoute(interface: $0.0, address: $0.1) }
        )
    }

    func testShareAvailabilityExplainsInsteadOfDisappearing() {
        XCTAssertEqual(
            ShareAvailability.make(
                serviceName: "Заметки",
                endpoints: nil,
                isRunning: true,
                publishesPorts: false,
                hasPort: true
            ).reason?.key,
            "share.reason.no.network"
        )
        XCTAssertEqual(
            ShareAvailability.make(
                serviceName: "Заметки",
                endpoints: nil,
                isRunning: true,
                publishesPorts: true,
                hasPort: false
            ).reason?.key,
            "share.reason.no.port"
        )
        XCTAssertEqual(
            ShareAvailability.make(
                serviceName: "Заметки",
                endpoints: nil,
                isRunning: false,
                publishesPorts: true,
                hasPort: true
            ).reason?.key,
            "share.reason.not.running"
        )
        // Сети нет и запомненного адреса тоже — подсказка про Wi-Fi и точку доступа.
        XCTAssertEqual(
            ShareAvailability.make(
                serviceName: "Заметки",
                endpoints: endpoints([]),
                isRunning: true,
                publishesPorts: true,
                hasPort: true
            ).reason?.key,
            "share.reason.no.address"
        )
    }

    func testShareTextWarnsAboutAccessAndNamesNetwork() throws {
        let availability = ShareAvailability.make(
            serviceName: "Заметки",
            endpoints: endpoints([("en0", "192.168.1.5")]),
            isRunning: true,
            publishesPorts: true,
            hasPort: true
        )
        guard case let .ready(text, qr) = availability else {
            return XCTFail("готовности нет: \(availability)")
        }
        XCTAssertEqual(qr, "http://192.168.1.5:8082")
        let rendered = text.text(using: catalog, language: ru)
        XCTAssertTrue(rendered.contains("http://192.168.1.5:8082"))
        XCTAssertTrue(rendered.contains("Заметки"))
        // Предупреждение о доступе — всегда; пометка про сеть — когда адрес не loopback.
        XCTAssertTrue(rendered.contains(catalog.text("share.text.warning", language: ru)))
        XCTAssertTrue(rendered.contains(catalog.text("share.text.network", language: ru)))
    }

    /// Требование владельца: «поделиться» отдаёт адрес телефона в сети, а не
    /// `127.0.0.1`, при любом состоянии сети. Мобильная сеть адресом не
    /// считается: по ней другое устройство до телефона не дотянется.
    func testShareNeverOffersLoopback() {
        let cases: [[(String, String)]] = [
            [("en0", "192.168.1.5")],
            [("bridge100", "172.20.10.1")],
        ]
        for pairs in cases {
            let availability = ShareAvailability.make(
                serviceName: "Заметки",
                endpoints: endpoints(pairs),
                isRunning: true,
                publishesPorts: true,
                hasPort: true
            )
            guard case let .ready(text, qr) = availability else {
                return XCTFail("нет адреса для \(pairs): \(availability)")
            }
            XCTAssertFalse(qr.contains("127.0.0.1"), "QR с loopback: \(qr)")
            let rendered = text.text(using: catalog, language: ru)
            XCTAssertFalse(rendered.contains("127.0.0.1"), "loopback в тексте: \(rendered)")
        }
        // Туннель (utun3) и мобильная сеть адресом для другого устройства не
        // считаются: отказ с подсказкой, а не ссылка на сам телефон или на
        // адрес оператора.
        for pairs: [(String, String)] in [[("utun3", "10.8.0.2")], [("pdp_ip0", "100.94.115.183")]] {
            let unavailable = ShareAvailability.make(
                serviceName: "Заметки",
                endpoints: endpoints(pairs),
                isRunning: true,
                publishesPorts: true,
                hasPort: true
            )
            guard case .noAddress = unavailable else {
                return XCTFail("не адрес принят за адрес: \(unavailable), \(pairs)")
            }
        }
    }

    /// Мобильный IP не попадает даже в текст «поделиться»: делиться нечем,
    /// пока телефон не в Wi-Fi или точке доступа.
    func testCellularOnlyOffersNothingToShare() {
        let availability = ShareAvailability.make(
            serviceName: "Заметки",
            endpoints: endpoints([("pdp_ip0", "100.94.115.183")]),
            isRunning: true,
            publishesPorts: true,
            hasPort: true
        )
        guard case .noAddress = availability else {
            return XCTFail("мобильный адрес принят за адрес: \(availability)")
        }
        // А если локальный адрес есть вместе с мобильным — делимся только им.
        let mixed = ShareAvailability.make(
            serviceName: "Заметки",
            endpoints: endpoints([("pdp_ip0", "100.94.115.183"), ("en0", "192.168.1.5")]),
            isRunning: true,
            publishesPorts: true,
            hasPort: true
        )
        guard case let .ready(text, qr) = mixed else {
            return XCTFail("нет адреса в смешанной сети: \(mixed)")
        }
        XCTAssertEqual(qr, "http://192.168.1.5:8082")
        let rendered = text.text(using: catalog, language: ru)
        XCTAssertFalse(rendered.contains("100.94.115.183"), rendered)
        XCTAssertFalse(rendered.contains(catalog.text("share.text.cellular", language: ru)))
    }

    func testRememberedAddressIsNamedAsLastKnown() {
        let availability = ShareAvailability.make(
            serviceName: "Заметки",
            endpoints: endpoints([], lastKnown: [("en0", "192.168.1.5")]),
            isRunning: true,
            publishesPorts: true,
            hasPort: true
        )
        guard case let .ready(text, qr) = availability else {
            return XCTFail("нет адреса: \(availability)")
        }
        XCTAssertEqual(qr, "http://192.168.1.5:8082")
        let rendered = text.text(using: catalog, language: ru)
        XCTAssertTrue(rendered.contains(catalog.text("share.text.remembered", language: ru)))
    }

    /// Loopback — не повод обещать доступ «извне»: пометка про сеть исчезает,
    /// предупреждение о доступе остаётся. Сам `ShareText` loopback не выбирает —
    /// это делает ``ServiceEndpoints``; здесь проверяется правило пометки.
    func testShareTextForLoopbackHasNoNetworkClaim() {
        let text = ShareText(serviceName: "Заметки", url: "http://127.0.0.1:8082", networkOnly: false)
        let rendered = text.text(using: catalog, language: ru)
        XCTAssertFalse(rendered.contains(catalog.text("share.text.network", language: ru)))
        XCTAssertTrue(rendered.contains(catalog.text("share.text.warning", language: ru)))
    }
}
