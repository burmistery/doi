import Foundation
import XCTest
@testable import SteadCore

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class DockerProbeTests: XCTestCase {
    private var socketStreamType: Int32 {
        #if canImport(Darwin)
        return SOCK_STREAM
        #else
        return Int32(SOCK_STREAM.rawValue)
        #endif
    }

    func testPingOnClosedPortIsFalse() {
        XCTAssertFalse(DockerProbe.ping(port: 1, timeout: 0.3))
    }

    func testParseImagesReadsDockerImageListRows() {
        let id1 = "sha256:" + SHA256.hex(Data("stead-test:latest manifest".utf8))
        let id2 = "sha256:" + SHA256.hex(Data("stead-test:latest config".utf8))
        let body = #"""
        [
            {"Id":"\#(id1)","RepoTags":["docker.io/library/stead-test:latest"],"Created":1700000000,"Size":5242880},
            {"Id":"\#(id2)","RepoTags":null,"Created":1700000001,"Size":1024}
        ]
        """#
        let images = DockerProbe.parseImages(body)
        XCTAssertEqual(images?.count, 2)
        XCTAssertEqual(images?.first?.displayName, "docker.io/library/stead-test:latest")
        XCTAssertEqual(images?.first?.sizeBytes, 5_242_880)
        XCTAssertEqual(images?.first?.id, id1)
        XCTAssertEqual(images?.last?.references, [])
        XCTAssertTrue(images?.last?.displayName.contains("<none>") ?? false)
        XCTAssertEqual(DockerProbe.parseImages("[]")?.count, 0)
        XCTAssertNil(DockerProbe.parseImages("not json"))
    }

    func testImageListReadsLiveHttpResponse() throws {
        let imageID = "sha256:" + SHA256.hex(Data("stead-test layer tar".utf8))
        let body = #"[{"Id":"\#(imageID)","RepoTags":["stead-test:latest"],"Created":1700000000,"Size":951305}]"#
        let reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
        let listener = socket(AF_INET, socketStreamType, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(listener, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(listener, 4), 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var actual = sockaddr_in()
        _ = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                getsockname(listener, socketAddress, &length)
            }
        }
        let port = UInt16(bigEndian: actual.sin_port)

        let served = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let client = accept(listener, nil, nil)
            if client >= 0 {
                var buffer = [UInt8](repeating: 0, count: 512)
                _ = read(client, &buffer, buffer.count)
                let bytes = Array(reply.utf8)
                _ = bytes.withUnsafeBytes { write(client, $0.baseAddress, bytes.count) }
                close(client)
            }
            served.signal()
        }

        let images = DockerProbe.imageList(port: port, timeout: 2)
        XCTAssertEqual(images?.count, 1)
        XCTAssertEqual(images?.first?.displayName, "stead-test:latest")
        XCTAssertEqual(images?.first?.sizeBytes, 951_305)
        XCTAssertEqual(images?.first?.id, imageID)
        _ = served.wait(timeout: .now() + 3)
    }

    func testPingSeesDockerAnswer() throws {
        let listener = socket(AF_INET, socketStreamType, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }

        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(listener, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(listener, 4), 0)

        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var actual = sockaddr_in()
        let named = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                getsockname(listener, socketAddress, &length)
            }
        }
        XCTAssertEqual(named, 0)
        let port = UInt16(bigEndian: actual.sin_port)

        let served = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let client = accept(listener, nil, nil)
            if client >= 0 {
                var buffer = [UInt8](repeating: 0, count: 512)
                _ = read(client, &buffer, buffer.count)
                let reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
                _ = reply.withCString { write(client, $0, strlen($0)) }
                close(client)
            }
            served.signal()
        }

        XCTAssertTrue(DockerProbe.ping(port: port, timeout: 2))
        _ = served.wait(timeout: .now() + 3)
    }

    func testPingRejectsNonDockerAnswer() throws {
        let listener = socket(AF_INET, socketStreamType, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(listener, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(listen(listener, 4), 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var actual = sockaddr_in()
        _ = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                getsockname(listener, socketAddress, &length)
            }
        }
        let port = UInt16(bigEndian: actual.sin_port)

        let served = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let client = accept(listener, nil, nil)
            if client >= 0 {
                var buffer = [UInt8](repeating: 0, count: 512)
                _ = read(client, &buffer, buffer.count)
                let reply = "HTTP/1.1 500 Internal Server Error\r\nConnection: close\r\n\r\n"
                _ = reply.withCString { write(client, $0, strlen($0)) }
                close(client)
            }
            served.signal()
        }

        XCTAssertFalse(DockerProbe.ping(port: port, timeout: 2))
        _ = served.wait(timeout: .now() + 3)
    }
}
