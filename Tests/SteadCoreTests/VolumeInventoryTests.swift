// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Папки с данными: происхождение, читаемые имена, привязка к контейнеру.
/// Карточка `t_68dbd0bf`: в «Данных» появился том `d1fe33…`, которого человек не
/// создавал, и по списку нельзя было понять, откуда он взялся.
final class VolumeInventoryTests: XCTestCase {
    /// Текст сообщения ядра по-русски: ядро отдаёт ключ и аргументы, слова
    /// выбирает приложение. Тест держит формулировку — здесь, а не в коде.
    private func ru(_ message: LocalizedMessage?) -> String? {
        guard let message else { return nil }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    private let anonymousName = String(repeating: "d1fe33", count: 10) + "abcd"

    // MARK: - Анонимные имена

    func testDockerHashIsAnonymous() {
        XCTAssertEqual(anonymousName.count, 64)
        XCTAssertTrue(VolumeNaming.isAnonymous(anonymousName))
        XCTAssertTrue(VolumeNaming.isAnonymous("d1fe33aabbcc"))
    }

    func testReadableNamesAreNotAnonymous() {
        XCTAssertFalse(VolumeNaming.isAnonymous("memos-data-a1b2"))
        XCTAssertFalse(VolumeNaming.isAnonymous("data"))
        XCTAssertFalse(VolumeNaming.isAnonymous("pg-var-lib-postgresql-7c1d"))
        // Короткий hex — имя, которое человек мог задать сам: не прячем.
        XCTAssertFalse(VolumeNaming.isAnonymous("d1fe33"))
        XCTAssertFalse(VolumeNaming.isAnonymous(""))
    }

    // MARK: - Читаемые имена автоматических папок

    func testAutomaticNameUsesContainerAndMountPoint() {
        XCTAssertEqual(
            VolumeNaming.automaticName(container: "memos", destination: "/data", id4: "a1b2"),
            "memos-data-a1b2"
        )
        XCTAssertEqual(
            VolumeNaming.automaticName(container: "memos", destination: "/var/opt/memos", id4: "3f9c"),
            "memos-var-opt-memos-3f9c"
        )
    }

    func testAutomaticNameIsDockerSafe() {
        let name = VolumeNaming.automaticName(container: "Мой Сервис", destination: "/данные", id4: "ab12")
        XCTAssertFalse(name.isEmpty)
        XCTAssertFalse(name.contains(" "))
        XCTAssertTrue(name.unicodeScalars.allSatisfy { $0.isASCII })
        XCTAssertTrue(name.hasSuffix("-ab12"))
    }

    func testAutomaticNameFitsDockerLimit() {
        let long = String(repeating: "verylongcontainername", count: 20)
        let name = VolumeNaming.automaticName(container: long, destination: "/deep/path", id4: "ffff")
        XCTAssertLessThanOrEqual(name.count, VolumeNaming.maxLength)
    }

    // MARK: - Список «Данные»

    func testAnonymousVolumeNeverInMainList() {
        let inventory = VolumeInventory.build(
            volumes: [
                VolumeSummary(name: anonymousName),
                VolumeSummary(name: "data", labels: [VolumeLabels.origin: VolumeLabels.originUser]),
            ],
            containers: []
        )
        XCTAssertEqual(inventory.named.map(\.volume.name), ["data"])
        XCTAssertEqual(inventory.unnamed.map(\.volume.name), [anonymousName])
        XCTAssertEqual(ru(inventory.unnamed.first?.title), "Папка без имени")
        XCTAssertEqual(ru(inventory.unnamed.first?.originText), "создана Docker без имени")
    }

    func testAutomaticVolumeNamesItsContainer() {
        let volume = VolumeSummary(
            name: "memos-data-a1b2",
            labels: VolumePlan.labels(serviceID: "svc-1", container: "memos", destination: "/data")
        )
        let container = ContainerSummary(
            id: "c1",
            names: ["/memos"],
            image: "neosmemo/memos:stable",
            state: .running,
            mounts: [ContainerMount(type: "volume", name: "memos-data-a1b2", destination: "/data")]
        )
        let inventory = VolumeInventory.build(volumes: [volume], containers: [container])
        XCTAssertEqual(inventory.named.count, 1)
        XCTAssertEqual(inventory.named.first?.origin, .automatic(owner: "memos"))
        XCTAssertEqual(ru(inventory.named.first?.originText), "создана автоматически для memos")
        XCTAssertTrue(inventory.unnamed.isEmpty)
    }

    func testAutomaticVolumeStaysOwnedWhileServiceExists() {
        let volume = VolumeSummary(
            name: "memos-data-a1b2",
            labels: VolumePlan.labels(serviceID: "svc-1", container: "memos", destination: "/data")
        )
        let inventory = VolumeInventory.build(
            volumes: [volume],
            containers: [],
            services: [VolumeServiceOwner(id: "svc-1", title: "Memos")]
        )
        XCTAssertEqual(inventory.named.first?.origin, .automatic(owner: "memos"))
        XCTAssertTrue(inventory.unnamed.isEmpty)
    }

    func testAutomaticVolumeBecomesLeftoverAfterContainerDeletion() {
        let volume = VolumeSummary(
            name: "memos-data-a1b2",
            labels: VolumePlan.labels(serviceID: "svc-1", container: "memos", destination: "/data")
        )
        let inventory = VolumeInventory.build(volumes: [volume], containers: [], services: [])
        XCTAssertTrue(inventory.named.isEmpty)
        XCTAssertEqual(inventory.unnamed.count, 1)
        XCTAssertEqual(
            ru(inventory.unnamed.first?.originText),
            "осталась после удаления контейнера memos"
        )
    }

    func testUserVolumeIsNotTouched() {
        let volume = VolumeSummary(
            name: "mine",
            labels: [VolumeLabels.origin: VolumeLabels.originUser]
        )
        let container = ContainerSummary(
            id: "c1",
            names: ["/web"],
            image: "nginx:alpine",
            state: .running,
            mounts: [ContainerMount(type: "volume", name: "mine", destination: "/usr/share/nginx/html")]
        )
        let inventory = VolumeInventory.build(volumes: [volume], containers: [container])
        XCTAssertEqual(inventory.named.first?.origin, .user)
        XCTAssertEqual(ru(inventory.named.first?.originText), "создана вами · используется в web")
    }

    func testUnlabelledReadableVolumeCountsAsUserVolume() {
        // Папки, созданные прошлыми версиями (без меток), не превращаются в
        // «мусор»: имя у них читаемое, хозяин — человек.
        let inventory = VolumeInventory.build(volumes: [VolumeSummary(name: "shop-data")], containers: [])
        XCTAssertEqual(inventory.named.first?.origin, .user)
        XCTAssertEqual(ru(inventory.named.first?.originText), "создана вами")
    }

    func testBindMountsDoNotClaimVolumes() {
        let container = ContainerSummary(
            id: "c1",
            names: ["/web"],
            image: "nginx:alpine",
            state: .running,
            mounts: [ContainerMount(type: "bind", name: nil, destination: "/srv")]
        )
        let inventory = VolumeInventory.build(volumes: [VolumeSummary(name: "mine")], containers: [container])
        XCTAssertEqual(inventory.named.first?.owners, [])
    }

    func testSizeIsShown() {
        let inventory = VolumeInventory.build(
            volumes: [VolumeSummary(name: "mine", labels: [VolumeLabels.origin: VolumeLabels.originUser])],
            containers: [],
            sizes: ["mine": 12_400_000]
        )
        XCTAssertEqual(ru(inventory.named.first?.sizeText), "12 МБ")
    }

    func testSizeTextSpeaksInUnits() {
        XCTAssertEqual(ru(VolumeSizeText.format(nil)), "размер неизвестен")
        XCTAssertEqual(ru(VolumeSizeText.format(0)), "пусто")
        XCTAssertEqual(ru(VolumeSizeText.format(400_000)), "меньше 1 МБ")
        XCTAssertEqual(ru(VolumeSizeText.format(1_500_000_000)), "1.5 ГБ")
    }

    // MARK: - План автоматических папок

    func testDestinationParsing() {
        XCTAssertEqual(VolumePlan.destination(of: "data:/data"), "/data")
        XCTAssertEqual(VolumePlan.destination(of: "/host/path:/var/lib/db"), "/var/lib/db")
        XCTAssertEqual(VolumePlan.destination(of: "data:/data:ro"), "/data")
        XCTAssertNil(VolumePlan.destination(of: "data"))
        XCTAssertNil(VolumePlan.destination(of: "data:relative"))
    }

    func testExistingVolumeIsFoundByServiceAndMount() {
        let mine = VolumeSummary(
            name: "memos-data-a1b2",
            labels: VolumePlan.labels(serviceID: "svc-1", container: "memos", destination: "/data")
        )
        let other = VolumeSummary(
            name: "memos-data-ffff",
            labels: VolumePlan.labels(serviceID: "svc-2", container: "memos2", destination: "/data")
        )
        XCTAssertEqual(
            VolumePlan.existingVolume(for: "svc-1", destination: "/data", in: [mine, other])?.name,
            "memos-data-a1b2"
        )
        XCTAssertNil(VolumePlan.existingVolume(for: "svc-3", destination: "/data", in: [mine, other]))
    }

    // MARK: - Разбор ответов демона

    func testContainerListDecodesMounts() async throws {
        let json = """
        [{"Id":"abc123","Names":["/memos"],"Image":"memos:stable","State":"running",
          "Mounts":[{"Type":"volume","Name":"memos-data-a1b2","Destination":"/data"},
                    {"Type":"bind","Source":"/tmp/x","Destination":"/srv"}]}]
        """
        let request = DockerRequest(method: "GET", path: "/containers/json", query: ["all": "1"], deadline: DockerCallLimits.list)
        let transport = VolumeFakeTransport(
            responses: [request: DockerResponse(status: 200, body: Data(json.utf8))]
        )
        let client = DockerClient(transport: transport)
        let containers = try await client.listContainers()
        XCTAssertEqual(containers.first?.mounts.count, 2)
        XCTAssertEqual(containers.first?.mounts.first?.name, "memos-data-a1b2")
        XCTAssertEqual(containers.first?.mounts.first?.destination, "/data")
        XCTAssertNil(containers.first?.mounts.last?.name)
    }

    func testVolumeUsageReadsSizesFromSystemDf() async throws {
        let json = """
        {"LayersSize":0,"Images":[],"Containers":[],
         "Volumes":[{"Name":"memos-data-a1b2","Driver":"local",
                     "UsageData":{"Size":2048000,"RefCount":1}}]}
        """
        let request = DockerRequest(method: "GET", path: "/system/df", deadline: DockerCallLimits.list)
        let transport = VolumeFakeTransport(
            responses: [request: DockerResponse(status: 200, body: Data(json.utf8))]
        )
        let client = DockerClient(transport: transport)
        let sizes = try await client.volumeUsage()
        XCTAssertEqual(sizes, ["memos-data-a1b2": 2_048_000])
    }

    func testCreateVolumeSendsOriginLabels() async throws {
        let recorder = VolumeFakeTransport(responses: [:], volumeBody: #"{"Name":"mine","Labels":{"stead.origin":"user"}}"#)
        let client = DockerClient(transport: recorder)
        _ = try await client.createVolume(name: "mine", labels: [VolumeLabels.origin: VolumeLabels.originUser])
        let sent = try XCTUnwrap(recorder.requests.last)
        XCTAssertEqual(sent.path, "/volumes/create")
        let body = try XCTUnwrap(sent.body)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["Name"] as? String, "mine")
        XCTAssertEqual((json["Labels"] as? [String: String])?[VolumeLabels.origin], VolumeLabels.originUser)
    }

    func testImageVolumesComeFromInspect() async throws {
        let json = """
        {"Id":"sha256:1","Config":{"Volumes":{"/var/opt/memos":{},"/data":{}}}}
        """
        let request = DockerRequest(method: "GET", path: "/images/memos:stable/json", deadline: DockerCallLimits.inspect)
        let transport = VolumeFakeTransport(
            responses: [request: DockerResponse(status: 200, body: Data(json.utf8))]
        )
        let client = DockerClient(transport: transport)
        let paths = try await client.imageVolumes(reference: "memos:stable")
        XCTAssertEqual(paths, ["/data", "/var/opt/memos"])
    }

    func testImageWithoutVolumesGivesEmptyList() {
        let json = Data(#"{"Config":{"Volumes":null}}"#.utf8)
        XCTAssertEqual(ImageInspect.volumes(from: json), [])
        XCTAssertEqual(ImageInspect.volumes(from: Data("not json".utf8)), [])
    }
}

private final class VolumeFakeTransport: DockerTransport, @unchecked Sendable {
    private let responses: [DockerRequest: DockerResponse]
    private let volumeBody: String
    /// Тесты этого файла однопоточные: запросы идут подряд, мьютекс не нужен.
    private(set) var requests: [DockerRequest] = []

    init(responses: [DockerRequest: DockerResponse], volumeBody: String = "{}") {
        self.responses = responses
        self.volumeBody = volumeBody
    }

    func send(_ request: DockerRequest) async throws -> DockerResponse {
        requests.append(request)
        if request.path == "/volumes/create" {
            return DockerResponse(status: 201, body: Data(volumeBody.utf8))
        }
        guard let response = responses[request] else {
            return DockerResponse(status: 404, body: Data("not found".utf8))
        }
        return response
    }
}

/// Усыновление папок, которые Docker создал сам: у них остаётся хеш, но
/// человек видит читаемое имя, а контейнер при пересоздании mounts тот же том.
final class VolumeAdoptionTests: XCTestCase {
    /// Текст сообщения ядра по-русски — как в соседнем классе файла.
    private func ru(_ message: LocalizedMessage?) -> String? {
        guard let message else { return nil }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }
    private let anon = String(repeating: "ab12cd", count: 10) + "ffff"

    func testDisplayNameIsReadable() {
        XCTAssertEqual(VolumeNaming.displayName(container: "memos", destination: "/data"), "memos-data")
        XCTAssertEqual(
            VolumeNaming.displayName(container: "memos", destination: "/var/opt/memos"),
            "memos-data"
        )
        XCTAssertEqual(
            VolumeNaming.displayName(container: "nginx", destination: "/usr/share/nginx/html"),
            "nginx-html"
        )
        XCTAssertEqual(
            VolumeNaming.displayName(container: "db", destination: "/var/lib/postgresql/data"),
            "db-data"
        )
    }

    func testAnonymousVolumeOfLiveContainerIsShownWithOwner() {
        let container = ContainerSummary(
            id: "c1",
            names: ["/memos"],
            image: "memos:stable",
            state: .running,
            mounts: [ContainerMount(type: "volume", name: anon, destination: "/var/opt/memos")]
        )
        let inventory = VolumeInventory.build(volumes: [VolumeSummary(name: anon)], containers: [container])
        XCTAssertEqual(inventory.named.count, 1)
        XCTAssertEqual(ru(inventory.named.first?.title), "Папка контейнера memos")
        XCTAssertEqual(inventory.named.first?.originText, LocalizedMessage("volume.origin.automatic.owner", .text("memos")))
        XCTAssertFalse(ru(inventory.named.first?.title)?.contains("ab12cd") ?? true)
    }

    func testAnonymousVolumeIsAdopted() {
        let volumes = [VolumeSummary(name: anon)]
        let mounts = [ContainerMount(type: "volume", name: anon, destination: "/var/opt/memos")]
        let adopted = VolumePlan.adoptions(
            serviceID: "svc",
            containerName: "memos",
            specVolumes: [],
            mounts: mounts,
            volumes: volumes,
            existing: []
        )
        XCTAssertEqual(adopted.count, 1)
        XCTAssertEqual(adopted.first?.displayName, "memos-data")
        XCTAssertEqual(adopted.first?.dockerName, anon)
        XCTAssertEqual(adopted.first?.destination, "/var/opt/memos")
    }

    func testAdoptionSkipsCoveredAndForeignVolumes() {
        let mounts = [
            ContainerMount(type: "volume", name: "mine", destination: "/data"),
            ContainerMount(type: "volume", name: "foreign", destination: "/other"),
            ContainerMount(type: "bind", name: nil, destination: "/srv"),
        ]
        let adopted = VolumePlan.adoptions(
            serviceID: "svc",
            containerName: "web",
            specVolumes: ["mine:/data"],
            mounts: mounts,
            volumes: [VolumeSummary(name: "foreign", labels: [VolumeLabels.origin: VolumeLabels.originUser])],
            existing: []
        )
        XCTAssertTrue(adopted.isEmpty)
    }

    func testAdoptionIsStableAcrossRuns() {
        let mounts = [ContainerMount(type: "volume", name: anon, destination: "/data")]
        let first = VolumePlan.adoptions(
            serviceID: "svc", containerName: "memos", specVolumes: [],
            mounts: mounts, volumes: [VolumeSummary(name: anon)], existing: []
        )
        let second = VolumePlan.adoptions(
            serviceID: "svc", containerName: "memos", specVolumes: [],
            mounts: mounts, volumes: [VolumeSummary(name: anon)], existing: first
        )
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(second.isEmpty, "повторный запуск не усыновляет ту же папку заново")
    }

    func testOurAutomaticVolumeIsAdoptedToo() {
        let volume = VolumeSummary(
            name: "memos-var-opt-memos-ab12",
            labels: VolumePlan.labels(serviceID: "svc", container: "memos", destination: "/var/opt/memos")
        )
        let mounts = [ContainerMount(type: "volume", name: volume.name, destination: "/var/opt/memos")]
        let adopted = VolumePlan.adoptions(
            serviceID: "svc", containerName: "memos", specVolumes: [],
            mounts: mounts, volumes: [volume], existing: []
        )
        XCTAssertEqual(adopted.first?.displayName, "memos-data")
    }

    func testBindsUseRealVolumeName() {
        let adopted = [AdoptedVolume(displayName: "memos-data", dockerName: anon, destination: "/var/opt/memos")]
        let binds = VolumePlan.binds(spec: ["mine:/data"], adopted: adopted)
        XCTAssertEqual(binds, ["mine:/data", "\(anon):/var/opt/memos"])
    }

    func testBindsDoNotDuplicateCoveredPath() {
        let adopted = [AdoptedVolume(displayName: "memos-data", dockerName: anon, destination: "/data")]
        XCTAssertEqual(VolumePlan.binds(spec: ["mine:/data"], adopted: adopted), ["mine:/data"])
    }
}
