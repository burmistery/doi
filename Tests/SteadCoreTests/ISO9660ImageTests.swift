// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// ISO 9660 Level 3 + Joliet: образ с блобами читается посторонним
/// инструментом (`7z`), имена в Joliet — как пути в OCI-складе.
final class ISO9660ImageTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-iso-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func digest(_ character: Character) -> String {
        String(repeating: String(character), count: 64)
    }

    private func sampleFiles() -> (files: [ISO9660File], blob: Data, index: Data) {
        let blob = Data((0..<5000).map { UInt8($0 % 251) })
        let index = Data("{\"manifests\":[{\"digest\":\"sha256:\(digest("a"))\"}]}".utf8)
        let files = [
            ISO9660File(path: "oci-layout", data: Data("{\"imageLayoutVersion\":\"1.0.0\"}".utf8)),
            ISO9660File(path: "index.json", data: index),
            ISO9660File(path: "blobs/sha256/\(digest("a"))", data: blob),
            ISO9660File(path: "blobs/sha256/\(digest("b"))", data: Data()),
            ISO9660File(path: "docs/привет.txt", data: Data("привет, ISO".utf8)),
        ]
        return (files, blob, index)
    }

    /// Заголовок образа: PVD, Joliet SVD с escape `%/E`, терминатор на месте.
    func testVolumeDescriptors() throws {
        let sample = sampleFiles()
        let imageURL = root.appendingPathComponent("oci.iso")
        let contents = try ISO9660Image.write(sample.files, to: imageURL)
        XCTAssertEqual(contents.fileCount, 5)
        XCTAssertEqual(contents.directoryCount, 4) // root, blobs, sha256, docs
        XCTAssertEqual(contents.byteCount, Int64(contents.sectorCount * 2048))

        let image = [UInt8](try Data(contentsOf: imageURL))
        XCTAssertEqual(image.count, Int(contents.byteCount))

        // Системная область (16 секторов) пустая, PVD — на секторе 16.
        XCTAssertEqual(image[0..<(16 * 2048)].allSatisfy { $0 == 0 }, true)
        let pvd = 16 * 2048
        XCTAssertEqual(image[pvd], 1)
        XCTAssertEqual(String(bytes: image[(pvd + 1)..<(pvd + 6)], encoding: .ascii), "CD001")
        XCTAssertEqual(image[pvd + 6], 1)
        XCTAssertEqual(le32(image, pvd + 80), UInt32(contents.sectorCount))
        XCTAssertEqual(be32(image, pvd + 84), UInt32(contents.sectorCount))
        XCTAssertEqual(le16(image, pvd + 128), 2048)
        XCTAssertEqual(le32(image, pvd + 132), UInt32(be32(image, pvd + 136))) // размер path table

        let svd = 17 * 2048
        XCTAssertEqual(image[svd], 2)
        XCTAssertEqual(String(bytes: image[(svd + 1)..<(svd + 6)], encoding: .ascii), "CD001")
        // Escape-последовательность Joliet UCS-2 Level 3: `%/E`.
        XCTAssertEqual(Array(image[(svd + 88)..<(svd + 91)]), [0x25, 0x2F, 0x45])

        let terminator = 18 * 2048
        XCTAssertEqual(image[terminator], 255)
        XCTAssertEqual(String(bytes: image[(terminator + 1)..<(terminator + 6)], encoding: .ascii), "CD001")

        // Path table: запись корня — длина идентификатора 1, сам идентификатор
        // 0x00, номер родителя 1, паддинг до чётной длины.
        for descriptor in [pvd, svd] {
            let pathTableLBA = Int(le32(image, descriptor + 140))
            let pathTableSize = Int(le32(image, descriptor + 132))
            let start = pathTableLBA * 2048
            XCTAssertEqual(image[start], 1)
            XCTAssertEqual(image[start + 8], 0x00)
            XCTAssertEqual(le16(image, start + 6), 1)
            XCTAssertGreaterThan(pathTableSize, 10)
        }
    }

    /// Много файлов в одном каталоге: записи каталога не пересекают границу
    /// 2048-байтного сектора (ECMA-119), и все файлы читаются внешним 7z.
    func testManyFilesStayInsideSectors() throws {
        let files = (0..<60).map { index in
            ISO9660File(
                path: "blobs/sha256/" + String(format: "%064x", index),
                data: Data("blob-\(index)".utf8)
            )
        }
        let imageURL = root.appendingPathComponent("many.iso")
        let contents = try ISO9660Image.write(files, to: imageURL)
        XCTAssertEqual(contents.fileCount, 60)

        // Разбор дерева PVD: ни одна запись не пересекает границу сектора.
        let image = [UInt8](try Data(contentsOf: imageURL))
        let pvd = 16 * 2048
        let rootRecord = Array(image[(pvd + 156)..<(pvd + 156 + 34)])
        let blobs = try findRecord(named: "BLOBS", in: rootRecord, image: image)
        let sha256 = try findRecord(named: "SHA256", in: blobs, image: image)
        let names = try recordNames(in: sha256, image: image)
        XCTAssertEqual(names.count, 60)
        for index in 0..<60 {
            let expected = String(format: "%064x", index).uppercased() + ";1"
            XCTAssertTrue(names.contains(expected), "нет записи \(expected)")
        }

        guard Self.findSevenZip() != nil else { return }
        let extract = root.appendingPathComponent("many-extract")
        try extractWith7z(imageURL, to: extract)
        for index in [0, 1, 33, 59] {
            let name = String(format: "%064x", index)
            let data = try Data(contentsOf: extract.appendingPathComponent("blobs/sha256/\(name)"))
            XCTAssertEqual(data, Data("blob-\(index)".utf8))
        }
    }

    /// Level 3: длинное ASCII-имя (100 символов) и кириллица видны в Joliet.
    func testLongNames() throws {
        let longName = "long-" + String(repeating: "n", count: 95) + ".txt"
        XCTAssertEqual(longName.count, 104)
        let files = [
            ISO9660File(path: "docs/\(longName)", data: Data("long".utf8)),
            ISO9660File(path: "docs/файл.txt", data: Data("кириллица".utf8)),
        ]
        let imageURL = root.appendingPathComponent("long.iso")
        try ISO9660Image.write(files, to: imageURL)
        guard Self.findSevenZip() != nil else { return }
        let extract = root.appendingPathComponent("long-extract")
        try extractWith7z(imageURL, to: extract)
        XCTAssertEqual(
            try String(contentsOf: extract.appendingPathComponent("docs/\(longName)"), encoding: .utf8),
            "long"
        )
        XCTAssertEqual(
            try String(contentsOf: extract.appendingPathComponent("docs/файл.txt"), encoding: .utf8),
            "кириллица"
        )
    }

    /// Одинаковые входные файлы (в любом порядке) дают байт-в-байт один образ.
    func testImageIsReproducible() throws {
        let sample = sampleFiles()
        let first = root.appendingPathComponent("first.iso")
        let second = root.appendingPathComponent("second.iso")
        let contents = try ISO9660Image.write(sample.files, to: first)
        let reversed = try ISO9660Image.write(sample.files.reversed(), to: second)
        XCTAssertEqual(contents, reversed)
        XCTAssertEqual(try Data(contentsOf: first), try Data(contentsOf: second))
    }

    /// Источник-файл читается потоком и попадает в образ как есть.
    func testFileSourceIsCopied() throws {
        let source = root.appendingPathComponent("blob.bin")
        let data = Data((0..<4097).map { UInt8(($0 * 7) % 253) })
        try data.write(to: source)
        let imageURL = root.appendingPathComponent("file-source.iso")
        let digest = digest("c")
        let contents = try ISO9660Image.write(
            [ISO9660File(path: "blobs/sha256/\(digest)", fileURL: source)],
            to: imageURL
        )
        XCTAssertEqual(contents.fileCount, 1)

        let extract = root.appendingPathComponent("extract")
        try extractWith7z(imageURL, to: extract)
        let extracted = try Data(contentsOf: extract.appendingPathComponent("blobs/sha256/\(digest)"))
        XCTAssertEqual(extracted, data)
    }

    /// Главная приёмка: посторонний читатель ISO видит имена Joliet (в том
    /// числе 64-hex digest и кириллицу) и точное содержимое файлов.
    func testSevenZipReadsJolietTree() throws {
        guard Self.findSevenZip() != nil else {
            throw XCTSkip("7z не установлен — внешняя проверка образа пропущена")
        }
        let sample = sampleFiles()
        let imageURL = root.appendingPathComponent("oci.iso")
        try ISO9660Image.write(sample.files, to: imageURL)
        let extract = root.appendingPathComponent("extract")
        try extractWith7z(imageURL, to: extract)

        let extractedIndex = try Data(contentsOf: extract.appendingPathComponent("index.json"))
        XCTAssertEqual(extractedIndex, sample.index)
        let layout = try Data(contentsOf: extract.appendingPathComponent("oci-layout"))
        XCTAssertEqual(layout, Data("{\"imageLayoutVersion\":\"1.0.0\"}".utf8))
        let blob = try Data(contentsOf: extract.appendingPathComponent(
            "blobs/sha256/\(digest("a"))"
        ))
        XCTAssertEqual(blob, sample.blob)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: extract.appendingPathComponent("blobs/sha256/\(digest("b"))").path
        ))
        let text = try String(
            contentsOf: extract.appendingPathComponent("docs/привет.txt"),
            encoding: .utf8
        )
        XCTAssertEqual(text, "привет, ISO")
    }

    func testRejectsBadPathsAndDuplicates() {
        let imageURL = root.appendingPathComponent("bad.iso")
        XCTAssertThrowsError(try ISO9660Image.write(
            [ISO9660File(path: "/absolute", data: Data())],
            to: imageURL
        )) { error in
            XCTAssertEqual(error as? ISO9660Error, .badPath("/absolute"))
        }
        XCTAssertThrowsError(try ISO9660Image.write(
            [ISO9660File(path: "a/../b", data: Data())],
            to: imageURL
        ))
        XCTAssertThrowsError(try ISO9660Image.write([
            ISO9660File(path: "blobs/sha256/x", data: Data("1".utf8)),
            ISO9660File(path: "blobs/sha256/x", data: Data("2".utf8)),
        ], to: imageURL)) { error in
            XCTAssertEqual(error as? ISO9660Error, .duplicatePath("blobs/sha256/x"))
        }
        // 250 символов — больше 110 UCS-2 в записи Joliet.
        XCTAssertThrowsError(try ISO9660Image.write(
            [ISO9660File(path: String(repeating: "x", count: 250), data: Data())],
            to: imageURL
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: imageURL.path))
    }

    // MARK: - Помощники

    private func extractWith7z(_ imageURL: URL, to directory: URL) throws {
        guard let sevenZip = Self.findSevenZip() else {
            throw XCTSkip("7z не установлен")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sevenZip)
        process.arguments = ["x", "-y", "-bd", "-o\(directory.path)", imageURL.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let log = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(process.terminationStatus, 0, "7z x упал: \(log)")
    }

    private static func findSevenZip() -> String? {
        for candidate in ["/usr/sbin/7z", "/usr/bin/7z", "/usr/local/bin/7z", "/opt/homebrew/bin/7z"]
        where FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    // MARK: - Разбор каталога PVD

    private func recordExtent(_ record: [UInt8]) -> Int {
        Int(le32(record, 2))
    }

    private func recordDataLength(_ record: [UInt8]) -> Int {
        Int(le32(record, 10))
    }

    /// Ищет запись по ASCII-идентификатору в данных каталога, отдаёт запись.
    private func findRecord(named name: String, in directoryRecord: [UInt8], image: [UInt8]) throws -> [UInt8] {
        let start = recordExtent(directoryRecord) * 2048
        let length = recordDataLength(directoryRecord)
        var offset = start
        let end = start + length
        let target = Array(name.utf8)
        while offset < end {
            let recordLength = Int(image[offset])
            if recordLength == 0 {
                offset = (offset / 2048 + 1) * 2048
                continue
            }
            XCTAssertLessThanOrEqual(offset % 2048 + recordLength, 2048, "запись пересекла сектор")
            let identifierLength = Int(image[offset + 32])
            let identifier = Array(image[(offset + 33)..<(offset + 33 + identifierLength)])
            if identifier == target {
                return Array(image[offset..<(offset + recordLength)])
            }
            offset += recordLength
        }
        throw NSError(domain: "ISO9660ImageTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "нет записи \(name)"])
    }

    /// Все идентификаторы файлов каталога (кроме `.` и `..`), проверяя границы секторов.
    private func recordNames(in directoryRecord: [UInt8], image: [UInt8]) throws -> [String] {
        let start = recordExtent(directoryRecord) * 2048
        let length = recordDataLength(directoryRecord)
        var offset = start
        let end = start + length
        var names: [String] = []
        while offset < end {
            let recordLength = Int(image[offset])
            if recordLength == 0 {
                offset = (offset / 2048 + 1) * 2048
                continue
            }
            XCTAssertLessThanOrEqual(offset % 2048 + recordLength, 2048, "запись пересекла сектор")
            let identifierLength = Int(image[offset + 32])
            let identifier = Array(image[(offset + 33)..<(offset + 33 + identifierLength)])
            if identifier.count > 1, let text = String(bytes: identifier, encoding: .ascii) {
                names.append(text)
            }
            offset += recordLength
        }
        return names
    }

    private func le16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private func le32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16
            | UInt32(bytes[offset + 3]) << 24
    }

    private func be32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24
            | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8
            | UInt32(bytes[offset + 3])
    }
}
