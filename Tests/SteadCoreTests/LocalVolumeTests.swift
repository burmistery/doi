import XCTest
import Ext4Kit
import DockerAPIKit
@testable import SteadCore

/// Тома на `data.img` силами iPhone, без гостя и Docker.
final class LocalVolumeTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-volume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func makeDataImage(name: String = "data.img", megabytes: Int = 32) throws -> URL {
        let url = dir.appendingPathComponent(name)
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(megabytes) << 20)
        try handle.close()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "mke2fs", "-q", "-t", "ext4", "-O", "^metadata_csum",
            "-E", "lazy_itable_init=0,lazy_journal_init=0", "-F", url.path
        ]
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let message = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw XCTSkip("mke2fs недоступен: \(message)")
        }
        return url
    }

    func testVolumesCRUDAndRefCounts() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        XCTAssertEqual(try store.listVolumes(), [])

        let created = try store.createVolume(name: "site", labels: ["app": "web"])
        XCTAssertEqual(created.name, "site")
        XCTAssertEqual(created.labels, ["app": "web"])
        XCTAssertEqual(created.mountpoint, "/var/lib/stead/volumes/site")

        let listed = try store.listVolumes(refCounts: ["site": 2])
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed[0].refCount, 2)
        XCTAssertEqual(listed[0].sizeBytes, 0)

        XCTAssertThrowsError(try store.removeVolume(name: "site", refCounts: ["site": 2])) { error in
            XCTAssertTrue((error as? LocalVolumeError)?.description.contains("используется") == true)
        }
        try store.removeVolume(name: "site", force: true, refCounts: ["site": 2])
        XCTAssertEqual(try store.listVolumes(), [])
    }

    func testVolumeRemoveForcedAndMetadata() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        _ = try store.createVolume(name: "data", labels: ["role": "db"])
        try store.removeVolume(name: "data", force: true, refCounts: ["data": 1])
        XCTAssertEqual(try store.listVolumes(), [])
        XCTAssertThrowsError(try store.removeVolume(name: "data")) { error in
            XCTAssertEqual(error as? LocalVolumeError, .notFound("том data не найден"))
        }
    }

    func testFilesReadWriteMkdirMoveDeleteAndPathSafety() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        _ = try store.createVolume(name: "web")

        try store.createDirectory(volume: "web", path: "/etc")
        let written = try store.writeFile(volume: "web", path: "/etc/index.html", data: Data("hi".utf8))
        XCTAssertEqual(written.path, "/etc/index.html")
        XCTAssertEqual(written.sizeBytes, 2)
        XCTAssertEqual(try store.readFile(volume: "web", path: "/etc/index.html"), Data("hi".utf8))

        let listing = try store.listFiles(volume: "web", path: "/")
        XCTAssertEqual(listing.entries.map(\.name), ["etc"])
        XCTAssertTrue(listing.entries[0].isDirectory)
        XCTAssertEqual(listing.sizeBytes, 2)

        let stat = try store.statFile(volume: "web", path: "/etc/index.html")
        XCTAssertFalse(stat.isDirectory)
        XCTAssertEqual(stat.sizeBytes, 2)

        try store.moveOrCopy(volume: "web", from: "/etc/index.html", to: "/index.txt", move: true, overwrite: false)
        XCTAssertEqual(try store.readFile(volume: "web", path: "/index.txt"), Data("hi".utf8))
        XCTAssertThrowsError(try store.readFile(volume: "web", path: "/etc/index.html"))

        try store.deletePath(volume: "web", path: "/etc", recursive: true)
        XCTAssertEqual(try store.listFiles(volume: "web", path: "/").entries.map(\.name), ["index.txt"])

        XCTAssertThrowsError(try store.readFile(volume: "web", path: "/../secret")) { error in
            XCTAssertEqual(
                error as? LocalVolumeError,
                .invalidPath("путь выходит за пределы тома")
            )
        }
        XCTAssertThrowsError(try store.writeFile(volume: "web", path: "/", data: Data())) { error in
            XCTAssertTrue((error as? LocalVolumeError)?.description.contains("корня") == true)
        }
    }

    func testSymlinkInsideVolumeIsRejected() throws {
        let disk = try makeDataImage()
        let store = LocalVolumeStore(disk: disk)
        _ = try store.createVolume(name: "web")
        do {
            let volume = try Ext4Volume(path: disk.path)
            try volume.createSymlink(target: "/etc", at: LocalVolumeStore.volumesRoot + "/web/link")
            try volume.unmount()
        }
        XCTAssertThrowsError(try store.listFiles(volume: "web", path: "/link")) { error in
            XCTAssertTrue((error as? LocalVolumeError)?.description.contains("символические") == true)
        }
        XCTAssertThrowsError(try store.readFile(volume: "web", path: "/link/passwd"))
    }
}
