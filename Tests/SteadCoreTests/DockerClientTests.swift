import XCTest
@testable import SteadCore

final class DockerClientTests: XCTestCase {
    final class FakeTransport: DockerTransport, @unchecked Sendable {
        var requests: [DockerRequest] = []
        var responses: [DockerResponse] = []
        var streamChunks: [Data] = []
        var streamStatus = 200
        var sendError: Error?

        func send(_ request: DockerRequest) async throws -> DockerResponse {
            requests.append(request)
            if let sendError { throw sendError }
            guard !responses.isEmpty else { return DockerResponse(status: 500, body: Data()) }
            return responses.removeFirst()
        }

        func stream(
            _ request: DockerRequest,
            onChunk: @escaping @Sendable (Data) -> Void
        ) async throws -> DockerResponse {
            requests.append(request)
            if let sendError { throw sendError }
            var body = Data()
            for chunk in streamChunks {
                body.append(chunk)
                onChunk(chunk)
            }
            return DockerResponse(status: streamStatus, body: body)
        }
    }

    func testSplitReference() {
        XCTAssertEqual(DockerClient.splitReference("alpine").repository, "alpine")
        XCTAssertEqual(DockerClient.splitReference("alpine").tag, "latest")
        XCTAssertEqual(DockerClient.splitReference("alpine:3.20").tag, "3.20")
        XCTAssertEqual(DockerClient.splitReference("nginx:alpine").repository, "nginx")
        XCTAssertEqual(DockerClient.splitReference("registry:5000/app").repository, "registry:5000/app")
        XCTAssertEqual(DockerClient.splitReference("registry:5000/app").tag, "latest")
        XCTAssertEqual(DockerClient.splitReference("docker.io/library/alpine:3.20").tag, "3.20")
    }

    func testListImagesAndContainers() async throws {
        let transport = FakeTransport()
        transport.responses = [
            DockerResponse(status: 200, body: Data("""
            [{"Id":"sha256:abc","RepoTags":["alpine:3.20"],"Size":12345,"Created":100}]
            """.utf8)),
            DockerResponse(status: 200, body: Data("""
            [{"Id":"cid123","Names":["/demo"],"Image":"alpine:3.20","State":"running",
              "Status":"Up 3 seconds","Ports":[{"PrivatePort":80,"PublicPort":8080,"Type":"tcp"}]}]
            """.utf8)),
        ]
        let client = DockerClient(transport: transport)
        let images = try await client.listImages()
        XCTAssertEqual(images.count, 1)
        XCTAssertEqual(images[0].displayName, "alpine:3.20")
        XCTAssertEqual(images[0].sizeBytes, 12345)
        let containers = try await client.listContainers()
        XCTAssertEqual(containers.count, 1)
        XCTAssertEqual(containers[0].displayName, "demo")
        XCTAssertTrue(containers[0].isRunning)
        XCTAssertEqual(containers[0].publicPorts, [8080])
        XCTAssertEqual(containers[0].portSummary, "8080→80/tcp")
        XCTAssertEqual(transport.requests[1].query["all"], "1")
    }

    func testCreateRequestEncodesPortsAndRestartPolicy() throws {
        let request = DockerCreateContainerRequest(
            image: "nginx:alpine",
            cmd: ["nginx", "-g", "daemon off;"],
            exposedPorts: ["80/tcp": [:]],
            hostConfig: .init(
                portBindings: ["80/tcp": [.init(hostPort: "8080")]],
                restartPolicy: .init(name: "unless-stopped")
            )
        )
        let data = try JSONEncoder().encode(request)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["Image"] as? String, "nginx:alpine")
        XCTAssertEqual(object["Cmd"] as? [String], ["nginx", "-g", "daemon off;"])
        let host = try XCTUnwrap(object["HostConfig"] as? [String: Any])
        let bindings = try XCTUnwrap(host["PortBindings"] as? [String: Any])
        let list = try XCTUnwrap(bindings["80/tcp"] as? [[String: Any]])
        XCTAssertEqual(list.first?["HostIp"] as? String, "0.0.0.0")
        XCTAssertEqual(list.first?["HostPort"] as? String, "8080")
        let restart = try XCTUnwrap(host["RestartPolicy"] as? [String: Any])
        XCTAssertEqual(restart["Name"] as? String, "unless-stopped")
        let exposed = try XCTUnwrap(object["ExposedPorts"] as? [String: Any])
        XCTAssertNotNil(exposed["80/tcp"])
    }

    func testPullStreamsProgressAndDropsEmptyImage() async throws {
        let transport = FakeTransport()
        transport.streamChunks = [
            Data("""
            {"status":"Pulling from library/alpine","id":"3.20"}
            {"status":"Downloading","progressDetail":{"current":512,"total":1024},"id":"layer1"}

            """.utf8),
            Data("""
            {"status":"Pull complete","progressDetail":{},"id":"layer1"}

            """.utf8),
        ]
        let client = DockerClient(transport: transport)
        let recorder = ProgressRecorder()
        try await client.pullImage(reference: "alpine:3.20") { update in
            recorder.append(update)
        }
        XCTAssertEqual(transport.requests.count, 1)
        let request = transport.requests[0]
        XCTAssertEqual(request.path, "/images/create")
        XCTAssertEqual(request.query["fromImage"], "alpine")
        XCTAssertEqual(request.query["tag"], "3.20")
        XCTAssertEqual(request.query["platform"], "linux/arm64")
        XCTAssertTrue(recorder.values.contains { $0.fraction > 0.4 })
        XCTAssertEqual(recorder.values.last?.layersDone, 1)
    }

    func testPullStreamErrorIsReported() async {
        let transport = FakeTransport()
        transport.streamChunks = [Data("""
        {"errorDetail":{"message":"manifest unknown"},"error":"manifest unknown"}
        """.utf8)]
        let client = DockerClient(transport: transport)
        do {
            try await client.pullImage(reference: "bad:image") { _ in }
            XCTFail("ожидалась ошибка")
        } catch {
            XCTAssertTrue(String(describing: error).contains("manifest unknown"))
        }
    }

    func testRemoveImageUsesDockerPath() async throws {
        let transport = FakeTransport()
        transport.responses = [DockerResponse(status: 200, body: Data("[]".utf8))]
        let client = DockerClient(transport: transport)
        try await client.removeImage(id: "sha256:abcd")
        XCTAssertEqual(transport.requests[0].method, "DELETE")
        XCTAssertEqual(transport.requests[0].path, "/images/sha256%3Aabcd")
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [DockerPullProgress] = []

    func append(_ value: DockerPullProgress) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }

    var values: [DockerPullProgress] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
