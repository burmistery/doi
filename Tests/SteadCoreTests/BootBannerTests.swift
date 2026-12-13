// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Доказательство правила «не мигать баннером загрузки при быстром возврате».
///
/// Замер 13.12 (`qemu.log`, iPhone): после возврата из фона гость снимается с
/// паузы в 11:17:07.240, демон отвечает в 11:17:07.541 — 301 мс состояния
/// `.booting` на живой, полностью рабочей среде. Баннер рисовался по голому
/// состоянию и «мигал на долю секунды» (слова владельца).
final class BootBannerTests: XCTestCase {
    func testQuickReturnHidesProgressWhileBooting() {
        // Гость уже снят с паузы (`.booting`), демон ещё отвечает — прогресс молчит.
        XCTAssertFalse(BootBanner.isVisible(state: .booting, quiet: true))
        XCTAssertFalse(BootBanner.isVisible(state: .preparing, quiet: true))
    }

    func testRealBootShowsProgressRightAway() {
        // Настоящий подъём: пауза возврата не взводится, баннер виден сразу.
        XCTAssertTrue(BootBanner.isVisible(state: .booting, quiet: false))
        XCTAssertTrue(BootBanner.isVisible(state: .preparing, quiet: false))
    }

    func testQuietWindowOutlastsMeasuredResumeGap() {
        // Окно `.booting` при возврате — 301 мс. Пауза короче него вернула бы
        // мигание: баннер успел бы попасть в кадр между снятием паузы и ответом
        // демона.
        XCTAssertGreaterThan(BootBanner.quietMilliseconds, 301)
        // И пауза не должна быть заметной сама по себе: при честной загрузке
        // баннер обязан появиться почти сразу, а не «когда-нибудь».
        XCTAssertLessThan(BootBanner.quietMilliseconds, 600)
    }

    func testProgressIsHiddenForStatesThatAreNotLoading() {
        // Скрытие по паузе не должно задевать состояния, которые и так не
        // показывают прогресс: готовая среда, пауза, отказ, остановка.
        for state in [EngineState.stopped, .ready, .paused, .failed] {
            XCTAssertFalse(
                BootBanner.isVisible(state: state, quiet: false),
                "\(state.rawValue) — не загрузка, баннеру делать нечего"
            )
            XCTAssertFalse(BootBanner.isVisible(state: state, quiet: true))
        }
    }

    func testQuietLabelSaysWhatIsHiddenAndForHowLong() {
        let label = BootBanner.quietLabel()
        XCTAssertTrue(label.contains("\(BootBanner.quietMilliseconds) мс"), label)
        XCTAssertTrue(label.contains("скрыт"), "по журналу должно быть видно, что это намеренно: \(label)")
    }
}
