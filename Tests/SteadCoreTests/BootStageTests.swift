// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Этапы загрузки — то, чего в запуске #118 не было: по журналу было не видно,
/// на каком шаге стоит гость, и отказ звучал «Docker упал» там, где движок ещё
/// поднимал containerd.
final class BootStageTests: XCTestCase {
    func testGuestMarkersNameStages() {
        XCTAssertEqual(BootStage.stage(in: "stead: этап=containerd (запуск)"), .containerd)
        XCTAssertEqual(BootStage.stage(in: "stead: этап=dockerd"), .dockerd)
        XCTAssertEqual(BootStage.stage(in: "stead: docker отвечает — этап=ready (29.10.2)"), .ready)
        XCTAssertEqual(BootStage.stage(in: "stead: этап=openrc"), .openrc)
        XCTAssertEqual(BootStage.stage(in: "stead: этап=images (подключаю образы с ro-диска)"), .images)
        XCTAssertEqual(BootStage.stage(in: "stead: этап=образы"), .images)
    }

    /// Фоновый импорт образов идёт одновременно с dockerd и после его ответа:
    /// его строки не называют этап загрузки.
    func testBackgroundImageLinesAreNotStages() {
        let lines = [
            "stead: этап=dockerd",
            "stead: образы: подключаю codercom/code-server:latest, nginx:alpine… идёт 0 с (шаг ctr import)",
            "stead: образы: content-записей в containerd: 12",
            "stead: образы: метаданные и блобы импортированы за 90 с",
            "stead: docker отвечает — этап=ready (29.10.2)",
            "stead: образы: блобы на ro-диске подключены (bind-mount: 7)",
            "stead: образы: готово",
        ]
        for line in lines.dropFirst().dropLast() where line.contains("образы:") {
            XCTAssertNil(BootStage.stage(in: line), line)
        }
        XCTAssertEqual(BootStage.latest(in: lines), .ready)
        XCTAssertEqual(BootStage.latest(in: Array(lines.prefix(3))), .dockerd)
    }

    func testServiceLinesWithoutMarkerAreRead() {
        // Строки openrc и старой сборки гостя (без меток) тоже называют этап.
        XCTAssertEqual(BootStage.stage(in: "OpenRC is starting up"), .openrc)
        XCTAssertEqual(BootStage.stage(in: " * containerd ... [ ok ]"), .containerd)
        XCTAssertEqual(BootStage.stage(in: "stead: dockerd инициализируется, 30 с (попытка 1)"), .dockerd)
        XCTAssertEqual(BootStage.stage(in: "stead: docker отвечает на 2-й минуте"), .ready)
    }

    func testDiagnosticsLinesAreNotStages() {
        // Строки диагностики называют то, чего НЕТ. Принять их за этап — значит
        // объявить загрузку дошедшей до dockerd, когда его и не запускали.
        XCTAssertNil(BootStage.stage(in: "dockerd: не запущен"))
        XCTAssertNil(BootStage.stage(in: "containerd: не запущен"))
        XCTAssertNil(BootStage.stage(in: "stead: ~1 мин — containerd=нет dockerd=нет сокет=нет, API молчит"))
        XCTAssertNil(BootStage.stage(in: "Linux version 6.12.0-virt"))
    }

    func testLatestIsTheFurthestStageInTail() {
        let lines = [
            "OpenRC is starting up",
            " * containerd ... [ ok ]",
            "stead: dockerd инициализируется, 30 с (попытка 1)",
        ]
        XCTAssertEqual(BootStage.latest(in: lines), .dockerd)
        XCTAssertEqual(BootStage.latest(in: []), .kernel, "пустая консоль — это ещё ядро")
        XCTAssertEqual(BootStage.latest(in: ["мусор без этапов"]), .kernel)
    }

    func testSecondOpenRcStartIsCounted() {
        // Запуск #118: пауза на 12:02:37, и в 12:03:02 OpenRC стартовал заново —
        // гость перезапустился, а не продолжился.
        let once = ["OpenRC is starting up", " * containerd ... [ ok ]"]
        let twice = once + ["OpenRC is starting up"]
        XCTAssertEqual(BootStage.openrcStarts(in: once), 1)
        XCTAssertEqual(BootStage.openrcStarts(in: twice), 2)
    }

    func testStagesOnlyMoveForward() {
        XCTAssertLessThan(BootStage.kernel, BootStage.openrc)
        XCTAssertLessThan(BootStage.openrc, BootStage.containerd)
        XCTAssertLessThan(BootStage.containerd, BootStage.images)
        XCTAssertLessThan(BootStage.images, BootStage.dockerd)
        XCTAssertLessThan(BootStage.dockerd, BootStage.ready)
        XCTAssertEqual(BootStage.allCases.sorted(), BootStage.allCases)
    }
}
