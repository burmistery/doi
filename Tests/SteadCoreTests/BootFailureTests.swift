// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Классификация отказов подъёма: экран показывает не «ошибка», а причину со
/// словами «что случилось» и «что делать». Проверяется здесь, потому что на
/// устройстве эти сценарии дорого повторять: они ломают среду.
final class BootFailureTests: XCTestCase {
    // MARK: - Сообщение вместо текста

    func testEveryCriticalKindHasHeadlineAndAdvice() {
        let kinds: [BootFailure.Kind] = [
            .engineExited(code: 1, signal: nil),
            .engineExited(code: nil, signal: 9),
            .imageMissing("/Guest/guest.img"),
            .imageEmpty("/Guest/guest.img"),
            .imageCorrupt("/Guest/guest.img"),
            .dataDiskUnreadable("/Guest/docker-data.img"),
            .noSpace(freeMB: 120, neededMB: 2_800),
            .acceleratorUnavailable("QMP"),
            .mountFailed("/Guest/guest.img"),
            .progressTimeout(seconds: 180),
            .stageTimeout(stage: .dockerd, seconds: 300),
            .tookTooLong(seconds: 600),
            .outOfMemory(peakMB: 1500, guestMB: 1024),
            .unknown("—"),
        ]
        let catalog = StringsCatalog.bundled()
        for kind in kinds {
            let failure = BootFailure(kind: kind)
            // Тест держит ключи, а не перевод: формулировку меняют в каталоге,
            // и тест не должен краснеть от правки слова.
            XCTAssertNotNil(catalog.entries[failure.headline.key], "заголовок \(kind) без строки в каталоге")
            XCTAssertNotNil(catalog.entries[failure.advice.key], "совет \(kind) без строки в каталоге")
            XCTAssertEqual(failure.message.key, "boot.failure.message", "общая формулировка для \(kind)")
            XCTAssertEqual(failure.message.values.count, 2, "в общем сообщении причина и совет")
        }
    }

    func testEngineExitNamesCodeAndSignal() {
        XCTAssertEqual(
            BootFailure(kind: .engineExited(code: 7, signal: nil)).headline,
            LocalizedMessage("boot.failure.process.code", .number(7))
        )
        XCTAssertEqual(
            BootFailure(kind: .engineExited(code: nil, signal: 9)).headline,
            LocalizedMessage("boot.failure.process.signal", .number(9))
        )
    }

    func testTimeoutAdviceSaysRestart() {
        let failure = BootFailure(kind: .progressTimeout(seconds: 180))
        XCTAssertEqual(failure.advice.key, "boot.advice.restart")
        // Время названо словами — форма множественного числа и число в аргументах.
        XCTAssertEqual(failure.headline.key, "boot.failure.progress.timeout")
        XCTAssertEqual(
            failure.headline.values,
            [.message(LocalizedMessage.plural("boot.duration.minutes", count: 3))]
        )
    }

    func testUnknownKeepsDetailAndDoesNotHideIt() {
        let failure = BootFailure(kind: .unknown("—"), detail: "qemu: unexpected exit")
        XCTAssertEqual(failure.detail, "qemu: unexpected exit")
        XCTAssertEqual(failure.advice.key, "boot.advice.unknown", "при неизвестной причине совет шлёт в логи")
    }

    /// Каталог переводит сообщение, но ядро его не читает: текст появляется
    /// только на стороне приложения.
    func testMissedGuestMemoryIsNotInBudgetKeys() {
        let failure = BootFailure(kind: .outOfMemory(peakMB: 1400, guestMB: 1024))
        XCTAssertEqual(failure.headline.key, "boot.failure.out.of.memory")
        XCTAssertEqual(
            failure.headline.logText,
            "boot.failure.out.of.memory(1400, 1024)"
        )
        XCTAssertEqual(failure.advice.key, "boot.advice.restart")
        XCTAssertEqual(failure.endReason, .notReady)
        XCTAssertEqual(RunRecord.failure(failure).code, .bootAborted)
    }

    func testMessageRendersOnlyWithCatalog() {
        let failure = BootFailure(kind: .noSpace(freeMB: 120, neededMB: 2_800))
        XCTAssertNil(failure.detail)
        XCTAssertEqual(failure.headline.logText, "boot.failure.no.space(120, 2800)")
    }

    // MARK: - Разбор логов

    func testNoSpaceIsRecognised() {
        let failure = EngineLogScan.failure(in: "qemu: write error: No space left on device")
        guard case .noSpace? = failure?.kind else {
            return XCTFail("нехватка места опознана: \(String(describing: failure))")
        }
    }

    func testCorruptImageIsRecognised() {
        for line in [
            "qemu-system-aarch64: Invalid or unsupported format",
            "Kernel panic - not syncing: VFS: Unable to mount root fs on unknown-block(254,0)",
            "blk_update_request: I/O error, dev vda, sector 2048",
        ] {
            guard case .imageCorrupt? = EngineLogScan.failure(in: line)?.kind else {
                return XCTFail("строка «\(line)» — повреждённый образ")
            }
        }
    }

    func testMissingImageIsRecognised() {
        let failure = EngineLogScan.failure(in: "qemu-system: -drive file=/Guest/guest.img: Could not open: No such file or directory")
        guard case .imageMissing? = failure?.kind else {
            return XCTFail("отсутствие файла: \(String(describing: failure))")
        }
        XCTAssertEqual(failure?.detail?.contains("guest.img"), true, "путь сохранён в детали")
    }

