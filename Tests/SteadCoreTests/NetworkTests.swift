// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Общая сеть группы: только участники, только по включённой настройке.
///
/// По умолчанию общей сети нет — контейнеры живут в обычных сетях docker, где
/// имён между контейнерами не существует (в стандартной bridge-сети нет DNS, а
/// IP меняется при пересоздании). Включает человек, и тогда участники группы
/// получают сеть `stead-g<id>` со встроенным DNS по имени.
final class NetworkTests: XCTestCase {
    // MARK: - По умолчанию

    func testNoGroupNetworkByDefault() {
        let plan = ContainerNetworkPlan()
        XCTAssertEqual(plan.mode, .standard)
        XCTAssertNil(plan.name)
        XCTAssertFalse(plan.resolvesNames)
        XCTAssertNil(plan.address(port: 80))
        // Порты на телефон пробрасываются, как раньше.
        XCTAssertTrue(plan.mode.publishesPorts)
    }

    func testEmptyAndUnknownValuesKeepTheUsualNetwork() {
        XCTAssertEqual(ContainerNetworkPlan(network: "").mode, .standard)
        XCTAssertEqual(ContainerNetworkPlan(network: "   ").mode, .standard)
        // Незнакомое значение не должно ломать запуск: демон отверг бы такое
        // имя сети, а контейнер молча не создался бы.
        XCTAssertEqual(ContainerNetworkPlan(network: "weird").mode, .standard)
        XCTAssertEqual(ContainerNetworkPlan(network: "HOST").mode, .host)
    }

    func testEmptyGroupNameIsNoGroup() {
        for value in [nil, "", "   "] as [String?] {
            let plan = ContainerNetworkPlan(groupNetwork: value, containerName: "memos")
            XCTAssertNil(plan.name)
            XCTAssertTrue(plan.aliases.isEmpty)
        }
    }

    // MARK: - Сеть группы

    func testGroupNetworkGivesNameToItsMembers() {
        let plan = ContainerNetworkPlan(
            groupNetwork: "stead-g1a2b3c4d",
            containerName: "memos-1a2b"
        )
        XCTAssertEqual(plan.mode, .standard)
        XCTAssertEqual(plan.name, "stead-g1a2b3c4d")
        XCTAssertTrue(plan.resolvesNames)
        XCTAssertEqual(plan.aliases, ["memos-1a2b"])
        XCTAssertEqual(plan.address(port: 80), "http://memos-1a2b:80")
        // Порты на телефон в сети группы публикуются — внешний доступ цел.
        XCTAssertTrue(plan.mode.publishesPorts)
    }

    func testGroupNetworkNameComesFromGroupIDAndNotFromItsTitle() {
        // Название группы человек меняет; сеть должна остаться той же, иначе
        // участники окажутся в разных сетях, а прежняя останется сиротой.
        XCTAssertEqual(GroupNetworkName.name(groupID: "group-1a2b3c4d"), "stead-g1a2b3c4d")
        XCTAssertEqual(GroupNetworkName.name(groupID: "GROUP-ABCD"), "stead-gabcd")
        XCTAssertEqual(GroupNetworkName.name(groupID: ""), "stead-ggroup")
        XCTAssertTrue(ContainerNetworkPlan.isDNSLabel(GroupNetworkName.name(groupID: "group-1a2b3c4d")))

        let enabled = ServiceGroup(id: "group-1a2b3c4d", name: "Заметки", color: .blue, sharesNetwork: true)
        XCTAssertEqual(enabled.networkName, "stead-g1a2b3c4d")
        let disabled = ServiceGroup(id: "group-1a2b3c4d", name: "Заметки", color: .blue)
        XCTAssertNil(disabled.networkName)
    }

    func testHostModeWinsOverTheGroupNetwork() {
        // Явный режим главнее группы: в сети среды своего адреса нет, и
        // подключать контейнер к двум сетям сразу бессмысленно.
        let plan = ContainerNetworkPlan(
            network: "host",
            groupNetwork: "stead-g1a2b3c4d",
            containerName: "memos"
        )
        XCTAssertEqual(plan.mode, .host)
        XCTAssertEqual(plan.name, "host")
        XCTAssertTrue(plan.aliases.isEmpty)
        XCTAssertNil(plan.address(port: 80))
        XCTAssertFalse(plan.mode.publishesPorts)
    }

