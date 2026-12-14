// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Проверки доступности, которые не требуют устройства: слова состояния,
/// контраст пар цветов, метрики. На телефоне проверяется только то, что иначе
/// не проверить (обход VoiceOver, крупный шрифт в живом интерфейсе).
final class AccessibilityTests: XCTestCase {
    // MARK: - Состояние словами

    func testRunningStatusIsSpokenAsWorking() {
        let text = ContainerStatusSpeech.text(.init(state: .running, reachable: true))
        XCTAssertEqual(text, "работает")
    }

    func testRunningWithPortNamesThePort() {
        let text = ContainerStatusSpeech.text(.init(state: .running, reachable: true, hostPort: 8080))
        XCTAssertEqual(text, "порт 8080 · работает")
    }

    func testStoppedAndExitedBothSpeakAsStopped() {
        XCTAssertEqual(ContainerStatusSpeech.text(.init(state: .created)), "остановлен")
        XCTAssertEqual(ContainerStatusSpeech.text(.init(state: .exited)), "остановлен")
        XCTAssertEqual(ContainerStatusSpeech.text(.init(state: nil)), "остановлен")
    }

    func testDeadIsSpokenAsCrashed() {
        XCTAssertEqual(ContainerStatusSpeech.text(.init(state: .dead)), "упал")
    }

    /// Не «работает», пока порт молчит: обещание готовности проверяется ответом.
    func testRunningButUnreachableSpeaksAsStarting() {
        let text = ContainerStatusSpeech.text(.init(state: .running, reachable: false))
        XCTAssertEqual(text, "запускается…")
    }

    func testPhaseWinsOverStaleState() {
        let facts = ContainerStatusSpeech.Facts(state: .exited, phase: "запуск…")
        XCTAssertEqual(ContainerStatusSpeech.text(facts), "запуск…")
    }

    func testStoppingWinsOverPhase() {
        let facts = ContainerStatusSpeech.Facts(state: .running, stopping: true, phase: "остановка…")
        XCTAssertEqual(ContainerStatusSpeech.text(facts), "останавливаю…")
    }

    func testSuspendedEnvironmentIsSpoken() {
        let facts = ContainerStatusSpeech.Facts(state: .running, suspended: true, reachable: true)
        XCTAssertEqual(ContainerStatusSpeech.text(facts), "среда на паузе")
    }

    func testOrphanContainerHasItsOwnWords() {
        XCTAssertEqual(
            ContainerStatusSpeech.text(.init(state: .running, hasService: false)),
            "работает без сервиса"
        )
        XCTAssertEqual(
            ContainerStatusSpeech.text(.init(state: .exited, hasService: false)),
            "остановлен"
        )
    }

    /// Ни одно состояние не должно остаться без слов: «Кнопка» без имени — это
    /// ровно та жалоба, с которой карточка началась.
    func testEveryStatusHasNonEmptySpeech() {
        for state in [ContainerStatus.created, .running, .paused, .restarting, .exited, .dead, .removing] {
            let running = ContainerStatusSpeech.text(.init(state: state, reachable: true))
            let waiting = ContainerStatusSpeech.text(.init(state: state, reachable: false))
            XCTAssertFalse(running.isEmpty, "\(state) без слов")
            XCTAssertFalse(waiting.isEmpty, "\(state) без слов, пока не отвечает")
            XCTAssertFalse(running.contains("Кнопка"))
        }
    }

    // MARK: - Подпись карточки

    func testCardLabelStartsWithNameAndStatus() {
        let label = ContainerStatusSpeech.cardLabel(
            name: "nginx",
            status: "остановлен",
            detail: "nginx:1.27",
            options: "задано: DNS 1.1.1.1",
            selected: nil
        )
        XCTAssertTrue(label.hasPrefix("nginx, остановлен"), label)
        XCTAssertTrue(label.contains("nginx:1.27"), label)
        XCTAssertTrue(label.contains("задано: DNS 1.1.1.1"), label)
        XCTAssertFalse(label.contains("выбран"), "в обычном режиме выбора нет: \(label)")
    }

