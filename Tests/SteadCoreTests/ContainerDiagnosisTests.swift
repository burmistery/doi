// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Что человек читает вместо сырого вывода Docker.
final class ContainerDiagnosisTests: XCTestCase {
    /// Текст сообщения ядра по-русски: ядро отдаёт ключ и аргументы, слова
    /// выбирает приложение (`coreText` в App).
    private func ru(_ message: LocalizedMessage) -> String {
        message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    // MARK: - Чужая архитектура

    func testExecFormatErrorIsRecognised() {
        // Ровно то, что владелец увидел в логах у `busybox`, скачанного для
        // amd64: ядро гостя arm64 не умеет запускать amd64-бинарники.
        XCTAssertTrue(ContainerDiagnosis.isForeignArchitecture(log: "exec /bin/sh: exec format error"))
        XCTAssertTrue(ContainerDiagnosis.isForeignArchitecture(log: "Exec format error"))
        XCTAssertTrue(ContainerDiagnosis.isForeignArchitecture(log: "cannot execute binary file: Exec format error"))
        // Обычная ошибка запуска архитектурой не считается: иначе человек
        // получил бы неверное объяснение.
        XCTAssertFalse(ContainerDiagnosis.isForeignArchitecture(log: "/bin/sh: not found"))
        XCTAssertFalse(ContainerDiagnosis.isForeignArchitecture(log: ""))
    }

    func testExecFormatErrorGetsHumanExplanation() {
        let message = ContainerDiagnosis.explain(
            log: "exec /bin/sh: exec format error",
            image: "busybox:latest"
        )
        guard let message else { return XCTFail("ожидали объяснение") }
        // Ключ и аргументы — то, что ядро обещает; текст проверяем по каталогу.
        XCTAssertEqual(message.key, "container.architecture.explain")
        XCTAssertEqual(
            message.values,
            [.message(LocalizedMessage("container.architecture.subject.image", .text("busybox:latest")))]
        )
        let explanation = ru(message)
        XCTAssertTrue(explanation.contains("busybox:latest"), explanation)
        XCTAssertTrue(explanation.contains("arm64"), explanation)
        XCTAssertTrue(explanation.contains("amd64"), explanation)
        // Сырой строки Docker в объяснении нет: это перевод, а не эхо.
        XCTAssertFalse(explanation.lowercased().contains("exec format error"), explanation)
    }

    func testOtherLogGetsNoArchitectureExplanation() {
        XCTAssertNil(ContainerDiagnosis.explain(log: "started", image: "nginx:alpine"))
    }

    // MARK: - Код выхода

    func testExitCodeFromDockerStatus() {
        XCTAssertEqual(ContainerDiagnosis.exitCode(fromStatus: "Exited (0) 2 seconds ago"), 0)
        XCTAssertEqual(ContainerDiagnosis.exitCode(fromStatus: "Exited (137) 5 minutes ago"), 137)
        XCTAssertNil(ContainerDiagnosis.exitCode(fromStatus: "Up 3 minutes"))
        XCTAssertNil(ContainerDiagnosis.exitCode(fromStatus: nil))
    }

    // MARK: - Причина вместо «мёртвой» кнопки

    func testFinishedContainerSaysSoWithZeroCode() {
        // `busybox` без команды завершается сразу — это норма, а не поломка.
        let reason = ContainerDiagnosis.stoppedReason(state: .exited, status: "Exited (0) 1 second ago")
        XCTAssertEqual(reason, LocalizedMessage("container.state.exited.code", .number(0)))
        XCTAssertEqual(ru(try XCTUnwrap(reason)), "завершился, код 0")
    }

    func testCrashedContainerNamesExitCode() {
        let reason = ContainerDiagnosis.stoppedReason(state: .exited, status: "Exited (1) 1 second ago")
        XCTAssertEqual(reason, LocalizedMessage("container.state.crashed.code", .number(1)))
        XCTAssertEqual(ru(try XCTUnwrap(reason)), "упал, код 1")
    }

    func testRunningContainerHasNoReason() {
        XCTAssertNil(ContainerDiagnosis.stoppedReason(state: .running, status: "Up 2 minutes"))
        XCTAssertNil(ContainerDiagnosis.stoppedReason(state: .created, status: "Created"))
    }

    func testFailureDetailsAddsArchitectureExplanationAndTail() {
        let log = """
        exec /bin/sh: exec format error
        """
        let details = ContainerDiagnosis.failureDetails(
            state: .exited,
            status: "Exited (1) 1 second ago",
            log: log,
            image: "busybox:latest"
        )
        guard let text = details else { return XCTFail("ожидали подробности") }
        // Части остаются частями: причина — сообщением, лог — сырым текстом.
        XCTAssertEqual(text.reason, LocalizedMessage("container.state.crashed.code", .number(1)))
        XCTAssertEqual(ru(text.reason), "упал, код 1")
        guard let explanation = text.explanation else { return XCTFail("ожидали объяснение архитектуры") }
        XCTAssertTrue(ru(explanation).contains("arm64"), ru(explanation))
        XCTAssertEqual(text.log, "exec /bin/sh: exec format error")
    }

    func testFailureDetailsForCleanExitDoNotBlameAnything() {
        let details = ContainerDiagnosis.failureDetails(
            state: .exited,
            status: "Exited (0) 1 second ago",
            log: "",
            image: "busybox:latest"
        )
        XCTAssertEqual(details?.reason, LocalizedMessage("container.state.exited.code", .number(0)))
        XCTAssertNil(details?.explanation)
        XCTAssertEqual(details?.log, "")
    }

    // MARK: - Иконка браузера

    func testBrowserIsAvailableOnlyWhenRunningWithPublishedPort() {
        XCTAssertNil(ContainerDiagnosis.browserUnavailability(state: .running, hostPort: 8080))
    }

    func testBrowserIsUnavailableWithoutPublishedPort() {
        // Busybox: порт не публиковался — иконка раньше появлялась, а нажатие
        // не открывало ничего.
        XCTAssertEqual(
            ContainerDiagnosis.browserUnavailability(state: .running, hostPort: nil)?.key,
            "container.browser.no.port"
        )
    }

    func testBrowserIsUnavailableForStoppedContainer() {
        let reason = ContainerDiagnosis.browserUnavailability(state: .exited, hostPort: 8080)
        XCTAssertEqual(reason?.key, "container.browser.not.running")
        XCTAssertEqual(ru(try XCTUnwrap(reason)), "контейнер не работает")
    }

    func testBrowserIsUnavailableBeforeStart() {
        XCTAssertNotNil(ContainerDiagnosis.browserUnavailability(state: nil, hostPort: nil))
    }
}

/// Ответ демона, когда arm64-варианта нет, — тоже отказ по архитектуре.
final class MissingARM64Tests: XCTestCase {
    func testDockerNoMatchingManifestIsRecognised() {
        // Текст Docker при `platform=linux/arm64` и отсутствии arm64 в
        // манифест-списке. Без распознавания человек увидел бы его сырым.
        XCTAssertTrue(
            ImagePlatformInfo.isMissingARM64(
                "no matching manifest for linux/arm64/v8 in the manifest list entries"
            )
        )
        XCTAssertTrue(ImagePlatformInfo.isMissingARM64("no matching manifest for linux/arm64"))
        // Отказ по другому поводу — не архитектура.
        XCTAssertFalse(ImagePlatformInfo.isMissingARM64("pull access denied for private/app"))
    }
}

/// Следящий за логом контейнера: новые строки появляются быстрее секунды.
final class LogFollowerTests: XCTestCase {
    func testPollingIsFasterThanOneSecond() {
        XCTAssertLessThanOrEqual(LogFollower.intervalSeconds, 1)
        XCTAssertGreaterThan(LogFollower.intervalSeconds, 0)
    }

