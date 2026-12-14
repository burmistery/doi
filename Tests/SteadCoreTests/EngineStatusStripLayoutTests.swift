// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Доказательство раскладки верхней полосы: элементы не наезжают друг на друга
/// ни на одном размере экрана и шрифта, кнопка действия остаётся нажимаемой, а
/// высота полосы не зависит от состояния Docker.
///
/// Владелец: «полоска состояния наверху перекрывает кнопки создания контейнера и
/// настроек. Сделай их одним блоком» и «полоса не дёргается при смене статуса».
/// Устройство проверяет глазами, пересечение фреймов — здесь.
final class EngineStatusStripLayoutTests: XCTestCase {

    /// Все состояния индикатора, какие бывают: работаем, не запущен, на паузе,
    /// поднимается (с секундами и без), гасится, отказ.
    private var statuses: [EngineStatus] {
        [
            .running,
            .stopped,
            .paused,
            .starting(seconds: nil),
            .starting(seconds: 12),
            .stopping,
            .failed(reason: .text("engine.failure.no.answer")),
        ]
    }

    /// Ширины, на которых полоса действительно живёт: iPhone SE (320 pt),
    /// компактные и крупные iPhone, обе ориентации SE и Pro Max, iPad
    /// (половина экрана и весь).
    private let widths: [Double] = [320, 375, 390, 430, 568, 667, 812, 1024, 1366]

    /// Высоты строки подписи: обычный размер и accessibility-размеры — при
    /// масштабе 3.1 footnote выходит около 55 pt (18 × 3.1).
    private let lineHeights: [Double] = [18, 24, 33, 44, 55]

    /// Ширина кнопки «Запустить» в разных шрифтах (bordered, mini → regular).
    private let actionWidths: [Double] = [92, 110, 140, 180, 220]

    // MARK: - Высота не дёргается

    func testHeightDoesNotDependOnStatus() {
        for lineHeight in lineHeights {
            for lines in [1, 2] {
                let heights = statuses.map { status -> Double in
                    let layout = EngineStatusStripLayout.layout(
                        width: 390,
                        lineHeight: lineHeight,
                        lines: lines,
                        actionWidth: status.offersStart ? 110 : nil
                    )
                    return layout.height
                }
                XCTAssertEqual(
                    Set(heights).count, 1,
                    "при строке \(lineHeight) и \(lines) строках высота полосы обязана быть одной: \(heights)"
                )
                XCTAssertGreaterThan(heights[0], 0)
            }
        }
    }

    func testHeightGrowsWithLineHeightButNotBeyondTheStrip() {
        for lines in [1, 2] {
            let small = EngineStatusStripLayout.height(lineHeight: 18, lines: lines)
            let large = EngineStatusStripLayout.height(lineHeight: 55, lines: lines)
            XCTAssertGreaterThan(large, small)
            // Полоса не тоньше площадки, по которой жмут, чтобы открыть «Состояние».
            XCTAssertGreaterThanOrEqual(small, EngineStatusStripLayout.minHeight)
        }
        // Две строки — выше одной: на крупном шрифте подпись переносится, и полоса
        // обязана дать ей место, а не срезать вторую строку.
        XCTAssertGreaterThan(
            EngineStatusStripLayout.height(lineHeight: 33, lines: 2),
            EngineStatusStripLayout.height(lineHeight: 33, lines: 1)
        )
    }

    // MARK: - Ничего не наезжает

    func testLabelAndActionNeverIntersect() throws {
        for width in widths {
            for lineHeight in lineHeights {
                for lines in [1, 2] {
                    for actionWidth in actionWidths {
                        let layout = EngineStatusStripLayout.layout(
                            width: width,
                            lineHeight: lineHeight,
                            lines: lines,
                            actionWidth: actionWidth
                        )
                        let action = try! XCTUnwrap(layout.action)
                        XCTAssertFalse(
                            layout.label.intersects(action),
                            "подпись и кнопка наехали: ширина \(width), строка \(lineHeight), "
                                + "строк \(lines), кнопка \(actionWidth)"
                        )
                        // Подпись слева, кнопка справа и обе внутри полосы.
                        XCTAssertLessThanOrEqual(layout.label.minX, action.minX)
                        XCTAssertGreaterThanOrEqual(
                            layout.label.minX, EngineStatusStripLayout.horizontalPadding
                        )
                        XCTAssertLessThanOrEqual(action.maxX, width - EngineStatusStripLayout.horizontalPadding + 0.001)
                        XCTAssertLessThanOrEqual(action.maxY, layout.height + 0.001)
                    }
                }
            }
        }
    }

    func testLabelKeepsReadableWidthWhenActionIsWide() throws {
        for width in widths where width >= 320 {
            let layout = EngineStatusStripLayout.layout(
                width: width, lineHeight: 55, lines: 2, actionWidth: 320
            )
            XCTAssertGreaterThanOrEqual(
                layout.label.width, EngineStatusStripLayout.minLabelWidth,
                "на ширине \(width) кнопка отобрала у подписи всё"
            )
            XCTAssertFalse(layout.label.intersects(try! XCTUnwrap(layout.action)))
        }
    }

    // MARK: - Кнопка остаётся нажимаемой

    func testActionKeepsTapTarget() throws {
        for width in widths where width >= 320 {
            for actionWidth in actionWidths {
                let layout = EngineStatusStripLayout.layout(
                    width: width, lineHeight: 33, lines: 2, actionWidth: actionWidth
                )
                let action = try! XCTUnwrap(layout.action)
                // Кнопка не сжимается ниже площадки касания, пока полоса шире неё.
                XCTAssertGreaterThanOrEqual(action.width, AccessibleLayout.tapTarget)
                XCTAssertGreaterThanOrEqual(action.height, AccessibleLayout.tapTarget)
            }
        }
    }

    func testNoActionMeansLabelTakesWholeStrip() {
        for width in widths {
            let layout = EngineStatusStripLayout.layout(
                width: width, lineHeight: 18, lines: 1, actionWidth: nil
            )
            XCTAssertNil(layout.action)
            XCTAssertEqual(
                layout.label.width,
                width - EngineStatusStripLayout.horizontalPadding * 2,
                accuracy: 0.001
            )
        }
    }

    // MARK: - Крупный текст переносит подпись

    func testAccessibilityTextWrapsLabel() {
        XCTAssertEqual(EngineStatusStripLayout.labelLines(accessibilityText: false), 1)
        XCTAssertEqual(EngineStatusStripLayout.labelLines(accessibilityText: true), 2)
        XCTAssertEqual(
            EngineStatusStripLayout.layout(width: 320, lineHeight: 55, lines: 2, actionWidth: 140).lines,
            2
        )
    }
}
