// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Файл группы: та же схема, что у файла сервиса, но с порядком участников.
///
/// Проверки держат обещания «поделиться группой»: порядок сохраняется,
/// секретов в файле нет, чужой файл отвергается словами, конфликт имён
/// переименовывает, а не стирает.
final class GroupConfigTests: XCTestCase {
    private func service(
        id: String,
        name: String,
        image: String = "nginx:alpine",
        ports: [String] = ["80:80"],
        volumes: [String] = [],
        environment: [String: String] = [:]
    ) -> CatalogService {
        CatalogService(
            id: id,
            title: "nginx",
            summary: image,
            image: image,
            category: .web,
            ports: ports,
            volumes: volumes,
            environment: environment,
            memoryLimitMB: 256,
            origin: .custom,
            displayName: name,
            dockerName: "stead-\(id)"
        )
    }

    private func group(_ id: String, _ name: String, members: [String]) -> ServiceGroup {
        ServiceGroup(id: id, name: name, color: .teal, memberIDs: members)
    }

    // MARK: - Экспорт

    func testExportKeepsMemberOrderAndRecipe() throws {
        let db = service(id: "s-db", name: "База", image: "postgres:16")
        let web = service(id: "s-web", name: "Веб", volumes: ["data:/var/lib/data"])
        let stack = group("group-1", "Стек", members: ["s-web", "s-db"])

        let file = GroupConfigExporter.file(for: stack, services: [db, web])

        XCTAssertEqual(file.kind, GroupConfigFile.kind)
        XCTAssertEqual(file.schemaVersion, GroupConfigFile.currentSchemaVersion)
        XCTAssertEqual(file.group.name, "Стек")
        XCTAssertEqual(file.group.members.map { $0.displayName }, ["Веб", "База"], "порядок — как в группе")
        XCTAssertEqual(file.group.members.map { $0.image }, ["nginx:alpine", "postgres:16"])
        XCTAssertEqual(file.group.color, .teal)
        XCTAssertEqual(file.secrets, .omit)
    }

    func testExportOmitsSecretValuesByDefault() throws {
        let web = service(id: "s-web", name: "Веб", environment: ["TOKEN": "секрет", "DEBUG": "1"])
        let stack = group("group-1", "Стек", members: ["s-web"])

        let file = GroupConfigExporter.file(for: stack, services: [web])
        XCTAssertEqual(file.group.members.first?.environment, ["DEBUG": "", "TOKEN": ""])

        let json = try XCTUnwrap(String(data: file.data(), encoding: .utf8))
        XCTAssertFalse(json.contains("секрет"), "значения переменных в файл не попадают")
        XCTAssertTrue(json.contains("TOKEN"), "а ключи — попадают: их надо заполнить")

        let withSecrets = GroupConfigExporter.file(for: stack, services: [web], includeSecrets: true)
        XCTAssertEqual(withSecrets.secrets, .include)
        XCTAssertEqual(withSecrets.group.members.first?.environment["TOKEN"], "секрет")
    }

    func testExportListsSharedVolumesOnly() {
        let a = service(id: "s-a", name: "A", volumes: ["shared:/data", "only-a:/a"])
        let b = service(id: "s-b", name: "B", volumes: ["shared:/data"])
        let stack = group("group-1", "Стек", members: ["s-a", "s-b"])

        let file = GroupConfigExporter.file(for: stack, services: [a, b])
        XCTAssertEqual(file.group.sharedVolumes, ["shared"], "только то, что делят двое")
    }

    func testExportedFileRoundTrips() throws {
        let web = service(id: "s-web", name: "Веб", ports: ["8080:80"])
        let stack = group("group-1", "Стек", members: ["s-web"])
        let file = GroupConfigExporter.file(for: stack, services: [web])

        let parsed = GroupConfigImporter.parse(try file.data())
        switch parsed {
        case .success(let value):
            XCTAssertEqual(value.file, file)
            XCTAssertTrue(value.unknownFields.isEmpty)
        case .failure(let error):
            XCTFail("файл не разобрался: \(error)")
        }
    }

    // MARK: - Импорт