    func testBridgeModeIsExplicitDefaultNetwork() {
        let plan = ContainerNetworkPlan(network: "bridge", groupNetwork: "stead-g1a2b3c4d")
        XCTAssertEqual(plan.name, "bridge")
        XCTAssertFalse(plan.resolvesNames)
    }

    // MARK: - Имена

    func testAliasIsCleanedWhenNameIsNotAValidDNSLabel() {
        XCTAssertEqual(ContainerNetworkPlan.aliases(for: "My_Notes"), ["my-notes"])
        XCTAssertEqual(ContainerNetworkPlan.aliases(for: "-memes-"), ["memes"])
        XCTAssertEqual(ContainerNetworkPlan.aliases(for: "памятка"), [])
        XCTAssertEqual(ContainerNetworkPlan.aliases(for: nil), [])
        XCTAssertEqual(ContainerNetworkPlan.aliases(for: "   "), [])
    }

    func testLongNameIsTruncatedToDNSLabel() {
        let long = String(repeating: "a", count: 80)
        let alias = ContainerNetworkPlan.aliases(for: long).first ?? ""
        XCTAssertEqual(alias.count, 63)
        XCTAssertTrue(ContainerNetworkPlan.isDNSLabel(alias))
    }

    func testModesDescribeThemselvesToHumans() {
        for mode in ContainerNetworkPlan.Mode.allCases {
            XCTAssertFalse(mode.title.isEmpty)
            XCTAssertFalse(mode.help.isEmpty)
        }
        // Предупреждение о портах — там, где оно правда: у сети среды.
        XCTAssertTrue(ContainerNetworkPlan.Mode.host.help.contains("порты не пробрасываются"))
    }

    // MARK: - Параметр в модели

    func testNetworkOptionIsValidatedAndCanonicalised() throws {
        let host = try ContainerOptions(network: "HOST").validated()
        XCTAssertEqual(host.network, "host")
        XCTAssertTrue(host.isSet(.network))
        XCTAssertEqual(host.shortLabel(for: .network)?.key, "container.option.network.label")
        XCTAssertEqual(host.shortLabel(for: .network)?.placeholders, ["host"])

        XCTAssertEqual(try ContainerOptions(network: "  ").validated().network, nil)
        XCTAssertEqual(try ContainerOptions(network: "bridge").validated().network, "bridge")

        // Общую сеть задаёт группа, а не строка параметра.
        for bad in ["stead", "podman"] {
            XCTAssertThrowsError(try ContainerOptions(network: bad).validated(), bad) { error in
                guard case ContainerOptionError.badValue(let option, let value, _) = error else {
                    return XCTFail("ожидалась ошибка значения, а не \(error)")
                }
                XCTAssertEqual(option.key, "container.param.network.title")
                XCTAssertEqual(value, bad)
            }
        }
    }

    func testNetworkRoundTripsThroughJSON() throws {
        let options = ContainerOptions(network: "host")
        let data = try JSONEncoder().encode(options)
        let decoded = try JSONDecoder().decode(ContainerOptions.self, from: data)
        XCTAssertEqual(decoded.network, "host")
    }

