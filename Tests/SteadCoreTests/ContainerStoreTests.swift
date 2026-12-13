// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Список контейнеров из хранилища на iPhone: три состояния — движка нет,
/// движок есть, хранилище пустое. Ни один тест не ходит в docker.
final class ContainerStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("container-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var store: ContainerStore {
        ContainerStore(directory: root.appendingPathComponent("Store", isDirectory: true))
    }

    private func container(
        id: String,
        name: String,
        image: String,
        state: ContainerStatus,
        service: String? = nil
    ) -> ContainerSummary {
        var labels: [String: String] = [:]
        if let service { labels["stead.service"] = service }
        return ContainerSummary(id: id, names: ["/\(name)"], image: image, state: state, labels: labels)
    }

    // MARK: - Движка нет

    func testRowsComeFromStorageWhenEngineStopped() {
        let stored = [
            ContainerRecord(id: "aaa", name: "nginx", image: "nginx:alpine", serviceID: "web"),
            ContainerRecord(name: "redis-local", image: "redis:7")
        ]

        let rows = ContainerList.rows(stored: stored, live: nil, engine: .stopped)

        XCTAssertEqual(rows.map(\.name), ["nginx", "redis-local"], "список берётся из хранилища, без docker")
        XCTAssertEqual(rows.map(\.image), ["nginx:alpine", "redis:7"])
        XCTAssertEqual(rows.map(\.state), [.unknown, .unknown], "без движка состояние неизвестно")
        XCTAssertEqual(rows.first?.serviceID, "web", "владелец из своей записи")
    }

    func testEngineStoppedIgnoresStaleLiveAnswer() {
        // Снимок в памяти остался от прошлого ответа: выдавать его за текущее
        // состояние нельзя — среда остановлена.
        let stored = [ContainerRecord(id: "aaa", name: "nginx", image: "nginx:alpine")]
        let live = [container(id: "aaa", name: "nginx", image: "nginx:alpine", state: .running)]

        let rows = ContainerList.rows(stored: stored, live: live, engine: .stopped)

        XCTAssertEqual(rows.map(\.state), [.unknown])
        XCTAssertFalse(rows[0].state.isRunning, "«работает» без движка — неправда")
    }

    func testNoteOnlyWhenEngineIsNotRunning() {
        XCTAssertEqual(ContainerList.note(engine: .stopped), "Docker не запущен — состояние неизвестно")
        XCTAssertEqual(ContainerList.note(engine: .failed), ContainerList.engineStoppedNote)
        XCTAssertNil(ContainerList.note(engine: .booting), "пока среда грузится, у экрана своя строка")
        XCTAssertNil(ContainerList.note(engine: .ready))
        XCTAssertNil(ContainerList.note(engine: .paused))
    }

    // MARK: - Движок есть

    func testRowsComeFromEngineWhenReady() {
        let stored = [ContainerRecord(id: "aaa", name: "nginx", image: "nginx:alpine", serviceID: "web")]
        let live = [
            container(id: "aaa", name: "nginx", image: "nginx:1.27", state: .running),
            container(id: "bbb", name: "redis", image: "redis:7", state: .exited)
        ]

        let rows = ContainerList.rows(stored: stored, live: live, engine: .ready)

        XCTAssertEqual(rows.map(\.name), ["nginx", "redis"], "список — ответ движка")
        XCTAssertEqual(rows.map(\.state), [.known(.running), .known(.exited)], "состояние из docker")
        XCTAssertEqual(rows[0].image, "nginx:1.27", "образ — из ответа движка, не из записи")
        XCTAssertEqual(rows[0].serviceID, "web", "своя запись даёт владельца")
        XCTAssertNil(rows[1].serviceID, "у контейнера без сервиса владельца нет")
    }

    func testEngineReadyWithoutAnswerFallsBackToStorage() {
        // Готовность есть, а ответа ещё нет: показываем сохранённый список.
        let stored = [ContainerRecord(id: "aaa", name: "nginx", image: "nginx:alpine")]

        let rows = ContainerList.rows(stored: stored, live: nil, engine: .ready)

        XCTAssertEqual(rows.map(\.name), ["nginx"])
        XCTAssertEqual(rows.map(\.state), [.unknown])
    }

    // MARK: - Пустое хранилище

    func testEmptyStorageAndNoEngineGivesEmptyList() {
        let rows = ContainerList.rows(stored: [], live: nil, engine: .stopped)

        XCTAssertTrue(rows.isEmpty, "пустое хранилище — пустой список, а не выдумка")
    }

    func testEmptyStorageAndReadyEngineKeepsEngineList() {
        let live = [container(id: "aaa", name: "nginx", image: "nginx:alpine", state: .created)]

        let rows = ContainerList.rows(stored: [], live: live, engine: .ready)

        XCTAssertEqual(rows.map(\.name), ["nginx"])
        XCTAssertEqual(rows.map(\.state), [.known(.created)])
    }

    // MARK: - Хранилище

    func testStoreRoundTrip() throws {
        let records = [
            ContainerRecord(id: "aaa", name: "nginx", image: "nginx:alpine", serviceID: "web"),
            ContainerRecord(name: "redis-local", image: "redis:7")
        ]

        try store.save(records)

        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL.path))
        XCTAssertEqual(try store.load(), records, "запись и чтение — один и тот же список")
    }

    func testSaveOverwritesPreviousList() throws {
        try store.save([ContainerRecord(id: "aaa", name: "nginx", image: "nginx:alpine")])
        try store.save([ContainerRecord(id: "bbb", name: "redis", image: "redis:7")])

        XCTAssertEqual(try store.load().map(\.name), ["redis"], "движок перечислил всё — прежние записи устарели")
    }

    func testMissingFileIsEmptyListNotError() throws {
        XCTAssertEqual(try store.load(), [], "файла ещё нет — это не поломка")
    }

    func testBrokenFileIsReportedNotSwallowed() throws {
        try store.save([])
        try Data("{не json".utf8).write(to: store.fileURL)

        XCTAssertThrowsError(try store.load()) { error in
            guard case ContainerStore.StoreError.unreadable = error else {
                return XCTFail("ожидали unreadable, получили \(error)")
            }
        }
    }

    func testRecordWithoutIDUsesNameAsKey() {
        let record = ContainerRecord(name: "redis-local", image: "redis:7")

        XCTAssertEqual(record.identifier, "name:redis-local")
        XCTAssertNil(
            ContainerList.rows(stored: [record], live: nil, engine: .stopped).first?.containerID,
            "id нет — значит его и не показываем"
        )
    }
}
