// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Кэш портов `ports.json`: удаление освобождает номер и в файле.
///
/// `t_b2002cb4`: сервис убирали из памяти, а файл оставался — и после
/// перезапуска приложения удалённый сервис продолжал держать свой порт.
final class PortBookTests: XCTestCase {
    /// Закрепили номер, удалили сервис — в том, что попадёт в файл, записи нет.
    func testForgetRemovesThePortFromTheStoredFile() throws {
        var book = PortBook()
        book.set(5230, for: "s1")
        XCTAssertEqual(book.port(for: "s1"), 5230)

        book.forget(serviceID: "s1")
        XCTAssertNil(book.port(for: "s1"))

        let restored = try PortBook(jsonData: book.jsonData())
        XCTAssertNil(restored.port(for: "s1"))
    }

    /// Файл остался от прошлой версии: первый же пересчёт выбрасывает запись
    /// сервиса, которого больше нет.
    func testPruneDropsRecordOfDeletedService() throws {
        let stale = try JSONEncoder().encode(["s1": 5230, "s2": 8080])
        var book = try PortBook(jsonData: stale)

        let changed = book.prune(knownServices: ["s2"])
        XCTAssertTrue(changed)
        XCTAssertNil(book.port(for: "s1"))
        XCTAssertEqual(book.port(for: "s2"), 8080)

        let restored = try PortBook(jsonData: book.jsonData())
        XCTAssertEqual(restored.ports, ["s2": 8080])
    }

    /// Нечего выбрасывать — файл не переписываем (лишних записей на диск нет).
    func testPruneKeepsFileWhenNothingChanged() {
        var book = PortBook(ports: ["s1": 5230])
        XCTAssertFalse(book.prune(knownServices: ["s1"]))
        XCTAssertEqual(book.port(for: "s1"), 5230)
    }

    /// Номер ниже порога телефона не публикуется и в кэше не держится.
    func testPortBelowDeviceFloorIsDropped() throws {
        let stale = try JSONEncoder().encode(["s1": 80, "s2": 5230])
        let book = try PortBook(jsonData: stale)
        XCTAssertNil(book.port(for: "s1"))
        XCTAssertEqual(book.port(for: "s2"), 5230)
    }

    /// Закрепить неподходящий номер нельзя: сервис останется без записи, и
    /// номер подберётся заново.
    func testSetIgnoresUnpublishablePort() {
        var book = PortBook(ports: ["s1": 5230])
        book.set(80, for: "s1")
        XCTAssertNil(book.port(for: "s1"))
    }

    /// Формат файла не изменился: старый `ports.json` читается как прежде.
    func testFileFormatStaysPlainDictionary() throws {
        var book = PortBook()
        book.set(5230, for: "t_abc")
        let data = try book.jsonData()
        let raw = try JSONSerialization.jsonObject(with: data) as? [String: Int]
        XCTAssertEqual(raw, ["t_abc": 5230])
    }
}