    func testFirstSnapshotShowsEverything() {
        var follower = LogFollower()
        XCTAssertTrue(follower.apply(["a", "b"]))
        XCTAssertEqual(follower.shown, ["a", "b"])
    }

    func testRepeatedSnapshotDoesNotDuplicateLines() {
        var follower = LogFollower()
        _ = follower.apply(["a", "b"])
        // Демон вернул тот же хвост: на экране ничего не двоится.
        XCTAssertFalse(follower.apply(["a", "b"]))
        XCTAssertEqual(follower.shown, ["a", "b"])
    }

    func testNewLinesAreAppendedToTheEnd() {
        var follower = LogFollower()
        _ = follower.apply(["a", "b"])
        XCTAssertTrue(follower.apply(["a", "b", "c"]))
        XCTAssertEqual(follower.shown, ["a", "b", "c"])
    }

    func testOverlappingTailIsMergedByOverlap() {
        var follower = LogFollower()
        _ = follower.apply(["a", "b", "c"])
        // Хвост ограничен демоном: старые строки ушли, перекрытие есть.
        XCTAssertTrue(follower.apply(["b", "c", "d"]))
        XCTAssertEqual(follower.shown, ["a", "b", "c", "d"])
    }

    func testEmptySnapshotKeepsWhatIsShown() {
        var follower = LogFollower()
        _ = follower.apply(["a"])
        XCTAssertFalse(follower.apply([]))
        XCTAssertEqual(follower.shown, ["a"])
    }

    func testShownLinesAreBounded() {
        var follower = LogFollower(limit: 3)
        _ = follower.apply(["a", "b", "c", "d"])
        XCTAssertEqual(follower.shown, ["b", "c", "d"])
    }
}