    func testCardLabelSpeaksSelectionInSelectionMode() {
        let chosen = ContainerStatusSpeech.cardLabel(
            name: "redis", status: "работает", detail: nil, options: nil, selected: true
        )
        XCTAssertTrue(chosen.hasSuffix("выбран"), chosen)
        let notChosen = ContainerStatusSpeech.cardLabel(
            name: "redis", status: "работает", detail: nil, options: nil, selected: false
        )
        XCTAssertTrue(notChosen.hasSuffix("не выбран"), notChosen)
    }

    func testCardLabelSkipsEmptyDetail() {
        let label = ContainerStatusSpeech.cardLabel(
            name: "redis", status: "остановлен", detail: "", options: nil, selected: nil
        )
        XCTAssertEqual(label, "redis, остановлен")
    }

    // MARK: - Контраст

    func testContrastRatioOfBlackAndWhiteIsTwentyOne() {
        let black = RGBColor(hex: "#000000")!
        let white = RGBColor(hex: "#FFFFFF")!
        XCTAssertEqual(WCAG.ratio(black, white), 21, accuracy: 0.01)
        XCTAssertEqual(WCAG.ratio(white, black), 21, accuracy: 0.01, "порядок цветов не важен")
    }

    func testContrastRatioOfSameColorIsOne() {
        let gray = RGBColor(hex: "#808080")!
        XCTAssertEqual(WCAG.ratio(gray, gray), 1, accuracy: 0.001)
    }

    /// Полупрозрачный системный `.secondary`: им была подпись до правки, и
    /// 4.5:1 он не проходил — тест это фиксирует как причину, по которой
    /// появилась своя палитра.
    func testSystemSecondaryOverCardSurfaceMissesBodyTextThreshold() {
        let systemSecondary = RGBColor(hex: "#3C3C43")!
        let composited = WCAG.blend(systemSecondary, over: Palette.light.surface, opacity: 0.6)
        let ratio = WCAG.ratio(composited, Palette.light.surface)
        XCTAssertLessThan(ratio, WCAG.bodyText, "если системный secondary станет читаемым — палитру можно упростить")
    }

    func testPalettePassesItsThresholdsInLightAndDark() {
        for (schemeName, scheme) in [("светлая", Palette.light), ("тёмная", Palette.dark)] {
            for pair in Palette.pairs(scheme) {
                let ratio = WCAG.ratio(pair.color, pair.background)
                XCTAssertGreaterThanOrEqual(
                    ratio,
                    pair.minimum,
                    "\(schemeName): \(pair.name) \(pair.color.hex) на \(pair.background.hex) — \(String(format: "%.2f", ratio)):1"
                )
            }
        }
    }

    func testHexRoundTrip() {
        let color = RGBColor(hex: "#248A3D")
        XCTAssertNotNil(color)
        XCTAssertEqual(color?.hex, "#248A3D")
        XCTAssertNil(RGBColor(hex: "#XYZ"))
        XCTAssertNil(RGBColor(hex: "#248A3"))
    }

    // MARK: - Метрики

    func testTapTargetIsFortyFourPoints() {
        XCTAssertEqual(AccessibleLayout.tapTarget, 44)
        XCTAssertTrue(AccessibleLayout.meetsTapTarget(width: 44, height: 44))
        XCTAssertFalse(AccessibleLayout.meetsTapTarget(width: 22, height: 22))
    }

    func testLargeTextGetsMoreLinesInsteadOfEllipsis() {
        XCTAssertEqual(AccessibleLayout.lineLimit(base: 1, accessibilityText: false), 1)
        XCTAssertGreaterThanOrEqual(AccessibleLayout.lineLimit(base: 1, accessibilityText: true), 3)
        XCTAssertEqual(AccessibleLayout.lineLimit(base: 5, accessibilityText: true), 5)
    }
}
