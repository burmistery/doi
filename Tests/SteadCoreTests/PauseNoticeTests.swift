// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Proof for the pause notification: what text goes on the lock screen, when it
/// is allowed to be posted, and that «не удалось» is not lost behind the
/// throttling that keeps «приостановлен» from repeating on every trip to the
/// background.
final class PauseNoticeTests: XCTestCase {
    private var catalog: StringsCatalog { StringsCatalog.bundled() }

    // MARK: - Успех

    func testPauseNoticeIsBuiltForRunningServices() {
        let notice = try? XCTUnwrap(PauseNotice.paused(services: 2))
        XCTAssertEqual(notice?.kind, .paused)
        XCTAssertFalse(notice?.isCritical ?? true)
        XCTAssertEqual(notice?.title.key, "notify.paused.title")
        XCTAssertEqual(notice?.body.key, "notify.paused.many")
    }

    func testOneServiceGetsItsOwnWording() {
        let notice = PauseNotice.paused(services: 1)
        XCTAssertEqual(notice?.body.key, "notify.paused.one")
    }

    func testNothingIsPostedWithoutRunningServices() {
        // Иначе уведомление приходит «на всякий случай» — при простое Docker
        // приостанавливать нечего.
        XCTAssertNil(PauseNotice.paused(services: 0))
        XCTAssertNil(PauseNotice.paused(services: -1))
    }

    func testServiceCountIsInTheSubscription() {
        let message = PauseNotice.paused(services: 4)?.body
        XCTAssertEqual(message?.placeholders, ["4"])
        XCTAssertEqual(
            message?.text(using: catalog, language: "ru"),
            "Остановилось сервисов: 4. Вернись в приложение, чтобы они заработали."
        )
    }

    // MARK: - Тексты каталога

    func testTextsComeFromTheCatalogInBothLanguages() {
        let paused = PauseNotice.paused(services: 1)
        let failed = PauseNotice.failed(reason: "QMP: timeout")

        for notice in [paused, failed].compactMap({ $0 }) {
            let ru = notice.title.text(using: catalog, language: "ru")
            let en = notice.title.text(using: catalog, language: "en")
            XCTAssertFalse(ru.isEmpty)
            XCTAssertFalse(en.isEmpty)
            // Ключа нет в каталоге — рендер вернул бы сам ключ.
            XCTAssertNotEqual(ru, notice.title.key)
            XCTAssertNotEqual(en, notice.title.key)
            // Английский экран не должен показывать русский текст.
            XCTAssertFalse(Self.hasCyrillic(en), "кириллица в английском заголовке: \(en)")
            XCTAssertFalse(
                Self.hasCyrillic(notice.body.text(using: catalog, language: "en")),
                "кириллица в английском теле: \(notice.body.text(using: catalog, language: "en"))"
            )
        }
    }

    func testFailureSaysWhatHappenedAndWhatToDo() {
        let ru = PauseNotice.failed(reason: nil).body.text(using: catalog, language: "ru")
        XCTAssertTrue(ru.contains("Docker"))
        XCTAssertTrue(ru.contains("Открой приложение"))
        let title = PauseNotice.failed(reason: nil).title.text(using: catalog, language: "ru")
        XCTAssertEqual(title, "Не удалось приостановить Docker")
    }

    func testFailureCarriesTheReasonAsIs() {
        // Причина — ответ QMP или ошибка сокета: переводить в ней нечего,
        // рамку вокруг неё даёт ключ каталога.
        let notice = PauseNotice.failed(reason: "QMP: connection refused")
        XCTAssertEqual(notice.body.placeholders, ["QMP: connection refused"])
        let ru = notice.body.text(using: catalog, language: "ru")
        XCTAssertTrue(ru.contains("QMP: connection refused"))
        XCTAssertTrue(ru.contains("Открой приложение"))
    }

    func testBlankReasonDoesNotLeaveAPlaceholder() {
        let notice = PauseNotice.failed(reason: "   \n")
        XCTAssertEqual(notice.body.key, "notify.pauseFailed.body")
        XCTAssertTrue(notice.body.placeholders.isEmpty)
        XCTAssertFalse(notice.body.text(using: catalog, language: "ru").contains("%@"))
    }

    // MARK: - Идентификаторы

    func testSuccessAndFailureDoNotShareAnIdentifier() {
        // Один идентификатор означал бы, что неудача стирает уже показанное
        // «приостановлен» — и человек не узнает, что пауза была.
        XCTAssertNotEqual(PauseNotice.pausedIdentifier, PauseNotice.failedIdentifier)
        XCTAssertEqual(PauseNotice.paused(services: 1)?.identifier, PauseNotice.pausedIdentifier)
        XCTAssertEqual(PauseNotice.failed(reason: nil).identifier, PauseNotice.failedIdentifier)
    }

    // MARK: - Троттлинг

    func testFirstPauseNoticeIsAlwaysAllowed() {
        XCTAssertTrue(PauseNotice.Throttle().allows(now: Date(), lastSent: nil))
    }

    func testSecondPauseNoticeIsHeldBackWithinTheInterval() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let justSent = now.addingTimeInterval(-60)
        XCTAssertFalse(PauseNotice.Throttle().allows(now: now, lastSent: justSent))
    }

    func testPauseNoticeComesBackAfterTheInterval() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let longAgo = now.addingTimeInterval(-PauseNotice.Throttle.pausedInterval)
        XCTAssertTrue(PauseNotice.Throttle().allows(now: now, lastSent: longAgo))
    }

    func testThrottleBoundaryIsInclusive() {
        // Ровно на границе сообщение уже ставится: иначе «15 минут» молча
        // превращаются в «15 минут и один тик».
        let now = Date(timeIntervalSince1970: 1_000_000)
        let atBoundary = now.addingTimeInterval(-PauseNotice.Throttle.pausedInterval)
        XCTAssertTrue(PauseNotice.Throttle().allows(now: now, lastSent: atBoundary))
    }

    func testCriticalNoticeIgnoresTheThrottle() {
        // «Не удалось приостановить» важнее успеха: его глушить нельзя, иначе
        // человек узнает о потере контейнеров последним.
        let now = Date(timeIntervalSince1970: 1_000_000)
        let justSent = now.addingTimeInterval(-1)
        let failed = PauseNotice.failed(reason: "QMP: timeout")
        XCTAssertTrue(failed.shouldPost(now: now, lastPausedAt: justSent))
    }

    func testPausedNoticeIsHeldBackByTheThrottle() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let justSent = now.addingTimeInterval(-60)
        let paused = PauseNotice.paused(services: 3)
        XCTAssertEqual(paused?.shouldPost(now: now, lastPausedAt: justSent), false)
        XCTAssertEqual(paused?.shouldPost(now: now, lastPausedAt: nil), true)
    }

    func testDefaultIntervalIsMinutesNotSeconds() {
        // Уведомление с интервалом в секунды — это «на каждом переходе».
        XCTAssertEqual(PauseNotice.Throttle.pausedInterval, 15 * 60)
    }

    private static func hasCyrillic(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0400...0x04FF).contains(Int($0.value)) }
    }
}
