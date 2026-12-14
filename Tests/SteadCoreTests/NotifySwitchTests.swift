// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Proof for the pause-notification switch: when the system allows
/// notifications the switch stays on and is remembered, and when it does not,
/// the switch returns to «off» with an explanation instead of silently
/// pretending the notifications will come.
final class NotifySwitchTests: XCTestCase {
    func testSwitchStaysOnWhenNotificationsAreAllowed() {
        let outcome = NotifySwitch.apply(enabled: true, permission: .granted)
        XCTAssertTrue(outcome.isEnabled)
        XCTAssertNil(outcome.explanation)
    }

    func testSwitchTurnsOffWithoutExplanationWhenUserTurnsItOff() {
        let outcome = NotifySwitch.apply(enabled: false, permission: .granted)
        XCTAssertFalse(outcome.isEnabled)
        XCTAssertNil(outcome.explanation)
    }

    func testRefusalReturnsTheSwitchBackAndExplainsWhy() {
        let outcome = NotifySwitch.apply(enabled: true, permission: .denied)
        XCTAssertFalse(outcome.isEnabled)
        XCTAssertEqual(outcome.explanation, NotifySwitch.deniedExplanation)
    }

    func testDenialIsExplainedEvenWhileTheSwitchIsOff() {
        // Иначе пользователь видит выключенный тумблер и не знает, что дело
        // в системном запрете, а не в приложении.
        let outcome = NotifySwitch.apply(enabled: false, permission: .denied)
        XCTAssertFalse(outcome.isEnabled)
        XCTAssertNotNil(outcome.explanation)
    }

    func testFirstEverTapIsNotTreatedAsRefusal() {
        // `.notDetermined` — это «ещё не спрашивали»: диалог покажется только
        // при включении, а до него ругаться на запрет не за что.
        let outcome = NotifySwitch.apply(enabled: false, permission: .notDetermined)
        XCTAssertFalse(outcome.isEnabled)
        XCTAssertNil(outcome.explanation)
    }

    func testExplanationSaysWhereToFixIt() {
        let text = NotifySwitch.deniedExplanation
            .text(using: StringsCatalog.bundled(), language: "ru")
        XCTAssertTrue(text.contains("Настройки"))
        XCTAssertTrue(text.contains("Уведомления"))
        // Не техническая строка в лицо пользователю.
        XCTAssertFalse(text.lowercased().contains("unauthorized"))
        XCTAssertFalse(text.contains("UNUserNotificationCenter"))
    }

    func testExplanationIsTranslated() {
        // Английский экран не должен показывать русский текст: у пояснения
        // про уведомления есть ключ каталога, а не литерал в коде.
        let en = NotifySwitch.deniedExplanation
            .text(using: StringsCatalog.bundled(), language: "en")
        XCTAssertFalse(en.contains("Уведомления"), en)
        XCTAssertTrue(en.contains("Settings"), en)
    }
}
