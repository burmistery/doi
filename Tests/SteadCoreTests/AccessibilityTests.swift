// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Проверки доступности, которые не требуют устройства: слова состояния,
/// контраст пар цветов, метрики. На телефоне проверяется только то, что иначе
/// не проверить (обход VoiceOver, крупный шрифт в живом интерфейсе).
final class AccessibilityTests: XCTestCase {
    // MARK: - Состояние словами

    /// Ядро отдаёт ключ каталога, а не формулировку: тест закрепляет смысл
    /// состояния, а не перевод. Русский и английский текст живут в каталоге.
    func testRunningStatusIsSpokenAsWorking() {
        XCTAssertEqual(ContainerStatusSpeech.message(.init(state: .running, reachable: true)).key,
                       "card.status.running")
    }

    func testRunningWithPortNamesThePort() {
        let message = ContainerStatusSpeech.message(.init(state: .running, reachable: true, hostPort: 8080))
        XCTAssertEqual(message.key, "card.status.runningPort")
        XCTAssertEqual(message.values, [.text("8080")])
    }

    func testStoppedAndExitedBothSpeakAsStopped() {
        XCTAssertEqual(ContainerStatusSpeech.message(.init(state: .created)).key, "card.status.stopped")
        XCTAssertEqual(ContainerStatusSpeech.message(.init(state: .exited)).key, "card.status.stopped")
        XCTAssertEqual(ContainerStatusSpeech.message(.init(state: nil)).key, "card.status.stopped")
    }

    func testDeadIsSpokenAsCrashed() {
        XCTAssertEqual(ContainerStatusSpeech.message(.init(state: .dead)).key, "card.status.dead")
    }

    /// Не «работает», пока порт молчит: обещание готовности проверяется ответом.
    func testRunningButUnreachableSpeaksAsStarting() {
        XCTAssertEqual(ContainerStatusSpeech.message(.init(state: .running, reachable: false)).key,
                       "card.status.starting")
    }

    func testStoppingWinsOverStaleState() {
        let facts = ContainerStatusSpeech.Facts(state: .running, stopping: true)
        XCTAssertEqual(ContainerStatusSpeech.message(facts).key, "card.status.stopping")
    }

    func testSuspendedEnvironmentIsSpoken() {
        let facts = ContainerStatusSpeech.Facts(state: .running, suspended: true, reachable: true)
        XCTAssertEqual(ContainerStatusSpeech.message(facts).key, "card.status.dockerPaused")
    }

    /// Отказ запуска — тоже слова, а не только красная рамка.
    func testFailedStartIsSpokenAsFailure() {
        let facts = ContainerStatusSpeech.Facts(state: .exited, failed: true)
        XCTAssertEqual(ContainerStatusSpeech.message(facts).key, "card.status.startFailed")
    }

    func testOrphanContainerHasItsOwnWords() {
        XCTAssertEqual(
            ContainerStatusSpeech.message(.init(state: .running, hasService: false)).key,
            "card.status.runningWithoutService"
        )
        XCTAssertEqual(
            ContainerStatusSpeech.message(.init(state: .exited, hasService: false)).key,
            "card.status.stopped"
        )
    }

    /// Ни одно состояние не должно остаться без слов: «Кнопка» без имени — это
    /// ровно та жалоба, с которой карточка началась.
    func testEveryStatusHasNonEmptySpeech() {
        for state in [ContainerStatus.created, .running, .paused, .restarting, .exited, .dead, .removing] {
            let running = ContainerStatusSpeech.message(.init(state: state, reachable: true))
            let waiting = ContainerStatusSpeech.message(.init(state: state, reachable: false))
            XCTAssertFalse(running.key.isEmpty, "\(state) без слов")
            XCTAssertFalse(waiting.key.isEmpty, "\(state) без слов, пока не отвечает")
            XCTAssertTrue(running.key.hasPrefix("card.status."), "\(state): ключ вне каталога — \(running.key)")
        }
    }

