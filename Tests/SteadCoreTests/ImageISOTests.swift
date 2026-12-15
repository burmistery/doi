// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Сборка `Store/oci.iso` из OCI-расклада: образ собирается потоково,
/// атомарно и не пересобирается, пока набор блобов не изменился.
final class ImageISOTests: XCTestCase {
    private var root: URL!
    private var layout: ImageLayout!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-image-iso-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        layout = ImageLayout(root: root.appendingPathComponent("oci", isDirectory: true))
        try layout.prepare()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func hex(_ character: Character) -> String {
        String(repeating: String(character), count: 64)
    }

    private func seedLayout() throws -> (manifest: String, layer: String) {
        let manifest = hex("a")
        let layer = hex("b")
        let indexPath = layout.indexURL
        let index = """
        {"schemaVersion":2,"manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json",\
        "digest":"sha256:\(manifest)","size":10,"annotations":{\
        "org.opencontainers.image.ref.name":"it-tools:latest"}}]}
        """
        try Data(index.utf8).write(to: indexPath)
        try Data("{\"layers\":1}".utf8).write(to: layout.blobDirectory.appendingPathComponent(manifest))
        try Data((0..<3000).map { UInt8($0 % 251) })
            .write(to: layout.blobDirectory.appendingPathComponent(layer))
        return (manifest, layer)
    }

    func testEmptyLayoutHasNoImage() throws {
        let iso = ImageISO(layout: layout)
        XCTAssertNil(try iso.buildIfNeeded())
        XCTAssertFalse(FileManager.default.fileExists(atPath: iso.isoURL.path))
    }

    func testBuildsPrimaryISOAtomically() throws {
        let (manifest, layer) = try seedLayout()
        let iso = ImageISO(layout: layout)
        let url = try iso.buildIfNeeded()
        XCTAssertEqual(url?.path, iso.isoURL.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url!.path))

        let data = try Data(contentsOf: url!)
        XCTAssertEqual(data.count % 2048, 0)
        XCTAssertEqual(data[16 * 2048], 1) // PVD
        XCTAssertEqual(String(bytes: data[(16 * 2048 + 1)..<(16 * 2048 + 6)], encoding: .ascii), "CD001")
        // Primary-имена ISO 9660: верхний регистр с суффиксом `;1`.
        let bytes = [UInt8](data)
        let text = String(bytes: bytes, encoding: .isoLatin1) ?? ""
        XCTAssertTrue(text.contains("OCI-LAYOUT;1"))
        XCTAssertTrue(text.contains("INDEX.JSON;1"))
        XCTAssertTrue(text.contains(manifest.uppercased() + ";1"))
        XCTAssertTrue(text.contains(layer.uppercased() + ";1"))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: iso.isoURL.deletingLastPathComponent()
                .appendingPathComponent(".oci.iso.\(iso.isoURL.lastPathComponent).tmp").path
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: iso.stampURL.path))
    }

    func testDoesNotRebuildWhenBlobSetUnchanged() throws {
        _ = try seedLayout()
        let iso = ImageISO(layout: layout)
        let first = try iso.buildIfNeeded()!
        let firstData = try Data(contentsOf: first)
        let second = try iso.buildIfNeeded()!
        XCTAssertEqual(second, first)
        XCTAssertEqual(try Data(contentsOf: second), firstData)
    }

    func testRebuildsWhenBlobSetChanges() throws {
        _ = try seedLayout()
        let iso = ImageISO(layout: layout)
        let first = try iso.buildIfNeeded()!
        let firstSize = try Data(contentsOf: first).count

        let extra = hex("c")
        try Data((0..<4096).map { UInt8($0 % 239) })
            .write(to: layout.blobDirectory.appendingPathComponent(extra))
        let rebuilt = try iso.buildIfNeeded()!
        let secondSize = try Data(contentsOf: rebuilt).count
        XCTAssertGreaterThan(secondSize, firstSize)
        let text = String(data: try Data(contentsOf: rebuilt), encoding: .isoLatin1) ?? ""
        XCTAssertTrue(text.contains(extra.uppercased() + ";1"))
    }

    func testRemovesISOWhenLastImageRemoved() throws {
        _ = try seedLayout()
        let iso = ImageISO(layout: layout)
        XCTAssertNotNil(try iso.buildIfNeeded())
        try FileManager.default.removeItem(at: layout.indexURL)
        XCTAssertNil(try iso.buildIfNeeded())
        XCTAssertFalse(FileManager.default.fileExists(atPath: iso.isoURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: iso.stampURL.path))
    }

    /// Постоянный ro-диск `vdc`: пустой ISO-заглушка собирается, даже когда
    /// образов нет, и не перезаписывает готовый образ.
    func testBuildsEmptyPlaceholderISOForFixedDiskTopology() throws {
        let iso = ImageISO(layout: layout)
        XCTAssertNil(try iso.buildIfNeeded())
        let url = try iso.buildPlaceholder()
        XCTAssertEqual(url.path, iso.isoURL.path)
        let data = try Data(contentsOf: url)
        XCTAssertEqual(data.count % 2048, 0)
        XCTAssertEqual(data[16 * 2048], 1)
        XCTAssertEqual(String(bytes: data[(16 * 2048 + 1)..<(16 * 2048 + 6)], encoding: .ascii), "CD001")

        // С реальными образами заглушка не должна затирать готовый ISO.
        _ = try seedLayout()
        let real = try iso.buildIfNeeded()!
        let realData = try Data(contentsOf: real)
        let again = try iso.buildPlaceholder()
        XCTAssertEqual(again, real)
        XCTAssertEqual(try Data(contentsOf: again), realData)
    }

    func testRebuildsMissingISOWithExistingStamp() throws {
        _ = try seedLayout()
        let iso = ImageISO(layout: layout)
        let first = try iso.buildIfNeeded()
        XCTAssertNotNil(first)
        try FileManager.default.removeItem(at: iso.isoURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: iso.stampURL.path))
        let rebuilt = try iso.buildIfNeeded()
        XCTAssertEqual(rebuilt?.path, iso.isoURL.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: iso.isoURL.path))
    }
}
