import Foundation
import XCTest
@testable import SteadCore

private final class ConsoleCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    private var _errors: [String] = []

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _lines
    }

    var errors: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _errors
    }

    func addLine(_ line: String) {
        lock.lock()
        _lines.append(line)
        lock.unlock()
    }

    func addError(_ error: String) {
        lock.lock()
        _errors.append(error)
        lock.unlock()
    }
}

final class ConsoleTailerTests: XCTestCase {
    private func makeTailer(
        _ url: URL,
        collector: ConsoleCollector,
        maxLineLength: Int = 1000
    ) -> ConsoleTailer {
        ConsoleTailer(
            url: url,
            pollInterval: 60,
            maxLineLength: maxLineLength,
            onLine: { collector.addLine($0) },
            onError: { collector.addError($0) }
        )
    }

    func testPartialLineAndChunks() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("console.log")
        let collector = ConsoleCollector()
        let tailer = makeTailer(url, collector: collector)

        try TestSupport.write(Array("hel".utf8), to: url)
        tailer.poll()
        XCTAssertEqual(collector.lines, [])

        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("lo\nwor".utf8))
        try handle.close()
        tailer.poll()
        XCTAssertEqual(collector.lines, ["hello"])

        let more = try FileHandle(forWritingTo: url)
        try more.seekToEnd()
        try more.write(contentsOf: Data("ld\n".utf8))
        try more.close()
        tailer.poll()
        XCTAssertEqual(collector.lines, ["hello", "world"])
    }

    func testSplitsOnNewlinesAndCarriageReturnsAndSkipsEmpty() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("console.log")
        let collector = ConsoleCollector()
        let tailer = makeTailer(url, collector: collector)

        try TestSupport.write(Array("a\rb\n\n \r\nc\rd\n".utf8), to: url)
        tailer.poll()
        XCTAssertEqual(collector.lines, ["a", "b", "c", "d"])
    }

    func testTruncatedFileResetsPosition() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("console.log")
        let collector = ConsoleCollector()
        let tailer = makeTailer(url, collector: collector)

        try TestSupport.write(Array("first line\nsecond line\n".utf8), to: url)
        tailer.poll()
        XCTAssertEqual(collector.lines, ["first line", "second line"])

        try TestSupport.write(Array("new\n".utf8), to: url)
        tailer.poll()
        XCTAssertEqual(collector.lines, ["first line", "second line", "new"])
    }

    func testStripsANSIAndControlCharacters() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("console.log")
        let collector = ConsoleCollector()
        let tailer = makeTailer(url, collector: collector)

        let raw = "\u{1B}[0;32m[ ok ]\u{1B}[0m boot\u{1B}[K\u{1B}]0;title\u{07} text\u{7}\n"
        try TestSupport.write(Array(raw.utf8), to: url)
        tailer.poll()
        XCTAssertEqual(collector.lines, ["[ ok ] boot text"])
    }

    func testEmptyFileProducesNothing() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("console.log")
        try TestSupport.write([], to: url)
        let collector = ConsoleCollector()
        let tailer = makeTailer(url, collector: collector)

        tailer.poll()
        XCTAssertEqual(collector.lines, [])
        XCTAssertEqual(collector.errors, [])
    }

    func testLimitsLineLength() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("console.log")
        let collector = ConsoleCollector()
        let tailer = makeTailer(url, collector: collector, maxLineLength: 10)

        try TestSupport.write(Array((String(repeating: "x", count: 50) + "\n").utf8), to: url)
        tailer.poll()
        XCTAssertEqual(collector.lines, [String(repeating: "x", count: 10)])
    }

    func testMissingFileWaitsWithoutErrorsThenReads() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("console.log")
        let collector = ConsoleCollector()
        let tailer = makeTailer(url, collector: collector)

        tailer.poll()
        XCTAssertEqual(collector.lines, [])
        XCTAssertEqual(collector.errors, [])

        try TestSupport.write(Array("ready\n".utf8), to: url)
        tailer.poll()
        XCTAssertEqual(collector.lines, ["ready"])
    }

    func testUnreadablePathReportsErrorOnceAndContinuesAfterFix() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("console.log")
        // На месте файла — каталог: путь существует, но прочитать его нельзя.
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let collector = ConsoleCollector()
        let tailer = makeTailer(url, collector: collector)

        tailer.poll()
        tailer.poll()
        XCTAssertEqual(collector.errors.count, 1)
        XCTAssertEqual(collector.lines, [])

        try FileManager.default.removeItem(at: url)
        try TestSupport.write(Array("after fix\n".utf8), to: url)
        tailer.poll()
        XCTAssertEqual(collector.lines, ["after fix"])
        XCTAssertEqual(collector.errors.count, 1)
    }
}