    func testOldOptionsWithoutNetworkReadAsNil() throws {
        // Совместимость: записи каталога до появления параметра сети.
        let legacy = Data(#"{"hostname":"mail.local"}"#.utf8)
        let decoded = try JSONDecoder().decode(ContainerOptions.self, from: legacy)
        XCTAssertNil(decoded.network)
        XCTAssertNil(ContainerNetworkPlan(network: decoded.network).name)
    }

    // MARK: - Настройка группы

    func testGroupNetworkIsOffByDefault() throws {
        XCTAssertFalse(ServiceGroup(id: "group-1", name: "Заметки", color: .blue).sharesNetwork)
        // Старые записи групп ключа не знают: читаем «выключено», иначе список
        // групп потерялся бы при первом запуске новой сборки.
        let legacy = Data(#"{"id":"group-1a2b","name":"Заметки","color":"blue","memberIDs":["a"]}"#.utf8)
        let group = try JSONDecoder().decode(ServiceGroup.self, from: legacy)
        XCTAssertEqual(group.memberIDs, ["a"])
        XCTAssertFalse(group.sharesNetwork)
        XCTAssertNil(group.networkName)
    }

    func testGroupNetworkSettingRoundTrips() throws {
        let group = ServiceGroup(
            id: "group-1a2b",
            name: "Заметки",
            color: .blue,
            memberIDs: ["a", "b"],
            sharesNetwork: true
        )
        let data = try JSONEncoder().encode(group)
        let decoded = try JSONDecoder().decode(ServiceGroup.self, from: data)
        XCTAssertEqual(decoded, group)
        XCTAssertEqual(decoded.networkName, "stead-g1a2b")
    }

    // MARK: - Создание и удаление сети у демона

    func testEnsureNetworkCreatesItOnce() async throws {
        let transport = NetworkFakeTransport(existing: false)
        let client = DockerClient(transport: transport)

        try await client.ensureNetwork(name: "stead-g1a2b")
        // Сеть уже создана: второй раз запрос на создание не уходит.
        try await client.ensureNetwork(name: "stead-g1a2b")

        XCTAssertEqual(
            transport.paths,
            ["/networks/stead-g1a2b", "/networks/create", "/networks/stead-g1a2b"]
        )
    }

    func testEnsureNetworkDoesNothingWhenItExists() async throws {
        let transport = NetworkFakeTransport(existing: true)
        try await DockerClient(transport: transport).ensureNetwork(name: "stead-g1a2b")
        XCTAssertEqual(transport.paths, ["/networks/stead-g1a2b"])
    }

    func testEnsureNetworkAcceptsAlreadyExistsAnswer() async throws {
        // Параллельное создание: 409 «уже есть» — не ошибка.
        let transport = NetworkFakeTransport(existing: false, createStatus: 409)
        try await DockerClient(transport: transport).ensureNetwork(name: "stead-g1a2b")
        XCTAssertTrue(transport.paths.contains("/networks/create"))
    }

    func testEnsureNetworkReportsRefusal() async {
        let transport = NetworkFakeTransport(existing: false, createStatus: 500)
        do {
            try await DockerClient(transport: transport).ensureNetwork(name: "stead-g1a2b")
            XCTFail("отказ демона должен быть ошибкой")
        } catch {
            guard case DockerClientError.unexpectedStatus(let code, _) = error else {
                return XCTFail("ожидалась ошибка статуса, а не \(error)")
            }
            XCTAssertEqual(code, 500)
        }
    }

    func testRemoveNetworkToleratesMissingAndRefusesOtherErrors() async throws {
        let gone = NetworkFakeTransport(existing: false, deleteStatus: 404)
        try await DockerClient(transport: gone).removeNetwork(name: "stead-g1a2b")
        XCTAssertTrue(gone.paths.contains("/networks/stead-g1a2b"))

        let busy = NetworkFakeTransport(existing: true, deleteStatus: 403)
        do {
            try await DockerClient(transport: busy).removeNetwork(name: "stead-g1a2b")
            XCTFail("отказ демона должен быть ошибкой")
        } catch {
            guard case DockerClientError.unexpectedStatus(let code, _) = error else {
                return XCTFail("ожидалась ошибка статуса, а не \(error)")
            }
            XCTAssertEqual(code, 403)
        }
    }
}

/// Демон без сети группы: GET отвечает 404, создание — 201 (или заданным
/// статусом). Запоминает пути, чтобы видеть, что второго создания не было.
private final class NetworkFakeTransport: DockerTransport, @unchecked Sendable {
    private var existing: Bool
    private let createStatus: Int
    private let deleteStatus: Int
    /// Тесты однопоточные: запросы идут подряд, мьютекс не нужен.
    private(set) var paths: [String] = []

    init(existing: Bool, createStatus: Int = 201, deleteStatus: Int = 204) {
        self.existing = existing
        self.createStatus = createStatus
        self.deleteStatus = deleteStatus
    }

    func send(_ request: DockerRequest) async throws -> DockerResponse {
        paths.append(request.path)
        if request.path == "/networks/create" {
            // Успешное создание делает сеть существующей для следующих запросов.
            if createStatus == 201 || createStatus == 200 || createStatus == 409 {
                existing = true
            }
            return DockerResponse(status: createStatus, body: Data("{}".utf8))
        }
        if request.method == "DELETE" {
            if deleteStatus == 204 || deleteStatus == 200 { existing = false }
            return DockerResponse(status: deleteStatus, body: Data("{}".utf8))
        }
        return existing
            ? DockerResponse(status: 200, body: Data(#"{"Name":"stead-g1a2b"}"#.utf8))
            : DockerResponse(status: 404, body: Data(#"{"message":"network not found"}"#.utf8))
    }
}
