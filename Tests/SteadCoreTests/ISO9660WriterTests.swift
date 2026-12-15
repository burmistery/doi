// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Минимальный писатель ISO 9660: сигнатуры PVD/terminator и чтение
/// содержимого обратно по каталогам (без внешних утилит).
final class ISO9660WriterTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-iso-writer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func digest(_ character: Character) -> String {
        String(repeating: String(character), count: 64)
    }

    func testWritesPVDTerminatorAndReadsFilesBack() throws {
        let index = Data(#"{"manifests":[]}"#.utf8)
        let layout = Data(#"{"imageLayoutVersion":"1.0.0"}"#.utf8)
        let shortBlob = Data((0..<1234).map { UInt8($0 % 251) })
        let longBlob = Data((0..<5000).map { UInt8(($0 * 7) % 253) })

        let sources: [(path: String, data: Data)] = [
            ("index.json", index),
            ("oci-layout", layout),
            ("blobs/sha256/\(digest("a"))", shortBlob),
            ("blobs/sha256/\(digest("b"))", longBlob),
        ]
        var files: [(path: String, url: URL)] = []
        for source in sources {
            let url = root.appendingPathComponent("src").appendingPathComponent(source.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try source.data.write(to: url)
            files.append((path: source.path, url: url))
        }

        let imageURL = root.appendingPathComponent("image.iso")
        try ISO9660Writer.write(files: files, to: imageURL)
        let image = try Data(contentsOf: imageURL)
        XCTAssertEqual(image.count % 2048, 0)
        XCTAssertGreaterThanOrEqual(image.count, 18 * 2048)

        // Сектор 16: Primary Volume Descriptor.
        let pvdStart = 16 * 2048
        XCTAssertEqual(image[pvdStart], 1)
        XCTAssertEqual(String(decoding: image[(pvdStart + 1)..<(pvdStart + 6)], as: UTF8.self), "CD001")
        XCTAssertEqual(image[pvdStart + 6], 1)
        let volumeSectorsLE = u32LE(image, pvdStart + 80)
        let volumeSectorsBE = u32BE(image, pvdStart + 84)
        XCTAssertEqual(volumeSectorsLE, volumeSectorsBE)
        XCTAssertEqual(Int(volumeSectorsLE) * 2048, image.count)
        XCTAssertEqual(u16LE(image, pvdStart + 128), 2048)
        XCTAssertEqual(u16BE(image, pvdStart + 130), 2048)
        XCTAssertEqual(image[pvdStart + 156], 34)
        XCTAssertEqual(image[pvdStart + 156 + 25], 0x02)
        XCTAssertEqual(image[pvdStart + 881], 1)

        // Сектор 17: Volume Descriptor Set Terminator.
        let termStart = 17 * 2048
        XCTAssertEqual(image[termStart], 255)
        XCTAssertEqual(String(decoding: image[(termStart + 1)..<(termStart + 6)], as: UTF8.self), "CD001")
        XCTAssertEqual(image[termStart + 6], 1)

        // Читаем образ обратно: от корня по PVD, затем по записям каталогов.
        let rootExtent = u32LE(image, pvdStart + 156 + 2)
        let rootLength = u32LE(image, pvdStart + 156 + 10)
        XCTAssertEqual(rootExtent, u32BE(image, pvdStart + 156 + 6))
        XCTAssertEqual(rootLength, u32BE(image, pvdStart + 156 + 14))

        let decoded = try readDirectory(image: image, extent: Int(rootExtent), length: Int(rootLength), prefix: "")
        XCTAssertEqual(Set(decoded.keys), Set(sources.map(\.path)))
        for source in sources {
            XCTAssertEqual(decoded[source.path], source.data, "не совпало содержимое \(source.path)")
        }

        // Имена в каталоге — верхний регистр, у файлов суффикс версии ;1.
        let raw = try rawDirectoryNames(image: image, extent: Int(rootExtent), length: Int(rootLength))
        XCTAssertTrue(raw.contains("INDEX.JSON;1"))
        XCTAssertTrue(raw.contains("OCI-LAYOUT;1"))
        XCTAssertTrue(raw.contains("BLOBS"))
        let blobRaw = try rawDirectoryNames(
            image: image,
            extent: Int(try findDirectory(image: image, extent: Int(rootExtent), length: Int(rootLength), name: "BLOBS")),
            length: Int(try findDirectoryLength(image: image, extent: Int(rootExtent), length: Int(rootLength), name: "BLOBS"))
        )
        XCTAssertEqual(blobRaw, ["SHA256"])

        if let sevenZip = ["/usr/sbin/7z", "/usr/bin/7z", "/usr/local/bin/7z"].first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) {
            let listing = String(decoding: try runTool(sevenZip, ["l", imageURL.path]).stdout, as: UTF8.self)
            XCTAssertTrue(listing.contains("INDEX.JSON"), listing)
            XCTAssertTrue(listing.contains("OCI-LAYOUT"), listing)
            XCTAssertTrue(listing.contains("BLOBS"), listing)
            let extracted = try runTool(
                sevenZip,
                ["x", "-so", imageURL.path, "INDEX.JSON"]
            ).stdout
            XCTAssertEqual(extracted, index)
            let extractedBlob = try runTool(
                sevenZip,
                ["x", "-so", imageURL.path, "BLOBS/SHA256/\(digest("A"))"]
            ).stdout
            XCTAssertEqual(extractedBlob, shortBlob)
            print("7z l:\n\(listing)")
        }
    }

    private func runTool(_ path: String, _ arguments: [String]) throws -> (status: Int32, stdout: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, "\(path) \(arguments.joined(separator: " ")): \(text)")
        return (process.terminationStatus, data)
    }

    // MARK: - Маленький читатель для проверки

    private func u16LE(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func u16BE(_ data: Data, _ offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private func u32LE(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private func u32BE(_ data: Data, _ offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private func readDirectory(image: Data, extent: Int, length: Int, prefix: String) throws -> [String: Data] {
        var result: [String: Data] = [:]
        var offset = 0
        let base = extent * 2048
        while offset < length {
            let recordLength = Int(image[base + offset])
            if recordLength == 0 {
                offset = ((offset / 2048) + 1) * 2048
                continue
            }
            let identifierLength = Int(image[base + offset + 32])
            let identifier = image.subdata(in: (base + offset + 33)..<(base + offset + 33 + identifierLength))
            let flags = image[base + offset + 25]
            let entryExtent = Int(u32LE(image, base + offset + 2))
            let entryLength = Int(u32LE(image, base + offset + 10))
            if identifier != Data([0]) && identifier != Data([1]) {
                var name = String(decoding: identifier, as: UTF8.self)
                if name.hasSuffix(";1") { name.removeLast(2) }
                name = name.lowercased()
                let path = prefix.isEmpty ? name : prefix + "/" + name
                if flags & 0x02 != 0 {
                    result.merge(try readDirectory(image: image, extent: entryExtent, length: entryLength, prefix: path)) { _, new in new }
                } else {
                    result[path] = image.subdata(in: (entryExtent * 2048)..<(entryExtent * 2048 + entryLength))
                }
            }
            offset += recordLength
        }
        return result
    }

    private func rawDirectoryNames(image: Data, extent: Int, length: Int) throws -> [String] {
        var result: [String] = []
        var offset = 0
        let base = extent * 2048
        while offset < length {
            let recordLength = Int(image[base + offset])
            if recordLength == 0 {
                offset = ((offset / 2048) + 1) * 2048
                continue
            }
            let identifierLength = Int(image[base + offset + 32])
            let identifier = image.subdata(in: (base + offset + 33)..<(base + offset + 33 + identifierLength))
            if identifier != Data([0]) && identifier != Data([1]) {
                result.append(String(decoding: identifier, as: UTF8.self))
            }
            offset += recordLength
        }
        return result
    }

    private func findDirectory(image: Data, extent: Int, length: Int, name: String) throws -> UInt32 {
        var offset = 0
        let base = extent * 2048
        while offset < length {
            let recordLength = Int(image[base + offset])
            if recordLength == 0 {
                offset = ((offset / 2048) + 1) * 2048
                continue
            }
            let identifierLength = Int(image[base + offset + 32])
            let identifier = image.subdata(in: (base + offset + 33)..<(base + offset + 33 + identifierLength))
            if String(decoding: identifier, as: UTF8.self) == name {
                return u32LE(image, base + offset + 2)
            }
            offset += recordLength
        }
        throw ISO9660WriterError.io("нет каталога \(name)")
    }

    private func findDirectoryLength(image: Data, extent: Int, length: Int, name: String) throws -> UInt32 {
        var offset = 0
        let base = extent * 2048
        while offset < length {
            let recordLength = Int(image[base + offset])
            if recordLength == 0 {
                offset = ((offset / 2048) + 1) * 2048
                continue
            }
            let identifierLength = Int(image[base + offset + 32])
            let identifier = image.subdata(in: (base + offset + 33)..<(base + offset + 33 + identifierLength))
            if String(decoding: identifier, as: UTF8.self) == name {
                return u32LE(image, base + offset + 10)
            }
            offset += recordLength
        }
        throw ISO9660WriterError.io("нет каталога \(name)")
    }
}
