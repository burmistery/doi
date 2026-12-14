// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Счёт стартов гостя по консоли: цикл перезагрузок в запуске #126 (14.12)
/// выглядел как обычная загрузка, а сторож ждал три минуты тишины.
final class GuestBootsTests: XCTestCase {
    func testOneBootWithKernelAndOpenRCIsOneStart() {
        var boots = GuestBoots()
        let first = boots.feed("[    0.000000] Booting Linux on physical CPU 0x0000000000")
        XCTAssertEqual(first?.index, 1)
        XCTAssertEqual(boots.starts, 1)
        // Вторая строка ядра той же загрузки — не новый старт.
        XCTAssertNil(boots.feed("[    0.000000] Linux version 7.3.8-0-virt (build) (gcc)"))
        XCTAssertEqual(boots.starts, 1)
        // Первый OpenRC этой загрузки уже посчитан ядром.
        XCTAssertNil(boots.feed("OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64)"))
        XCTAssertEqual(boots.starts, 1)
    }

    func testSecondBootIsCountedAsRestart() {
        var boots = GuestBoots()
        boots.feed("[    0.000000] Booting Linux on physical CPU 0x0000000000")
        boots.feed("OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64)")
        let start = boots.feed("[    0.000000] Booting Linux on physical CPU 0x0000000000")
        XCTAssertEqual(start?.index, 2)
        XCTAssertEqual(boots.starts, 2)
        XCTAssertTrue(boots.restarted)
    }

    func testPanicBeforeOpenRCStillCountsNextBoot() {
        // Паника до запуска OpenRC: следующий `Booting Linux` обязан считаться
        // вторым стартом, иначе цикл из паник ядра не будет замечен.
        var boots = GuestBoots()
        boots.feed("[    0.000000] Booting Linux on physical CPU 0x0000000000")
        XCTAssertNil(boots.feed("[    0.400000] Kernel panic - not syncing: Out of memory"))
        let second = boots.feed("[    0.000000] Booting Linux on physical CPU 0x0000000000")
        XCTAssertEqual(second?.index, 2)
        XCTAssertTrue(boots.restarted)
    }

    func testOpenRCOnlyLogStillCountsStarts() {
        // Старый образ без консоли ядра (quiet): старты видны только по OpenRC.
        var boots = GuestBoots()
        let first = boots.feed("OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64)")
        XCTAssertEqual(first?.index, 1)
        let second = boots.feed("OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64)")
        XCTAssertEqual(second?.index, 2)
        XCTAssertTrue(boots.restarted)
    }

    func testStopReasonFindsPanicAndOOM() {
        let lines = [
            "[    0.000000] Linux version 7.3.8-0-virt",
            "[   12.345678] Kernel panic - not syncing: Out of memory: Killed process 1234 (dockerd)",
            "[   12.345678] CPU: 0 PID: 1 Comm: init Not tainted",
        ]
        let reason = GuestBoots.stopReason(in: lines)
        XCTAssertEqual(reason, lines[1])
        XCTAssertNil(GuestBoots.stopReason(in: ["OpenRC 0.64.3 is starting up", " * containerd ... [ ok ]"]))
    }

    func testKernelLinesAreRecognised() {
        XCTAssertTrue(GuestBoots.looksLikeKernel("[   14.611617] virtio_blk virtio1: [vda] 4194304 512-byte logical blocks"))
        XCTAssertTrue(GuestBoots.looksLikeKernel("Kernel panic - not syncing: VFS: Unable to mount root fs"))
        XCTAssertTrue(GuestBoots.looksLikeKernel("CPU: 0 PID: 1 Comm: init Not tainted 7.3.8-0-virt"))
        XCTAssertFalse(GuestBoots.looksLikeKernel("OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt"))
        XCTAssertFalse(GuestBoots.looksLikeKernel("stead: этап=containerd"))
    }

    func testKernelPanicIsNotAlwaysCorruptImage() {
        let panic = EngineLogScan.failure(in: "Kernel panic - not syncing: Out of memory: Killed process 1413 (dockerd)")
        guard case .guestKernelPanic? = panic?.kind else {
            return XCTFail("паника памяти — паника ядра, а не повреждённый образ: \(String(describing: panic))")
        }
        // Паника из-за корня по-прежнему говорит про образ (тест BootFailureTests).
        let root = EngineLogScan.failure(in: "Kernel panic - not syncing: VFS: Unable to mount root fs on unknown-block(254,0)")
        guard case .imageCorrupt? = root?.kind else {
            return XCTFail("паника корня остаётся повреждённым образом: \(String(describing: root))")
        }
    }

    func testRebootLoopFailureHasWordsCodeAndAdvice() {
        let failure = BootFailure(
            kind: .guestRebootLoop(starts: 2),
            detail: "[ 12.3] Kernel panic - not syncing: Out of memory"
        )
        XCTAssertEqual(failure.headline.key, "boot.failure.guest.reboot.loop")
        XCTAssertEqual(failure.advice.key, "boot.advice.restart")
        XCTAssertEqual(RunRecord.code(for: failure.kind), .bootRebootLoop)
        XCTAssertEqual(RunEventCode.bootRebootLoop.rawValue, "BOOT-REBOOT-LOOP")

        let panic = BootFailure(kind: .guestKernelPanic("Kernel panic"))
        XCTAssertEqual(panic.headline.key, "boot.failure.kernel.panic")
        XCTAssertEqual(RunRecord.code(for: panic.kind), .bootKernelPanic)
    }
}
