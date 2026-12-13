// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Доступность кнопки «Запустить» зависит от состояния движка, а причина —
/// словами.
///
/// Дефект, который этим закрывается: в карточке контейнера висело «среда
/// загружается · 42 с» (время подъёма среды, к сервису отношения не имеет), а
/// кнопка «Запустить» до готовности среды была серой без объяснения — «нажал,
/// ничего не произошло». Требование владельца (карточка `t_c2846e49`): в
/// карточке нет состояния среды, кнопки недоступны до готовности, тап по серой
/// кнопке называет причину.
final class StartBlockTests: XCTestCase {
    func testOnlyReadyAndStoppedEnvironmentAllowStart() {
        XCTAssertTrue(StartBlock.of(.ready).isAllowed)
        // Docker по требованию: выключенный движок — не запрет, а повод поднять
        // его вместе с первым контейнером (`t_e9bce67f`).
        XCTAssertTrue(StartBlock.of(.stopped).isAllowed)
        for state in [EngineState.preparing, .booting, .paused, .failed] {
            let block = StartBlock.of(state)
            XCTAssertFalse(block.isAllowed, "\(state.rawValue): запуск до готовности Docker недопустим")
            XCTAssertNotNil(block.hint, "\(state.rawValue): серая кнопка обязана объяснить причину")
        }
    }

    func testLoadingEnvironmentSaysItIsLoading() {
        // Пока идёт подъём среды, подсказка — та же фраза, что и в баннере:
        // две разные формулировки одного состояния в одном приложении — шум.
        XCTAssertEqual(StartBlock.of(.preparing).hint, "Docker загружается")
        XCTAssertEqual(StartBlock.of(.booting).hint, "Docker загружается")
    }

    func testFailedEnvironmentPointsAtTheBanner() {
        // Причина отказа живёт в баннере над списком; подсказка кнопки ведёт
        // туда словами, а не молчит.
        XCTAssertEqual(StartBlock.of(.failed).hint, "Docker не запустился")
    }

    func testAllowedHasNoHintToRepeat() {
        // У готовой среды карточка не пишет ничего про загрузку: подсказки нет.
        XCTAssertNil(StartBlock.of(.ready).hint)
    }

    func testHintsDifferPerState() {
        // Состояния не сливаются в одно слово: пауза — не загрузка и не отказ.
        let hints = [EngineState.stopped, .preparing, .paused, .failed]
            .compactMap { StartBlock.of($0).hint }
        XCTAssertEqual(Set(hints).count, hints.count, "подсказки состояний должны различаться: \(hints)")
    }
}
