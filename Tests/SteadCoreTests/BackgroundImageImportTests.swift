// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Фоновый импорт образов: dockerd уже отвечает, а `ctr import` ещё идёт.
/// По строкам консоли приложение отличает «образы подключаются» от «больше
/// никто ничего не делает», чтобы запуск контейнера ждал, а не падал.
final class BackgroundImageImportTests: XCTestCase {
    func testRunningFromProgressLines() {
        let lines = [
            "stead: этап=dockerd",
            "stead: образы: подключаю codercom/code-server:latest, nginx:alpine… идёт 0 с (шаг ctr import)",
            "stead: dockerd инициализируется, 15 с (попытка 1)",
            "stead: образы: подключаю codercom/code-server:latest, nginx:alpine… идёт 25 с (шаг ctr import)",
        ]
        XCTAssertTrue(BackgroundImageImport.isRunning(in: lines))
    }

    func testStopsAtReadyLine() {
        let lines = [
            "stead: образы: подключаю codercom/code-server:latest, nginx:alpine… идёт 0 с (шаг ctr import)",
            "stead: образы: метаданные и блобы импортированы за 90 с",
            "stead: образы: блобы на ro-диске подключены (bind-mount: 7)",
            "stead: образы: готово",
        ]
        XCTAssertFalse(BackgroundImageImport.isRunning(in: lines))
    }

    func testStopsAtError() {
        let lines = [
            "stead: образы: подключаю nginx:alpine… идёт 0 с (шаг ctr import)",
            "stead: образы: ошибка импорта: ctr import rc=1: boom",
        ]
        XCTAssertFalse(BackgroundImageImport.isRunning(in: lines))
    }

    func testWarmStartSkipAndPrepareLinesAreNotRunning() {
        let lines = [
            "stead: образы: расклад на ro-диске проверен (образов: 2, блобов: 7, привязано: 7)",
            "stead: образы: образ уже на месте — пропускаю импорт, 0 с",
            "stead: образы: готово",
        ]
        XCTAssertFalse(BackgroundImageImport.isRunning(in: lines))
    }

    func testNoImageLinesMeansNotRunning() {
        XCTAssertFalse(BackgroundImageImport.isRunning(in: []))
        XCTAssertFalse(BackgroundImageImport.isRunning(in: ["stead: dockerd инициализируется, 15 с"]))
    }
}
