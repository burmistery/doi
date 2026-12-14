// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Секундомер экрана: значение считается от опорной метки, а не числом тиков.
///
/// Дефект 13.12: «среда загружается · N с» обновлялась вместе с опросом раз в
/// 3 секунды — цифра шла рывками. Тесты держат два свойства, которые это
/// лечат: редкие «замеры» не задерживают счёт, а пауза в фоне не съедает
/// накопленное время.
final class StopwatchTests: XCTestCase {
    /// Текст сообщения ядра по-русски: ядро отдаёт ключ и аргументы, слова
    /// выбирает приложение.
    private func ru(_ message: LocalizedMessage) -> String {
        message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func at(_ seconds: TimeInterval) -> Date {
        start.addingTimeInterval(seconds)
    }

    // MARK: - Формат подписи

    func testFormatStaysShortUntilMinute() {
        XCTAssertEqual(Elapsed.message(0), .number("elapsed.seconds", 0))
        XCTAssertEqual(ru(Elapsed.message(0)), "0 с")
        XCTAssertEqual(ru(Elapsed.message(9)), "9 с")
        XCTAssertEqual(ru(Elapsed.message(40)), "40 с")
        XCTAssertEqual(ru(Elapsed.message(59)), "59 с")
    }

    func testFormatSwitchesToMinutesWithPaddedSeconds() {
        XCTAssertEqual(ru(Elapsed.message(60)), "1 мин 00 с")
        XCTAssertEqual(ru(Elapsed.message(65)), "1 мин 05 с")
        XCTAssertEqual(ru(Elapsed.message(119)), "1 мин 59 с")
        XCTAssertEqual(ru(Elapsed.message(600)), "10 мин 00 с")
    }

    func testFormatHours() {
        XCTAssertEqual(ru(Elapsed.message(3600)), "1 ч 00 мин")
        XCTAssertEqual(ru(Elapsed.message(3720)), "1 ч 02 мин")
    }

    func testFormatDoesNotGrowByDigitsInsideMinute() {
        // Секунды внутри минуты — два знака у всех значений: ширина подписи не
        // скачет, а с моноширинными цифрами не дёргаются и сами знаки.
        let widths = Set((0...59).map { ru(Elapsed.message(60 + $0)).count })
        XCTAssertEqual(widths.count, 1, "ширина «N мин SS с» должна быть одинаковой, а получилась \(widths)")
    }

    func testNegativeIsClampedToZero() {
        XCTAssertEqual(ru(Elapsed.message(-5)), "0 с")
        XCTAssertEqual(Stopwatch(startedAt: start).seconds(at: at(-30)), 0)
    }

    // MARK: - Нет дрейфа: значение от метки, а не от числа тиков

    func testValueComesFromAnchorNotFromTicks() {
        var watch = Stopwatch(startedAt: start)
        // Два «опроса» с пропуском в 30 секунд и ни одного тика между ними:
        // цифра всё равно честная, потому что считается от метки.
        XCTAssertEqual(watch.seconds(at: at(0)), 0)
        XCTAssertEqual(watch.seconds(at: at(3)), 3)
        XCTAssertEqual(watch.seconds(at: at(33)), 33)
        // И повторный замер на том же моменте даёт то же число: накопления нет.
        XCTAssertEqual(watch.seconds(at: at(33)), 33)
        _ = watch.elapsed(at: at(33))
    }

    func testEveryTickAddsExactlyOneSecond() {
        var watch = Stopwatch(startedAt: start)
        var previous = watch.seconds(at: at(0))
        // 10 замеров подряд ровно через секунду: соседние значения отличаются на 1.
        for tick in 1...10 {
            let value = watch.seconds(at: at(Double(tick)))
            XCTAssertEqual(value - previous, 1, "тик \(tick): \(previous) → \(value)")
            previous = value
        }
        _ = watch
    }

    func testMissedTicksDoNotShiftTheValue() {
        // Тик отображения пропущен (экран был занят): на следующем тике значение
        // равно реально прошедшему времени, а не числу пришедших тиков.
        var watch = Stopwatch(startedAt: start)
        XCTAssertEqual(watch.seconds(at: at(0)), 0)
        XCTAssertEqual(watch.seconds(at: at(1)), 1)
        XCTAssertEqual(watch.seconds(at: at(4)), 4)
    }

    func testFractionalAnchorTicksStayOnWholeSeconds() {
        // Метка не обязана быть целой: тики идут от неё, и значение — целые
        // секунды от старта, без «полсекунды туда, полсекунды сюда».
        var watch = Stopwatch(startedAt: start)
        XCTAssertEqual(watch.seconds(at: start.addingTimeInterval(0.4)), 0)
        XCTAssertEqual(watch.seconds(at: start.addingTimeInterval(0.99)), 0)
        XCTAssertEqual(watch.seconds(at: start.addingTimeInterval(1.0)), 1)
        _ = watch
    }

    func testTickAnchorDoesNotMove() {
        var watch = Stopwatch(startedAt: start)
        let anchor = watch.tickAnchor
        watch.pause(at: at(12))
        watch.resume(at: at(70))
        XCTAssertEqual(watch.tickAnchor, anchor, "фаза тиков не должна зависеть от опросов и пауз")
    }

    // MARK: - Пауза честная

    func testPauseFreezesAndResumeContinues() {
        var watch = Stopwatch(startedAt: start)
        watch.pause(at: at(10))
        XCTAssertFalse(watch.isRunning)
        // 60 секунд в фоне: счётчик активной загрузки стоит.
        XCTAssertEqual(watch.seconds(at: at(70)), 10)
        watch.resume(at: at(70))
        // После возврата счёт продолжается с накопленного, а не с нуля.
        XCTAssertEqual(watch.seconds(at: at(75)), 15)
        XCTAssertEqual(watch.seconds(at: at(80)), 20)
    }

    func testPauseIsIdempotentAndResumeToo() {
        var watch = Stopwatch(startedAt: start)
        watch.pause(at: at(5))
        watch.pause(at: at(50))
        XCTAssertEqual(watch.seconds(at: at(60)), 5)
        watch.resume(at: at(60))
        watch.resume(at: at(65))
        XCTAssertEqual(watch.seconds(at: at(70)), 15)
    }

    // MARK: - Подписи подъёма

    private func ticker(attempt: Int = 1) -> BootTicker {
        BootTicker(
            timer: Stopwatch(startedAt: start),
            progressAt: start,
            stallLimit: 60,
            attempt: attempt
        )
    }

    func testBannerShowsElapsedNotPollCount() {
        let ticker = self.ticker()
        XCTAssertEqual(ru(ticker.bannerText(at: at(0))), "Docker загружается · 0 с")
        XCTAssertEqual(ru(ticker.bannerText(at: at(1))), "Docker загружается · 1 с")
        XCTAssertEqual(ru(ticker.bannerText(at: at(2))), "Docker загружается · 2 с")
        XCTAssertEqual(ru(ticker.bannerText(at: at(3))), "Docker загружается · 3 с")
        XCTAssertEqual(ru(ticker.bannerText(at: at(40))), "Docker загружается · 40 с")
        XCTAssertEqual(ru(ticker.bannerText(at: at(59))), "Docker загружается · 59 с")
    }

    func testBannerKeepsGrowingPastMinuteWhileProgressGoesOn() {
        var ticker = self.ticker()
        // Прогресс есть на исходе минуты: слово остаётся «загружается», а
        // цифра переходит в минуты без рывка.
        ticker.progressAt = at(60)
        XCTAssertEqual(ru(ticker.bannerText(at: at(61))), "Docker загружается · 1 мин 01 с")
        XCTAssertEqual(ru(ticker.bannerText(at: at(65))), "Docker загружается · 1 мин 05 с")
    }

    func testStallSwitchesTheWordNotTheNumber() {
        var ticker = self.ticker()
        // Прогресс был на 30-й секунде: тишина считается от него.
        ticker.progressAt = at(30)
        XCTAssertEqual(ticker.kind(at: at(89)), .loading)
        XCTAssertEqual(ru(ticker.bannerText(at: at(89))), "Docker загружается · 1 мин 29 с")
        XCTAssertEqual(ticker.kind(at: at(90)), .stalled)
        XCTAssertEqual(ru(ticker.bannerText(at: at(90))), "нет ответа 1 мин 00 с…")
        XCTAssertEqual(ru(ticker.bannerText(at: at(95))), "нет ответа 1 мин 05 с…")
    }

    func testBadgeNamesAttemptAndTicks() {
        let ticker = self.ticker(attempt: 3)
        XCTAssertEqual(ru(ticker.badgeText(at: at(42))), "загрузка · 42 с (попытка 3)")
        XCTAssertEqual(ru(ticker.badgeText(at: at(43))), "загрузка · 43 с (попытка 3)")
    }

    /// Восстановление из сохранённого состояния — не «загружается». Владелец
    /// видел 51 с ожидания демона после `snapshot.restore` и не мог отличить
    /// это от зависания (13.12).
    func testRestoringSaysWhatIsHappening() {
        let restoring = BootTicker(
            timer: Stopwatch(startedAt: start),
            progressAt: start,
            stallLimit: BootWatch.Limits.restoring.stallLimit,
            attempt: 1,
            mode: .restoring
        )
        XCTAssertTrue(
            ru(restoring.bannerText(at: at(5)))
                .hasPrefix("восстановление из сохранённого состояния: жду Docker, прошло 5 с")
        )
        XCTAssertEqual(ru(restoring.badgeText(at: at(5))), "восстановление · 5 с")
        // Тишина до 90 с — ещё не «нет ответа»: демон разбирает своё состояние.
        XCTAssertEqual(restoring.kind(at: at(89)), .loading)
        XCTAssertEqual(restoring.kind(at: at(90)), .stalled)
        XCTAssertEqual(
            ru(restoring.bannerText(at: at(90))),
            "восстановление: Docker не ответил за 1 мин 30 с…"
        )
    }

    func testPausedTickerKeepsTheNumber() {
        var ticker = self.ticker()
        ticker.timer.pause(at: at(20))
        XCTAssertEqual(ticker.waited(at: at(40)), 20)
        XCTAssertEqual(ru(ticker.bannerText(at: at(40))), "Docker загружается · 20 с")
        ticker.timer.resume(at: at(40))
        XCTAssertEqual(ru(ticker.bannerText(at: at(41))), "Docker загружается · 21 с")
    }

    func testTickerAnchorIsTheStopwatchAnchor() {
        let ticker = self.ticker()
        XCTAssertEqual(ticker.tickAnchor, start)
    }
}
