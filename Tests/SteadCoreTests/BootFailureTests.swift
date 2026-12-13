// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Классификация отказов подъёма: экран показывает не «ошибка», а причину со
/// словами «что случилось» и «что делать». Проверяется здесь, потому что на
/// устройстве эти сценарии дорого повторять: они ломают среду.
final class BootFailureTests: XCTestCase {
    // MARK: - Человеческий текст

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
            .tookTooLong(seconds: 600),
            .restartBlocked("выгрузка не удалась: dlclose −1"),
            .unknown("—"),
        ]
        for kind in kinds {
            let failure = BootFailure(kind: kind)
            XCTAssertFalse(failure.headline.isEmpty, "заголовок для \(kind)")
            XCTAssertFalse(failure.advice.isEmpty, "совет для \(kind)")
            XCTAssertTrue(
                failure.message.hasPrefix("Среда не запустилась:"),
                "общая формулировка для \(kind): \(failure.message)"
            )
            XCTAssertTrue(failure.message.contains(failure.headline), "заголовок внутри сообщения")
        }
    }

    func testEngineExitNamesCodeAndSignal() {
        XCTAssertTrue(BootFailure(kind: .engineExited(code: 7, signal: nil)).headline.contains("код 7"))
        XCTAssertTrue(BootFailure(kind: .engineExited(code: nil, signal: 9)).headline.contains("сигнал 9"))
    }

    func testTimeoutAdviceSaysRestart() {
        let failure = BootFailure(kind: .progressTimeout(seconds: 180))
        XCTAssertTrue(failure.advice.contains("перезапустить"))
        XCTAssertTrue(failure.headline.contains("3 минуты"), "время названо словами: \(failure.headline)")
    }

    func testUnknownKeepsDetailAndDoesNotHideIt() {
        let failure = BootFailure(kind: .unknown("—"), detail: "qemu: unexpected exit")
        XCTAssertEqual(failure.detail, "qemu: unexpected exit")
        XCTAssertTrue(failure.advice.contains("логи"), "при неизвестной причине совет шлёт в логи")
    }

    /// Запуск заново невозможен не по вине человека: совет обязан сказать, что
    /// перезапуск кнопкой не поможет, иначе экран будет предлагать кнопку,
    /// которая гарантированно не работает (крэши 13.12 на drive_config_groups).
    func testRestartBlockedSaysToReopenTheApp() {
        let failure = BootFailure(
            kind: .restartBlocked("выгрузка не удалась: qemu_init на месте"),
            detail: "выгрузка не удалась: qemu_init на месте"
        )
        XCTAssertTrue(failure.advice.contains("Закройте приложение"), "совет: \(failure.advice)")
        XCTAssertFalse(failure.advice.contains("перезапустить среду"), "кнопка тут не поможет")
        XCTAssertTrue(failure.headline.contains("заново"), "заголовок: \(failure.headline)")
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

    /// Строку об этом пишет сам шов (`shim.c`), когда выгрузка библиотеки не
    /// подтвердилась. Следующий запуск обязан прочитать её и не пытаться
    /// поднимать движок — иначе `qemu_init` позовёт abort() и вынесет процесс.
    func testUnloadRefusalFromShimIsRecognised() {
        for line in [
            "Stead: движок не выгружен — выгрузка не удалась: dlclose -1, qemu_init на месте",
            "движок не удалось выгрузить из памяти — запустить его снова нельзя",
        ] {
            guard case .restartBlocked? = EngineLogScan.failure(in: line)?.kind else {
                return XCTFail("строка «\(line)» — отказ запуска заново")
            }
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
            return XCTFail("битая магия — отказ до запуска движка")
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
