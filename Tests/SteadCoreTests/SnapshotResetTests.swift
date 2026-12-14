// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Состояние кнопок сброса снимков: этапы, блокировка на время операции и
/// человеческие ошибки. Действия над самими снимками — в `SnapshotLibraryTests`.
final class SnapshotResetTests: XCTestCase {
    private let stamp = "guest.img.zlib:111|initramfs-virt:222|vmlinuz:333"
    private let disks = [
        SnapshotDisk(fileName: "guest.img", format: "raw"),
        SnapshotDisk(fileName: "docker-data.img", format: "raw"),
    ]

    private func text(_ message: LocalizedMessage?) -> String {
        guard let message else { return "" }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-reset-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func manifest(
        createdAt: Date = Date(timeIntervalSince1970: 1_000),
        kind: SnapshotKind,
        reason: SnapshotReason? = nil
    ) -> SnapshotManifest {
        SnapshotManifest(
            fingerprint: RuntimeFingerprint(
                appVersion: "1.0",
                qemuVersion: "qemu-1",
                guestImageDigest: stamp
            ),
            memoryMB: 1024,
            cpuCount: 2,
            diskSizeGB: 64,
            createdAt: createdAt,
            valid: true,
            disks: disks,
            kind: kind,
            status: .ok,
            reason: reason,
            dockerVersion: "29.10.2"
        )
    }

    private func writeGolden(_ library: SnapshotLibrary) throws {
        let staging = library.beginGolden()
        try Data("QEVM-golden".utf8).write(to: staging.partialURL)
        try library.commitGolden(staging: staging, manifest: manifest(kind: .golden))
    }

    private func writeTemporary(_ library: SnapshotLibrary, createdAt: Date) throws {
        let staging = library.beginTemporary(reason: .background)
        try Data("QEVM-temp".utf8).write(to: staging.partialURL)
        _ = try library.commitTemporary(
            staging: staging,
            manifest: manifest(createdAt: createdAt, kind: .temporary, reason: .background)
        )
    }

    // MARK: - Этапы и блокировка кнопок

    func testIdleStateCanStartAndHasNoStageOrError() {
        let state = SnapshotResetState()
        XCTAssertTrue(state.canStart)
        XCTAssertFalse(state.isRunning)
        XCTAssertNil(state.stage)
        XCTAssertNil(state.stageTitle)
        XCTAssertNil(state.errorMessage)
    }

    func testBeginShowsStageAndDisablesButtons() {
        var state = SnapshotResetState()
        state.begin(.resettingTemporaries)
        XCTAssertTrue(state.isRunning)
        XCTAssertFalse(state.canStart)
        XCTAssertEqual(state.stage, .resettingTemporaries)
        XCTAssertEqual(text(state.stageTitle), "сбрасываю…")
    }

    func testSecondBeginDuringOperationIsIgnored() {
        var state = SnapshotResetState()
        state.begin(.creatingGolden)
        state.begin(.resettingTemporaries)
        XCTAssertEqual(state.stage, .creatingGolden)
    }

    func testAdvanceChangesStageToCreatingGolden() {
        var state = SnapshotResetState()
        state.begin(.resettingTemporaries)
        state.advance(to: .creatingGolden)
        XCTAssertEqual(state.stage, .creatingGolden)
        XCTAssertEqual(text(state.stageTitle), "создаю новый золотой…")
        XCTAssertTrue(state.isRunning)
    }

    func testAdvanceWithoutOperationDoesNothing() {
        var state = SnapshotResetState()
        state.advance(to: .creatingGolden)
        XCTAssertFalse(state.isRunning)
        XCTAssertNil(state.stage)
    }

    func testSucceedReleasesButtonsAndClearsError() {
        var state = SnapshotResetState()
        state.begin(.resettingTemporaries)
        state.fail(.engineNotReady)
        XCTAssertNotNil(state.errorMessage)
        state.begin(.resettingTemporaries)
        XCTAssertNil(state.errorMessage, "новый запуск снимает прошлую ошибку")
        state.succeed()
        XCTAssertTrue(state.canStart)
        XCTAssertFalse(state.isRunning)
        XCTAssertNil(state.errorMessage)
    }

    func testFailureStopsOperationAndShowsHumanText() {
        var state = SnapshotResetState()
        state.begin(.creatingGolden)
        state.fail(.goldenNotCreated)
        XCTAssertTrue(state.canStart)
        XCTAssertFalse(state.isRunning)
        XCTAssertEqual(
            text(state.errorMessage),
            "Docker запустился, но новый золотой снимок не создан. Подробности — в журнале запусков"
        )
    }

    func testAllFailureMessagesAreTranslated() {
        let failures: [SnapshotResetFailure] = [.noDirectory, .engineNotReady, .goldenNotCreated]
        for failure in failures {
            let message = text(failure.message)
            XCTAssertFalse(message.isEmpty)
            XCTAssertNotEqual(message, text(nil))
            XCTAssertFalse(message.contains("state.snapshots."), "ключ не переведён: \(failure)")
        }
    }

    // MARK: - Действия сброса вместе с библиотекой снимков

    func testResetTemporariesFlowKeepsOnlyGolden() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library)
        try writeTemporary(library, createdAt: Date(timeIntervalSince1970: 2_000))
        try writeTemporary(library, createdAt: Date(timeIntervalSince1970: 2_001))

        var state = SnapshotResetState()
        state.begin(.resettingTemporaries)
        let removed = library.removeTemporaries()
        state.succeed()

        XCTAssertEqual(Set(removed), ["temp-1", "temp-2"])
        XCTAssertTrue(state.canStart)
        XCTAssertEqual(library.records().map(\.name), ["golden"])
        XCTAssertTrue(library.hasValidGolden(guestStamp: stamp))
    }

    func testResetAllFlowLeavesNoSnapshotsForColdBoot() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = SnapshotLibrary(directory: directory)
        try writeGolden(library)
        try writeTemporary(library, createdAt: Date(timeIntervalSince1970: 2_000))

        var state = SnapshotResetState()
        state.begin(.resettingTemporaries)
        _ = library.removeAllSnapshots()
        state.advance(to: .creatingGolden)
        XCTAssertEqual(state.stage, .creatingGolden)
        XCTAssertTrue(library.records().isEmpty, "движок поднимется холодно")
        state.succeed()

        try writeGolden(library)
        XCTAssertEqual(library.records().map(\.name), ["golden"])
        XCTAssertTrue(state.canStart)
    }
}
