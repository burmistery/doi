import XCTest
import CodecKit
import Ext4Kit
import OCIKit
import DockerStoreKit
import DockerAPIKit
@testable import SteadCore

/// Хранилище на iPhone и слияние с Docker — без сети и без Docker.
final class LocalStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func seedImage(in store: LocalStore, reference: String = "nginx:alpine") throws -> String {
        let layout = store.layout
        let config = ImageFixtures.configJSON(architecture: "arm64")
        let configDigest = try layout.storeBlob(config)
        let layer = Data(repeating: 0x5A, count: 2048)
        let layerDigest = try layout.storeBlob(layer)
        let manifest = ImageFixtures.manifestJSON(
            config: (configDigest, Int64(config.count)),
            layers: [(layerDigest, Int64(layer.count))]
        )
        let manifestDigest = try layout.storeBlob(manifest)
        var descriptor = ImageFixtures.descriptor(
            reference: reference,
            digest: manifestDigest,
            size: Int64(manifest.count)
        )
        descriptor.annotations?[ImageLayout.downloadedAtAnnotation] = "2026-12-16T10:00:00Z"
        descriptor.annotations?[ImageLayout.registryAnnotation] = "registry-1.docker.io"
        try layout.addImage(descriptor)
        return manifestDigest
    }

    func testImagesReadFromOciLayoutWithoutDocker() throws {
        let store = LocalStore(root: root)
        try store.prepare()
        XCTAssertEqual(try store.images().count, 0)

        let digest = try seedImage(in: store)
        let images = try store.images()
        XCTAssertEqual(images.count, 1)
        XCTAssertEqual(images[0].reference, "nginx:alpine")
        XCTAssertEqual(images[0].digest, digest)
        XCTAssertEqual(images[0].sourceRegistry, "registry-1.docker.io")
        XCTAssertGreaterThan(images[0].sizeBytes, 0)
        XCTAssertEqual(try store.storedReference(matching: "docker.io/library/nginx:alpine"), "nginx:alpine")
    }

    func testContainerEnvironmentParsesAndRejectsMalformedLines() throws {
        XCTAssertEqual(try ContainerEnvironment.parse(""), [])
        XCTAssertEqual(
            try ContainerEnvironment.parse("PASSWORD=***\nGREETING=hello world\nTOKEN=a=b\n\n"),
            ["PASSWORD=***", "GREETING=hello world", "TOKEN=a=b"]
        )
        XCTAssertThrowsError(try ContainerEnvironment.parse("A=1\nBROKEN\n")) { error in
            guard let parse = error as? ContainerEnvironment.ParseError else {
                return XCTFail("ожидали ParseError, получили \(error)")
            }
            XCTAssertEqual(parse.line, 2)
            XCTAssertTrue(parse.description.contains("KEY=value"))
        }
        XCTAssertThrowsError(try ContainerEnvironment.parse("1BAD=x\n")) { error in
            guard let parse = error as? ContainerEnvironment.ParseError else {
                return XCTFail("ожидали ParseError, получили \(error)")
            }
            XCTAssertEqual(parse.line, 1)
            XCTAssertTrue(parse.description.contains("1BAD"))
        }
        XCTAssertThrowsError(try ContainerEnvironment.parse("=value\n"))
    }

    func testContainersPersistAndBlockImageRemoval() throws {
        let store = LocalStore(root: root)
        try store.prepare()
        _ = try seedImage(in: store)

        let container = LocalContainer(
            name: "web",
            imageReference: "docker.io/library/nginx:alpine",
            command: ["nginx", "-g", "daemon off;"],
            environment: ["PASSWORD=***", "GREETING=hello world"],
            ports: [PortMapping(hostPort: 8080, containerPort: 80)]
        )
        try store.saveContainers([container])

        let loaded = try store.containers()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].name, "web")
        XCTAssertEqual(loaded[0].environment, ["PASSWORD=***", "GREETING=hello world"])
        XCTAssertEqual(loaded[0].ports, [PortMapping(hostPort: 8080, containerPort: 80)])
        XCTAssertEqual(loaded[0].state, .pending)
        XCTAssertTrue(loaded[0].isPending)

        // Контейнер, созданный из образа, удалению образа не мешает, а его
        // снапшот остаётся в containerd.
        try store.saveContainers([])
        try store.removeImage(reference: "nginx:alpine")
        XCTAssertEqual(try store.images().count, 0)
    }

    func testImageRemovalKeepsContainer() throws {
        let store = LocalStore(root: root)
        try store.prepare()
        _ = try seedImage(in: store)
        let container = LocalContainer(
            name: "web",
            imageReference: "docker.io/library/nginx:alpine",
            command: ["nginx", "-g", "daemon off;"]
        )
        try store.saveContainers([container])

        try store.removeImage(reference: "nginx:alpine")
        XCTAssertEqual(try store.images().count, 0)
        let containers = try store.containers()
        XCTAssertEqual(containers.count, 1)
        XCTAssertEqual(containers[0].name, "web")
        XCTAssertEqual(containers[0].imageReference, "docker.io/library/nginx:alpine")
    }

    func testReconcileContainersRecreatesMissingInDocker() throws {
        let store = LocalStore(root: root)
        try store.prepare()
        let present = LocalContainer(
            id: "local-a", name: "web", imageReference: "nginx:alpine",
            dockerID: "docker-a", state: .running
        )
        let missing = LocalContainer(
            id: "local-b", name: "cache", imageReference: "redis:7",
            dockerID: "docker-b", state: .running, error: "старая ошибка"
        )
        let exited = LocalContainer(
            id: "local-c", name: "job", imageReference: "alpine:3",
            dockerID: "docker-c", state: .exited
        )
        let pending = LocalContainer(
            id: "local-d", name: "offline", imageReference: "nginx:alpine",
            state: .pending
        )
        try store.saveContainers([present, missing, exited, pending])

        // В восстановленном Docker есть только web; cache и job пропали.
        let result = try store.reconcileContainers(withDockerIDs: ["docker-a"])
        XCTAssertTrue(result.changed)
        let byID = Dictionary(uniqueKeysWithValues: result.containers.map { ($0.id, $0) })
        XCTAssertEqual(byID["local-a"]?.state, .running)
        XCTAssertEqual(byID["local-a"]?.dockerID, "docker-a")
        XCTAssertEqual(byID["local-b"]?.state, .pending)
        XCTAssertNil(byID["local-b"]?.dockerID)
        XCTAssertNil(byID["local-b"]?.error)
        XCTAssertEqual(byID["local-c"]?.state, .pending)
        XCTAssertNil(byID["local-c"]?.dockerID)
        XCTAssertEqual(byID["local-d"]?.state, .pending)

        // Записи сохранены: повторная сверка с тем же Docker ничего не меняет.
        let again = try store.reconcileContainers(withDockerIDs: ["docker-a"])
        XCTAssertFalse(again.changed)
        XCTAssertEqual(try store.containers(), result.containers)
    }

    func testReconcileAdoptsExistingContainerByName() throws {
        let store = LocalStore(root: root)
        try store.prepare()
        let web = LocalContainer(
            id: "local-web", name: "web", imageReference: "nginx:alpine",
            dockerID: "old-web", state: .running
        )
        let cache = LocalContainer(
            id: "local-cache", name: "cache", imageReference: "redis:7",
            state: .pending, error: "старая ошибка"
        )
        let gone = LocalContainer(
            id: "local-gone", name: "gone", imageReference: "alpine:3",
            dockerID: "missing", state: .exited
        )
        try store.saveContainers([web, cache, gone])

        let result = try store.reconcileContainers(
            withDockerIDs: ["new-web", "new-cache"],
            namesByID: ["new-web": ["/web"], "new-cache": ["/cache"]]
        )
        XCTAssertTrue(result.changed)
        let byID = Dictionary(uniqueKeysWithValues: result.containers.map { ($0.id, $0) })
        XCTAssertEqual(byID["local-web"]?.dockerID, "new-web")
        XCTAssertEqual(byID["local-web"]?.state, .running)
        XCTAssertEqual(byID["local-cache"]?.dockerID, "new-cache")
        XCTAssertEqual(byID["local-cache"]?.state, .created)
        XCTAssertNil(byID["local-cache"]?.error)
        XCTAssertNil(byID["local-gone"]?.dockerID)
        XCTAssertEqual(byID["local-gone"]?.state, .pending)

        let again = try store.reconcileContainers(
            withDockerIDs: ["new-web", "new-cache"],
            namesByID: ["new-web": ["/web"], "new-cache": ["/cache"]]
        )
        XCTAssertFalse(again.changed)
    }

    func testPendingDeletesArePersistedAndCleared() throws {
        let store = LocalStore(root: root)
        try store.prepare()
        var pending = try store.pendingDeletes()
        XCTAssertTrue(pending.isEmpty)

        pending.containerIDs = ["abc123"]
        pending.imageReferences = ["nginx:alpine"]
        try store.savePendingDeletes(pending)
        XCTAssertEqual(try store.pendingDeletes(), pending)

        pending.containerIDs = []
        pending.imageReferences = []
        try store.savePendingDeletes(pending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.pendingURL.path))
    }

    func testDockerUrlKeepsImageDigestEncodedOnce() throws {
        let encoded = DockerClient.pathComponent("sha256:abc123")
        let url = try XCTUnwrap(
            DockerURL.make(port: 2375, path: "/images/\(encoded)", query: [:])
        )
        XCTAssertEqual(url.absoluteString, "http://127.0.0.1:2375/images/sha256%3Aabc123")
        XCTAssertFalse(url.absoluteString.contains("%253A"), "двойное кодирование сломает DELETE /images")

        let create = try XCTUnwrap(
            DockerURL.make(
                port: 2375,
                path: "/images/create",
                query: ["fromImage": "nginx:alpine", "platform": "linux/arm64"]
            )
        )
        XCTAssertTrue(create.absoluteString.contains("fromImage=nginx:alpine"))
        XCTAssertTrue(create.absoluteString.contains("platform=linux/arm64"))
    }

    func testContainerShmSizePersists() throws {
        let store = LocalStore(root: root)
        try store.prepare()
        let container = LocalContainer(
            name: "doom",
            imageReference: "kasmweb/doom:1.18.0",
            shmSizeBytes: 512 * 1_048_576,
            ports: [PortMapping(hostPort: 6901, containerPort: 6901)]
        )
        try store.saveContainers([container])
        let loaded = try store.containers()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].shmSizeBytes, 536_870_912)
    }

    func testContainerCommandLineParsesQuotesAndRejectsUnclosedQuotes() throws {
        XCTAssertEqual(try ContainerCommandLine.parse(""), [])
        XCTAssertEqual(try ContainerCommandLine.parse("  httpd   -f  -p 80  "), ["httpd", "-f", "-p", "80"])
        XCTAssertEqual(
            try ContainerCommandLine.parse("--name \"my app\" --msg 'hello world' \"\""),
            ["--name", "my app", "--msg", "hello world", ""]
        )
        XCTAssertEqual(try ContainerCommandLine.parse(#"a\ b c\"d"#), ["a b", "c\"d"])
        XCTAssertEqual(try ContainerCommandLine.parse(#"'a\b'"#), [#"a\b"#])
        XCTAssertThrowsError(try ContainerCommandLine.parse(#"--name "не закрыто"#)) { error in
            guard let parse = error as? ContainerCommandLine.ParseError else {
                return XCTFail("ожидали ParseError, получили \(error)")
            }
            XCTAssertEqual(parse.reason, "незакрытая кавычка")
        }
        XCTAssertThrowsError(try ContainerCommandLine.parse("tail\\")) { error in
            guard let parse = error as? ContainerCommandLine.ParseError else {
                return XCTFail("ожидали ParseError, получили \(error)")
            }
            XCTAssertEqual(parse.reason, "висячий обратный слэш")
        }
    }

    func testContainerArgumentsPersistAndJoinCommand() throws {
        let store = LocalStore(root: root)
        try store.prepare()
        let container = LocalContainer(
            name: "doom",
            imageReference: "kasmweb/doom:1.18.0",
            command: ["/usr/bin/app"],
            arguments: ["-f", "a b", "--port=80"],
            ports: [PortMapping(hostPort: 6901, containerPort: 6901)]
        )
        XCTAssertEqual(container.fullCommand, ["/usr/bin/app", "-f", "a b", "--port=80"])
        try store.saveContainers([container])
        let loaded = try XCTUnwrap(try store.containers().first)
        XCTAssertEqual(loaded.arguments, ["-f", "a b", "--port=80"])
        XCTAssertEqual(loaded.fullCommand, container.fullCommand)
    }

    func testDockerCreateRequestEncodesShmSize() throws {
        let withShm = DockerCreateContainerRequest(
            image: "kasmweb/doom:1.18.0",
            hostConfig: .init(restartPolicy: .init(name: "unless-stopped"), shmSize: 536_870_912)
        )
        let data = try JSONEncoder().encode(withShm)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hostConfig = try XCTUnwrap(json["HostConfig"] as? [String: Any])
        XCTAssertEqual((hostConfig["ShmSize"] as? NSNumber)?.int64Value, 536_870_912)

        let withoutShm = DockerCreateContainerRequest(
            image: "nginx:alpine",
            hostConfig: .init(restartPolicy: .init(name: "unless-stopped"))
        )
        let plain = try JSONEncoder().encode(withoutShm)
        let plainJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any])
        let plainHost = try XCTUnwrap(plainJSON["HostConfig"] as? [String: Any])
        XCTAssertNil(plainHost["ShmSize"])
    }

    func testCatalogMergePrefersStoreAndAdoptsDockerContainer() {
        let stored = StoredImage(
            reference: "nginx:alpine",
            digest: "sha256:" + String(repeating: "a", count: 64),
            sizeBytes: 10_000,
            platform: "linux/arm64",
            downloadedAt: Date(timeIntervalSince1970: 0),
            sourceRegistry: "registry-1.docker.io"
        )
        let dockerImage = DockerImage(
            references: ["docker.io/library/nginx:alpine"],
            id: "sha256:docker",
            sizeBytes: 10_000
        )
        let images = CatalogMerge.images(stored: [stored], docker: [dockerImage], dockerKnown: true)
        XCTAssertEqual(images.count, 1)
        XCTAssertTrue(images[0].inStore)
        XCTAssertTrue(images[0].inDocker)
        XCTAssertEqual(images[0].dockerID, "sha256:docker")
        XCTAssertEqual(images[0].reference, "nginx:alpine")

        let local = LocalContainer(
            id: "local-1",
            name: "web",
            imageReference: "nginx:alpine",
            dockerID: "cid1",
            state: .running
        )
        let pending = LocalContainer(
            id: "local-2",
            name: "offline",
            imageReference: "redis:7",
            state: .pending,
            ports: [PortMapping(hostPort: 6380, containerPort: 6379)]
        )
        let dockerContainer = DockerContainer(
            id: "cid1",
            names: ["/web"],
            image: "nginx:alpine",
            state: "running",
            status: "Up 1 minute",
            ports: [DockerPort(privatePort: 80, publicPort: 8080, type: "tcp")]
        )
        let rows = CatalogMerge.containers(
            local: [local, pending],
            docker: [dockerContainer],
            dockerKnown: true
        )
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].localID, "local-1")
        XCTAssertEqual(rows[0].dockerID, "cid1")
        XCTAssertFalse(rows[0].isPending)
        XCTAssertTrue(rows[0].isRunning)
        XCTAssertEqual(rows[0].stateLabel, "running")
        XCTAssertEqual(rows[1].localID, "local-2")
        XCTAssertNil(rows[1].dockerID)
        XCTAssertTrue(rows[1].isPending)
        XCTAssertFalse(rows[1].isRunning)
        XCTAssertEqual(rows[1].stateLabel, "ждёт Docker")
    }

    func testCatalogMergeIgnoresLocalRunningWhenDockerIsKnownAndMissing() {
        let staleRunning = LocalContainer(
            id: "local-running",
            name: "web",
            imageReference: "nginx:alpine",
            dockerID: "gone-cid",
            state: .running
        )
        let pending = LocalContainer(
            id: "local-pending",
            name: "offline",
            imageReference: "redis:7",
            state: .pending
        )
        let other = DockerContainer(
            id: "other-cid",
            names: ["/other"],
            image: "alpine:3",
            state: "running",
            status: "Up 1 minute",
            ports: []
        )
        let rows = CatalogMerge.containers(
            local: [staleRunning, pending],
            docker: [other],
            dockerKnown: true
        )
        let rowByID = Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            row.localID.map { ($0, row) }
        })
        let runningRow = rowByID["local-running"]
        XCTAssertEqual(runningRow?.stateLabel, "exited")
        XCTAssertEqual(runningRow?.isRunning, false)
        XCTAssertNil(runningRow?.dockerID, "устаревший dockerID не должен вести запуск в несуществующий контейнер")
        let pendingRow = rowByID["local-pending"]
        XCTAssertEqual(pendingRow?.stateLabel, "ждёт Docker")
        XCTAssertEqual(pendingRow?.isRunning, false)
        XCTAssertEqual(pendingRow?.isPending, true)

        // Контроль: совпадение с живым Docker снова делает контейнер running.
        let matched = CatalogMerge.containers(
            local: [staleRunning],
            docker: [
                DockerContainer(
                    id: "live-cid",
                    names: ["/web"],
                    image: "nginx:alpine",
                    state: "running",
                    status: "Up 2 seconds",
                    ports: []
                )
            ],
            dockerKnown: true
        )
        XCTAssertEqual(matched.count, 1)
        XCTAssertEqual(matched[0].dockerID, "live-cid")
        XCTAssertEqual(matched[0].stateLabel, "running")
        XCTAssertTrue(matched[0].isRunning)
    }

    func testCatalogMergeMatchesStaleDockerIDByName() {
        let local = LocalContainer(
            id: "local-1",
            name: "web",
            imageReference: "nginx:alpine",
            dockerID: "old-id",
            state: .exited
        )
        let dockerContainer = DockerContainer(
            id: "new-id",
            names: ["/web"],
            image: "nginx:alpine",
            state: "running",
            status: "Up 2 seconds",
            ports: []
        )
        let rows = CatalogMerge.containers(
            local: [local],
            docker: [dockerContainer],
            dockerKnown: true
        )
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].localID, "local-1")
        XCTAssertEqual(rows[0].dockerID, "new-id")
        XCTAssertEqual(rows[0].stateLabel, "running")
        XCTAssertTrue(rows[0].isRunning)
    }

    func testMarkRunningContainersStoppedNormalizesOnlyRunning() throws {
        let store = LocalStore(root: root)
        try store.prepare()
        let running = LocalContainer(
            id: "running", name: "web", imageReference: "nginx:alpine",
            dockerID: "docker-1", state: .running
        )
        let created = LocalContainer(
            id: "created", name: "new", imageReference: "redis:7",
            dockerID: "docker-2", state: .created
        )
        let exited = LocalContainer(
            id: "exited", name: "old", imageReference: "alpine:3",
            dockerID: "docker-3", state: .exited
        )
        let pending = LocalContainer(
            id: "pending", name: "offline", imageReference: "nginx:alpine",
            state: .pending
        )
        try store.saveContainers([running, created, exited, pending])

        let first = try store.markRunningContainersStopped()
        XCTAssertTrue(first.changed)
        let byID = Dictionary(uniqueKeysWithValues: first.containers.map { ($0.id, $0) })
        XCTAssertEqual(byID["running"]?.state, .exited)
        XCTAssertEqual(byID["running"]?.dockerID, "docker-1")
        XCTAssertEqual(byID["created"]?.state, .created)
        XCTAssertEqual(byID["exited"]?.state, .exited)
        XCTAssertEqual(byID["pending"]?.state, .pending)
        XCTAssertEqual(try store.containers(), first.containers)

        // Повторный вызов ничего не меняет и не перезаписывает файл.
        let second = try store.markRunningContainersStopped()
        XCTAssertFalse(second.changed)
        XCTAssertEqual(second.containers, first.containers)
    }

    func testCreatedStateRoundTripsAndUnknownDockerIsIgnored() throws {
        let store = LocalStore(root: root)
        try store.prepare()
        let local = LocalContainer(
            id: "local-1",
            name: "web",
            imageReference: "nginx:alpine",
            dockerID: "cid1",
            state: .created
        )
        try store.saveContainers([local])
        XCTAssertEqual(try store.containers().first?.state, .created)

        let dockerContainer = DockerContainer(
            id: "cid1",
            names: ["/web"],
            image: "nginx:alpine",
            state: "running",
            status: "Up 1 minute",
            ports: []
        )
        // Docker выключен (список неизвестен): строка берёт локальное состояние,
        // поэтому остановленный контейнер не выглядит запущенным.
        let offlineRows = CatalogMerge.containers(
            local: [local],
            docker: [dockerContainer],
            dockerKnown: false
        )
        XCTAssertEqual(offlineRows.count, 1)
        XCTAssertEqual(offlineRows[0].stateLabel, "created")
        XCTAssertFalse(offlineRows[0].isRunning)

        let liveRows = CatalogMerge.containers(
            local: [local],
            docker: [dockerContainer],
            dockerKnown: true
        )
        XCTAssertEqual(liveRows.count, 1)
        XCTAssertEqual(liveRows[0].stateLabel, "running")
        XCTAssertTrue(liveRows[0].isRunning)
    }

    func testLocalContainerDefaults() {
        let container = LocalContainer(name: "demo", imageReference: "alpine")
        XCTAssertFalse(container.lanAccess, "доступ из локальной сети по умолчанию выключен")
        XCTAssertEqual(container.restartPolicy.mode, .no)
        XCTAssertEqual(container.ports, [])
        XCTAssertEqual(container.mounts, [])
        XCTAssertEqual(container.user, "")
        XCTAssertFalse(container.privileged)
        XCTAssertEqual(container.logConfig.driver, "json-file")
    }
}
