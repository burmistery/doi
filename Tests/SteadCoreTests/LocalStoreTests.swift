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

    func testContainersPersistAndBlockImageRemoval() throws {
        let store = LocalStore(root: root)
        try store.prepare()
        _ = try seedImage(in: store)

        let container = LocalContainer(
            name: "web",
            imageReference: "docker.io/library/nginx:alpine",
            command: ["nginx", "-g", "daemon off;"],
            containerPort: 80,
            hostPort: 8080
        )
        try store.saveContainers([container])

        let loaded = try store.containers()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].name, "web")
        XCTAssertEqual(loaded[0].containerPort, 80)
        XCTAssertEqual(loaded[0].hostPort, 8080)
        XCTAssertEqual(loaded[0].state, .pending)
        XCTAssertTrue(loaded[0].isPending)

        // Образ, занятый контейнером, не удаляем — как Docker.
        XCTAssertThrowsError(try store.removeImage(reference: "nginx:alpine")) { error in
            guard case LocalStoreError.imageInUse = error else {
                return XCTFail("ожидали imageInUse, получили \(error)")
            }
        }
        XCTAssertEqual(try store.images().count, 1)

        // Убрали контейнер — образ удаляется, блобы уходят.
        try store.saveContainers([])
        try store.removeImage(reference: "nginx:alpine")
        XCTAssertEqual(try store.images().count, 0)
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
            containerPort: 6379,
            hostPort: 6380,
            state: .pending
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
        XCTAssertEqual(rows[0].stateLabel, "running")
        XCTAssertEqual(rows[1].localID, "local-2")
        XCTAssertNil(rows[1].dockerID)
        XCTAssertTrue(rows[1].isPending)
        XCTAssertEqual(rows[1].stateLabel, "ждёт Docker")
    }
}