    func testGuestImportFailureIsRecognised() {
        let line = "stead: образы: ошибка импорта: ctr import rc=1: unexpected EOF"
        let failure = EngineLogScan.failure(in: line)
        guard case .imageImportFailed? = failure?.kind else {
            return XCTFail("ошибка импорта образов не опознана")
        }
        XCTAssertEqual(failure?.detail, line)
        XCTAssertEqual(failure?.headline.key, "boot.failure.image.import")
        XCTAssertEqual(failure?.advice.key, "boot.advice.restart")
        XCTAssertEqual(failure?.endReason, .notReady)
        XCTAssertEqual(RunRecord.failure(failure!).code, .bootImageImport)
    }

    func testQmpAndKvmTroubleIsRecognised() {
        guard case .acceleratorUnavailable? = EngineLogScan.failure(in: "QMP: connection refused")?.kind else {
            return XCTFail("QMP")
        }
        guard case .acceleratorUnavailable? = EngineLogScan.failure(in: "KVM: not available: permission denied")?.kind else {
            return XCTFail("KVM")
        }
    }

    func testMountRefusalIsRecognised() {
        guard case .mountFailed? = EngineLogScan.failure(in: "Could not get \"write\" lockfile for 'guest.img'")?.kind else {
            return XCTFail("отказ монтирования/блокировки")
        }
    }

    func testOrdinaryBootLinesAreNotFailures() {
        for line in [
            "OpenRC 0.54 is starting up",
            "[  OK  ] Reached target Multi-User System",
            "stead-status: dockerd starting",
            "docker: 29.10.2",
        ] {
            XCTAssertNil(EngineLogScan.failure(in: line), "обычная строка не отказ: \(line)")
        }
    }

    func testLatestLineWins() {
        // В логе сначала старая ошибка, потом новая: причина — свежая.
        let lines = [
            "Could not get \"write\" lockfile for 'guest.img'",
            "[  OK  ] OpenRC started",
            "write error: No space left on device",
        ]
        guard case .noSpace? = EngineLogScan.firstFailure(in: lines)?.kind else {
            return XCTFail("берётся последняя причина")
        }
    }

    // MARK: - Проверка образа до запуска

    private func ext4Header(magic: [UInt8] = GuestImageCheck.ext4Magic) -> Data {
        var bytes = [UInt8](repeating: 0, count: 1200)
        bytes[1080] = magic[0]
        bytes[1081] = magic[1]
        return Data(bytes)
    }

    func testMissingImageStopsLaunch() {
        let snapshot = GuestImageCheck.Snapshot(path: "/Guest/guest.img", exists: false, logicalSize: 0)
        guard case .imageMissing? = GuestImageCheck.failure(for: snapshot)?.kind else {
            return XCTFail("нет файла — сразу отказ")
        }
    }

    func testZeroSizedImageStopsLaunch() {
        let snapshot = GuestImageCheck.Snapshot(
            path: "/Guest/guest.img", exists: true, logicalSize: 0, header: Data()
        )
        guard case .imageEmpty? = GuestImageCheck.failure(for: snapshot)?.kind else {
            return XCTFail("пустой файл — отказ")
        }
    }

    func testCorruptImageStopsLaunch() {
        let snapshot = GuestImageCheck.Snapshot(
            path: "/Guest/guest.img",
            exists: true,
            logicalSize: 64 << 20,
            header: ext4Header(magic: [0x00, 0x00])
        )
        guard case .imageCorrupt? = GuestImageCheck.failure(for: snapshot)?.kind else {
            return XCTFail("битая магия — отказ до запуска Docker")
        }
    }

    func testHealthyImagePasses() {
        let snapshot = GuestImageCheck.Snapshot(
            path: "/Guest/guest.img",
            exists: true,
            logicalSize: 2 << 30,
            header: ext4Header()
        )
        XCTAssertNil(GuestImageCheck.failure(for: snapshot))
    }

    func testHeaderNotReadStillUsesSize() {
        // Заголовок прочитать не удалось — судить по размеру, а не падать.
        let snapshot = GuestImageCheck.Snapshot(
            path: "/Guest/guest.img", exists: true, logicalSize: 2 << 30, header: nil
        )
        XCTAssertNil(GuestImageCheck.failure(for: snapshot))
    }

    func testNoSpaceStopsLaunch() {
        guard case .noSpace(let free, let needed)? = GuestImageCheck.spaceFailure(
            freeBytes: 100_000_000, neededBytes: 2_800_000_000
        )?.kind else {
            return XCTFail("нехватка места — отказ")
        }
        XCTAssertEqual(free, 100)
        XCTAssertEqual(needed, 2800)
    }

    func testEnoughSpacePasses() {
        XCTAssertNil(GuestImageCheck.spaceFailure(freeBytes: 4_000_000_000, neededBytes: 2_800_000_000))
    }

    func testSpaceNeededCoversFullImage() {
        // Образ пишется целиком, диск данных — долей: этого хватает с запасом.
        let needed = GuestImageCheck.spaceNeeded(imageBytes: 2 << 30, dataDiskUsedBytes: 4 << 30)
        XCTAssertGreaterThanOrEqual(needed, 2 << 30)
        XCTAssertLessThan(needed, Int64(4 << 30), "диск данных не резервируется целиком")
    }
}