    func testForeignFileIsRejectedWithWords() {
        let json = Data(#"{"kind":"stead.service","schemaVersion":1}"#.utf8)
        guard case .failure(let error) = GroupConfigImporter.parse(json) else {
            return XCTFail("файл сервиса не должен читаться как группа")
        }
        XCTAssertEqual(error, .notSteadFile("stead.service"))
    }

    func testFutureSchemaIsRejectedWithNumbers() {
        let json = Data(#"{"kind":"stead.group","schemaVersion":99,"group":{"name":"X","members":[]}}"#.utf8)
        guard case .failure(let error) = GroupConfigImporter.parse(json) else {
            return XCTFail("файл из будущего должен отвергаться")
        }
        XCTAssertEqual(error, .futureSchema(99, GroupConfigFile.currentSchemaVersion))
    }

    func testGroupWithoutMembersIsRejected() {
        let json = Data(#"{"kind":"stead.group","schemaVersion":1,"secrets":"omit","group":{"name":"X","color":"blue","sharesNetwork":false,"members":[],"sharedVolumes":[]}}"#.utf8)
        guard case .failure(let error) = GroupConfigImporter.parse(json) else {
            return XCTFail("пустая группа не имеет смысла")
        }
        XCTAssertEqual(error, .missingField("group.members"))
    }

    func testBrokenJSONIsRejected() {
        guard case .failure(let error) = GroupConfigImporter.parse(Data("{".utf8)) else {
            return XCTFail("битый JSON не должен проходить")
        }
        if case .malformedJSON = error {} else {
            XCTFail("ожидалась причина «битый JSON», пришло \(error)")
        }
    }

    // MARK: - Конфликты имён

    func testTakenGroupNameIsRenamedNotReplaced() {
        let existing = [group("group-1", "Стек", members: [])]
        XCTAssertEqual(
            GroupConfigImporter.groupName(for: "Стек", existing: existing, conflict: .rename),
            "Стек 2"
        )
        XCTAssertEqual(GroupConfigImporter.groupName(for: "Стек", existing: existing, conflict: .replace), "Стек")
        XCTAssertNil(GroupConfigImporter.groupName(for: "Стек", existing: existing, conflict: .skip))
        XCTAssertEqual(
            GroupConfigImporter.groupName(for: "Новый", existing: existing, conflict: .rename),
            "Новый",
            "свободное имя не меняется"
        )
    }

    func testMemberNamesAvoidDuplicatesInsideFile() throws {
        let web = service(id: "s-web", name: "Веб")
        let stack = group("group-1", "Стек", members: ["s-web"])
        var file = GroupConfigExporter.file(for: stack, services: [web])
        // Один и тот же участник дважды — так бывает после правки файла руками.
        file.group.members.append(file.group.members[0])

        let names = GroupConfigImporter.memberNames(for: file, taken: ["веб"])
        XCTAssertEqual(names, ["Веб 2", "Веб 3"])
    }

    func testReportNamesMissingSecretsAndSharedVolumes() throws {
        let a = service(id: "s-a", name: "A", volumes: ["shared:/data"], environment: ["TOKEN": "x"])
        let b = service(id: "s-b", name: "B", volumes: ["shared:/data"])
        let stack = group("group-1", "Стек", members: ["s-a", "s-b"])
        let file = GroupConfigExporter.file(for: stack, services: [a, b])

        guard case .success(let parsed) = GroupConfigImporter.parse(try file.data()) else {
            return XCTFail("файл группы не разобрался")
        }
        let created = group("group-new", "Стек 2", members: ["n1", "n2"])
        let report = GroupConfigImporter.report(
            for: parsed,
            group: created,
            services: [a, b],
            renamedFrom: "Стек"
        )

        XCTAssertTrue(report.imported)
        XCTAssertEqual(report.renamedFrom, "Стек")
        XCTAssertEqual(report.missingEnvironment, ["TOKEN"])
        XCTAssertTrue(report.notes.contains { $0.key == "group.import.note.shared.volumes" })
        XCTAssertTrue(report.notes.contains { $0.key == "config.note.secrets.omitted" })
    }

    func testExportedGroupFileNamesAreSafe() throws {
        let web = service(id: "s-web", name: "Веб")
        let stack = group("group-1", "Мой стек / dev", members: ["s-web"])
        let file = GroupConfigExporter.file(for: stack, services: [web])
        let name = file.suggestedFileName
        XCTAssertTrue(name.hasSuffix(".json"))
        XCTAssertTrue(name.unicodeScalars.allSatisfy { $0.isASCII }, "кириллица в имя файла не попадает")
        XCTAssertFalse(name.contains("/"), "пути в имени файла нет")
    }
}
