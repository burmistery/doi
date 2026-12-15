// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Критические секции движка, прерывание импорта сворачиванием и страж цикла
/// перезапусков ВМ (карточка t_99225463).
final class CriticalSectionTests: XCTestCase {
    func testSectionsNestAndReleaseOnlyWhenEmpty() {
        var sections = CriticalSections()
        XCTAssertFalse(sections.blocksPause)
        sections.begin(.imageImport)
        XCTAssertTrue(sections.blocksPause)
        XCTAssertEqual(sections.names, "image-import")
        sections.begin(.imageImport)
        sections.end(.imageImport)
        XCTAssertTrue(sections.contains(.imageImport), "вложенная секция ещё идёт")
        sections.end(.imageImport)
        XCTAssertFalse(sections.contains(.imageImport))
        XCTAssertFalse(sections.blocksPause)
    }

    func testEverySectionBlocksPauseAndSceneParkDefersIt() {
        for section in CriticalSection.allCases {
            XCTAssertTrue(section.blocksPause, section.rawValue)
            var sections = CriticalSections()
            sections.begin(section)
            XCTAssertEqual(
                ScenePark.action(phase: .background, guest: .ready, parked: .none, critical: sections.blocksPause),
                .deferPause,
                "\(section.rawValue) не должна рваться паузой"
            )
            XCTAssertEqual(
                ScenePark.action(phase: .inactive, guest: .ready, parked: .none, critical: sections.blocksPause),
                .deferPause,
                "\(section.rawValue) не должна рваться паузой на inactive"
            )
        }
    }

    func testForceEndUnblocksPause() {
        var sections = CriticalSections()
        sections.begin(.engineStart)
        sections.forceEnd(.engineStart)
        XCTAssertFalse(sections.isActive)
    }

    func testImportIsAbortedOnBackgroundAndRetried() {
        XCTAssertEqual(ImageImportPolicy.onBackground(isImporting: false, remaining: nil), .none)
        XCTAssertEqual(ImageImportPolicy.onBackground(isImporting: true, remaining: nil), .abort)
        XCTAssertEqual(ImageImportPolicy.onBackground(isImporting: true, remaining: 5), .abort)
        XCTAssertEqual(ImageImportPolicy.onBackground(isImporting: true, remaining: 1.5), .wait)
        XCTAssertEqual(ImageImportPolicy.backgroundGrace, 2)
    }

    func testInterruptMessageIsInCatalog() {
        let catalog = StringsCatalog.bundled()
        for language in catalog.languages {
            let text = catalog.text("journal.image.import.interrupted", language: language)
            XCTAssertFalse(text.isEmpty, "нет перевода \(language)")
            if language == "ru" {
                XCTAssertTrue(text.contains("запись слоёв прервана сворачиванием"), text)
            }
        }
    }

    func testRestartGuardStopsRapidGuestStartLoop() {
        let now = Date()
        // Запуск #4: пять стартов за 45 секунд — второй автоматический уже цикл.
        XCTAssertTrue(RestartGuard.allowsAutomaticRestart(starts: [], now: now))
        XCTAssertFalse(
            RestartGuard.allowsAutomaticRestart(starts: [now.addingTimeInterval(-10)], now: now)
        )
        XCTAssertTrue(
            RestartGuard.allowsAutomaticRestart(starts: [now.addingTimeInterval(-120)], now: now),
            "через минуту автоматическая попытка снова допустима"
        )
    }
}
