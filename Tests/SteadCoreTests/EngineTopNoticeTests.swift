// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Страж дубля: про выключенный или ненастроенный Docker на экране ровно один
/// блок, а не два.
///
/// Владелец, сборка 14.12: «Теперь 2 окна, которые говорят, что Docker не
/// запущен, причём одно под другим и выглядят почти одинаково». Полоса
/// состояния рисовалась всегда, а баннер настройки — ещё и рядом с ней.
final class EngineTopNoticeTests: XCTestCase {
    private func ru(_ message: LocalizedMessage) -> String {
        message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    /// Главное правило: два блока одновременно — запрещено, при любой настройке.
    func testNeverBothBlocksAtOnce() {
        for configured in [true, false] {
            let notice = EngineTopNotice.of(configured: configured)
            XCTAssertFalse(
                notice.showsSetupBanner && notice.showsStatusStrip,
                "про Docker показаны два блока сразу при configured = \(configured)"
            )
        }
    }

    /// Настройки не было ни разу — один баннер с кнопкой, строки состояния нет.
    func testNeverConfiguredShowsOnlyTheSetupBanner() {
        let notice = EngineTopNotice.of(configured: false)
        XCTAssertEqual(notice, .setup)
        XCTAssertTrue(notice.showsSetupBanner)
        XCTAssertFalse(notice.showsStatusStrip)
        // То же решение, что у «Docker по требованию»: на первом запуске — баннер.
        XCTAssertEqual(EngineDemand.onLaunch(configured: false), .setupBanner)
    }

    /// Настройка пройдена — только индикатор; баннера настройки нет.
    func testConfiguredShowsOnlyTheStatusStrip() {
        let notice = EngineTopNotice.of(configured: true)
        XCTAssertEqual(notice, .status)
        XCTAssertTrue(notice.showsStatusStrip)
        XCTAssertFalse(notice.showsSetupBanner)
    }

    /// Настроен, но выключен: у индикатора есть «Запустить», второго окна нет.
    func testStoppedDockerHasStartOnTheStrip() {
        let status = EngineStatus.of(state: .stopped)
        XCTAssertTrue(status.offersStart)
        XCTAssertEqual(ru(status.title), "Docker не запущен")
        XCTAssertEqual(ru(status.stripTitle), "Docker не запущен")
        XCTAssertEqual(EngineTopNotice.of(configured: true).showsSetupBanner, false)
    }

    /// В панели навигации подпись короткая: причина отказа целиком — в окне
    /// «Состояние» и в подписи для VoiceOver.
    func testFailedStatusHasShortStripTitle() {
        let status = EngineStatus.of(state: .failed, failure: .text("engine.failure.no.answer"))
        XCTAssertEqual(ru(status.stripTitle), "Ошибка")
        XCTAssertTrue(ru(status.title).hasPrefix("Ошибка:"))
        // Пока Docker работает, поднимать нечего — кнопки «Запустить» нет.
        let running = EngineStatus.of(state: .ready)
        XCTAssertEqual(running.stripTitle.key, "engine.status.running")
        XCTAssertFalse(running.offersStart)
    }
}
