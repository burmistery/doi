// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Версия и номер сборки: разбор build-info, генератор и отсутствие хардкода.
///
/// Генератор (`scripts/gen-build-info.sh`) гоняется по-настоящему: две сборки
/// подряд на одном коммите обязаны дать разные номера, а версия — прийти из
/// `project.yml`, а не из строки в коде.
final class BuildInfoTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // SteadCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // корень пакета
    }

    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("build-info-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    private func projectVersion() throws -> String {
        let text = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let pattern = #"MARKETING_VERSION:\s*"([^"]+)""#
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let match = try XCTUnwrap(regex.firstMatch(in: text, range: range))
        let valueRange = try XCTUnwrap(Range(match.range(at: 1), in: text))
        return String(text[valueRange])
    }

    func testDecodeAndSummaryLine() throws {
        let json = """
        {
          "version": "0.5",
          "build": "214",
          "sha": "abc1234",
          "date": "2026-12-14",
          "branch": "develop",
          "alpine": "3.25.0"
        }
        """
        let info = try BuildInfo(data: Data(json.utf8))
        XCTAssertEqual(info.version, "0.5")
        XCTAssertEqual(info.build, "214")
        XCTAssertEqual(info.sha, "abc1234")
        XCTAssertEqual(info.date, "2026-12-14")
        XCTAssertEqual(info.branch, "develop")
        XCTAssertEqual(info.alpine, "3.25.0")
        XCTAssertTrue(info.isKnown)
        XCTAssertEqual(info.banner, "Stead 0.5 (214) @ abc1234")
        XCTAssertEqual(
            info.summaryLine(docker: "29.10.2", alpine: "3.25.0", qemu: "10.0.12"),
            "Stead 0.5 (214) @ abc1234 · Docker 29.10.2 · Alpine 3.25.0 · QEMU 10.0.12"
        )
    }

    func testDecodeWithoutAlpineIsAllowed() throws {
        let json = #"{"version":"0.5","build":"1","sha":"abc1234","date":"2026-12-14","branch":"develop"}"#
        let info = try BuildInfo(data: Data(json.utf8))
        XCTAssertNil(info.alpine)
    }

    func testEmptyIsNotKnown() {
        XCTAssertFalse(BuildInfo.empty.isKnown)
    }

    func testGeneratorChangesBuildOnEveryRun() throws {
        let stamp = temp.appendingPathComponent("guest.img.stamp")
        try "собрано: 2026-12-14T10:00:00+03:00\nalpine: 3.25.0\n".write(to: stamp, atomically: true, encoding: .utf8)
        let infoOut = temp.appendingPathComponent("build-info.json")
        let plistOut = temp.appendingPathComponent("Info.plist")
        let counter = temp.appendingPathComponent("build-number")
        let env = [
            "STEAD_ROOT": root.path,
            "STEAD_BUILD_NUMBER_FILE": counter.path,
            "STEAD_BUILD_INFO_OUT": infoOut.path,
            "STEAD_INFO_TEMPLATE": root.appendingPathComponent("App/Support/Info.template.plist").path,
            "STEAD_INFO_OUT": plistOut.path,
            "STEAD_GUEST_STAMP": stamp.path,
        ]

        let first = try runGenerator(env: env)
        let firstInfo = try BuildInfo(data: Data(contentsOf: infoOut))
        let second = try runGenerator(env: env)
        let secondInfo = try BuildInfo(data: Data(contentsOf: infoOut))

        XCTAssertEqual(firstInfo.version, try projectVersion(), "версия — из project.yml")
        XCTAssertEqual(secondInfo.version, firstInfo.version)
        let firstNumber = try XCTUnwrap(Int(firstInfo.build))
        let secondNumber = try XCTUnwrap(Int(secondInfo.build))
        XCTAssertEqual(secondNumber, firstNumber + 1, "каждая сборка увеличивает номер на 1")
        XCTAssertEqual(firstInfo.alpine, "3.25.0")
        XCTAssertEqual(firstInfo.sha.count, 7)
        XCTAssertFalse(firstInfo.date.isEmpty)
        XCTAssertFalse(firstInfo.branch.isEmpty)
        XCTAssertTrue(first.contains("Stead \(firstInfo.version) (\(firstInfo.build))"))
        XCTAssertTrue(second.contains("Stead \(secondInfo.version) (\(secondInfo.build))"))

        let plist = try String(contentsOf: plistOut, encoding: .utf8)
        XCTAssertTrue(plist.contains("<string>\(secondInfo.version)</string>"))
        XCTAssertTrue(plist.contains("<string>\(secondInfo.build)</string>"))
        XCTAssertFalse(plist.contains("@STEAD_VERSION@"))
        XCTAssertFalse(plist.contains("@STEAD_BUILD@"))
    }

    private func runGenerator(env: [String: String]) throws -> String {
        let script = root.appendingPathComponent("scripts/gen-build-info.sh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path]
        process.currentDirectoryURL = root
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in env { environment[key] = value }
        process.environment = environment
        let pipe = Pipe()
        let errors = Pipe()
        process.standardOutput = pipe
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let errorText = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, "gen-build-info.sh: \(errorText)")
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testGeneratorTakesVersionFromProjectYml() throws {
        let tempRoot = temp.appendingPathComponent("repo", isDirectory: true)
        let support = tempRoot.appendingPathComponent("App/Support", isDirectory: true)
        let resources = tempRoot.appendingPathComponent("App/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try "        MARKETING_VERSION: \"0.9\"\n".write(
            to: tempRoot.appendingPathComponent("project.yml"),
            atomically: true,
            encoding: .utf8
        )
        let template = root.appendingPathComponent("App/Support/Info.template.plist")
        try FileManager.default.copyItem(
            at: template,
            to: support.appendingPathComponent("Info.template.plist")
        )
        let env = ["STEAD_ROOT": tempRoot.path]
        _ = try runGenerator(env: env)
        let info = try BuildInfo(data: Data(contentsOf: resources.appendingPathComponent("build-info.json")))
        XCTAssertEqual(info.version, "0.9", "версия берётся из project.yml, а не из хардкода")
        let plist = try String(
            contentsOf: support.appendingPathComponent("Info.plist"),
            encoding: .utf8
        )
        XCTAssertTrue(plist.contains("<key>CFBundleShortVersionString</key>"))
        XCTAssertTrue(plist.contains("<string>0.9</string>"))
    }

    /// В исходниках нет версии числом: иначе экран «О программе» врал бы после
    /// первой же сборки, а номер сборки менялся бы только в одном месте.
    ///
    /// Ищем версию именно как значение версии (`version: "0.5"`), а не любое
    /// совпадение: `"0.5"` встречается в примерах параметров контейнеров.
    func testNoHardcodedVersionInSources() throws {
        let version = try projectVersion()
        let escaped = NSRegularExpression.escapedPattern(for: version)
        let patterns = [
            #"(?i)\bversion\b\s*[:=]\s*"# + escaped + "\"",
            #"\bCFBundleShortVersionString\b[^\n]*"# + escaped + "\"",
            #"\bbanner\b\s*=\s*"[^"]*"# + escaped,
        ]
        let regexes = try patterns.map { try NSRegularExpression(pattern: $0) }
        var found: [String] = []
        for directory in ["App/Sources/Stead", "Sources/SteadCore"] {
            let folder = root.appendingPathComponent(directory)
            let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
            while let url = enumerator?.nextObject() as? URL {
                guard url.pathExtension == "swift" else { continue }
                let text = try String(contentsOf: url, encoding: .utf8)
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                for regex in regexes where regex.firstMatch(in: text, range: range) != nil {
                    found.append(url.lastPathComponent)
                    break
                }
            }
        }
        XCTAssertTrue(found.isEmpty, "версия \(version) зашита в исходниках: \(found)")
    }

    func testRunJournalStartsWithBuildBanner() throws {
        let directory = temp.appendingPathComponent("logs", isDirectory: true)
        let store = RunLogStore(directory: directory)
        let banner = "Stead 0.5 (214) @ abc1234"
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        store.begin(at: date, note: .text("run.start.title"), banner: banner)
        store.end(.manual, at: date.addingTimeInterval(10))
        let lines = store.lines(of: 1)
        let first = try XCTUnwrap(lines.first)
        XCTAssertEqual(RunLogLine.text(of: first), banner, "первая строка журнала — версия")
        XCTAssertTrue(lines.count >= 3, "после баннера идут заголовок и итог запуска")
    }
}