    /// Все ключи, которые отдаёт ядро, обязаны быть в каталоге: иначе на экране
    /// появится `card.status.dead` вместо слова.
    func testEverySpokenStatusKeyIsInTheCatalog() {
        var keys = Set<String>()
        for state in [ContainerStatus.created, .running, .paused, .restarting, .exited, .dead, .removing] {
            keys.insert(ContainerStatusSpeech.message(.init(state: state)).key)
            keys.insert(ContainerStatusSpeech.message(.init(state: state, hostPort: 8080)).key)
            keys.insert(ContainerStatusSpeech.message(.init(state: state, stopping: true)).key)
            keys.insert(ContainerStatusSpeech.message(.init(state: state, failed: true)).key)
            keys.insert(ContainerStatusSpeech.message(.init(state: state, suspended: true)).key)
            keys.insert(ContainerStatusSpeech.message(.init(state: state, hasService: false)).key)
        }
        let catalog = StringsCatalog.bundled()
        for key in keys.sorted() {
            XCTAssertNotNil(catalog.translation(key, language: "ru"), "в каталоге нет ключа \(key)")
            XCTAssertNotNil(catalog.translation(key, language: "en"), "нет английской строки \(key)")
        }
    }

    // MARK: - Подпись карточки

    func testCardLabelStartsWithNameAndStatus() {
        let label = ContainerStatusSpeech.cardLabel(
            name: "nginx",
            status: "остановлен",
            detail: "nginx:1.27",
            options: "задано: DNS 1.1.1.1",
            selectedWord: nil
        )
        XCTAssertTrue(label.hasPrefix("nginx, остановлен"), label)
        XCTAssertTrue(label.contains("nginx:1.27"), label)
        XCTAssertTrue(label.contains("задано: DNS 1.1.1.1"), label)
        XCTAssertFalse(label.contains("выбран"), "в обычном режиме выбора нет: \(label)")
    }

    func testCardLabelSpeaksSelectionInSelectionMode() {
        let chosen = ContainerStatusSpeech.cardLabel(
            name: "redis", status: "работает", detail: nil, options: nil, selectedWord: "выбран"
        )
        XCTAssertTrue(chosen.hasSuffix("выбран"), chosen)
        let notChosen = ContainerStatusSpeech.cardLabel(
            name: "redis", status: "работает", detail: nil, options: nil, selectedWord: "не выбран"
        )
        XCTAssertTrue(notChosen.hasSuffix("не выбран"), notChosen)
    }

    func testCardLabelSkipsEmptyDetail() {
        let label = ContainerStatusSpeech.cardLabel(
            name: "redis", status: "остановлен", detail: "", options: nil, selectedWord: nil
        )
        XCTAssertEqual(label, "redis, остановлен")
    }


    // MARK: - Страж палитры

    /// Ни одной системной подписи-цвета в интерфейсе.
    ///
    /// `.secondary` и `.orange` считаются от системной палитры, а не от наших
    /// значений: на поверхности карточки это 3.2:1 и 2:1 — ниже порога 4.5:1.
    /// Ровно это и случилось при сведении ветки с develop: новые экраны (HTTPS,
    /// реестры, «открыть на другом устройстве») пришли со старыми цветами, и
    /// глазами это видно только тому, кто проверяет контраст пипеткой. Тест
    /// держит правило для файлов, которых ещё нет.
    func testNoSystemColorLiteralsInUserFacingViews() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // SteadCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // корень пакета
        let base = root.appendingPathComponent("App/Sources")
        let forbidden = [
            ".foregroundStyle(.secondary)",
            ".foregroundStyle(.tertiary)",
            ".foregroundStyle(.red)",
            ".foregroundStyle(.orange)",
            ".foregroundStyle(.green)",
        ]
        var violations: [String] = []
        var scanned = 0
        guard let files = try? FileManager.default.subpathsOfDirectory(atPath: base.path) else {
            XCTFail("нет каталога \(base.path): проверка не может пройти молча")
            return
        }
        for relative in files.sorted() where relative.hasSuffix(".swift") {
            let url = base.appendingPathComponent(relative)
            guard let source = try? String(contentsOf: url, encoding: .utf8) else {
                XCTFail("не читается \(url.path)")
                continue
            }
            scanned += 1
            for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                for pattern in forbidden where line.contains(pattern) {
                    violations.append("App/Sources/\(relative):\(index + 1): \(pattern.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertGreaterThan(scanned, 10, "сканировать нечего — проверка сломана, а не код")
        XCTAssertTrue(
            violations.isEmpty,
            """
            В интерфейсе системные цвета вместо палитры (порог 4.5:1):\
            \(violations.prefix(30).joined(separator: "\n"))
            Возьми SteadTheme.secondaryText / failed / attention / runningText.
            """
        )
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
                    "\(schemeName): \(pair.name.key) \(pair.color.hex) на \(pair.background.hex) — \(String(format: "%.2f", ratio)):1"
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
