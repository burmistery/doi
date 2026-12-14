// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Ярлыки на домашнем экране: что значит ссылка, что нашлось по `id` и что делать
/// при неготовой среде.
///
/// Проверки держат три обещания ящика: переименование не ломает ярлык (ссылка по
/// `id`), удалённая запись даёт слова, а не тишину, и запуск при `booting` не
/// теряется.
final class ShortcutTests: XCTestCase {
    private func service(
        id: String,
        name: String? = nil,
        image: String = "nginx:alpine",
        ports: [String] = ["80:80"],
        volumes: [String] = [],
        environment: [String: String] = [:]
    ) -> CatalogService {
        CatalogService(
            id: id,
            title: "nginx",
            summary: image,
            image: image,
            category: .web,
            ports: ports,
            volumes: volumes,
            environment: environment,
            memoryLimitMB: 128,
            origin: .custom,
            displayName: name
        )
    }

    // MARK: - Разбор ссылки

    func testParsesPathForm() throws {
        let link = try XCTUnwrap(SteadDeepLink.parse("stead://container/custom-1a2b/start"))
        XCTAssertEqual(link.kind, .container)
        XCTAssertEqual(link.id, "custom-1a2b")
        XCTAssertEqual(link.action, .start)
    }

    func testParsesGroupWithoutActionAsOpen() throws {
        let link = try XCTUnwrap(SteadDeepLink.parse("stead://group/group-77"))
        XCTAssertEqual(link.kind, .group)
        XCTAssertEqual(link.id, "group-77")
        XCTAssertEqual(link.action, .open, "без действия ссылка только открывает карточку")
    }

    func testParsesQueryForm() throws {
        let link = try XCTUnwrap(
            SteadDeepLink.parse("stead://group?id=group-9&action=start")
        )
        XCTAssertEqual(link.kind, .group)
        XCTAssertEqual(link.id, "group-9")
        XCTAssertEqual(link.action, .start)
    }

    func testRoundTripBuildsSameLink() throws {
        let original = SteadDeepLink(kind: .container, id: "custom-1a2b", action: .start)
        let parsed = try XCTUnwrap(SteadDeepLink.parse(original.url.absoluteString))
        XCTAssertEqual(parsed, original)
    }

    func testRejectsForeignScheme() {
        XCTAssertNil(SteadDeepLink.parse("https://example.com/container/x/start"))
    }

    func testRejectsUnknownKindAndAction() {
        XCTAssertNil(SteadDeepLink.parse("stead://volume/abc/start"), "незнакомый вид — не наша ссылка")
        XCTAssertNil(SteadDeepLink.parse("stead://container/abc/detonate"), "незнакомое действие — отказ, а не догадка")
    }

    func testRejectsLinkWithoutID() {
        XCTAssertNil(SteadDeepLink.parse("stead://container"))
        XCTAssertNil(SteadDeepLink.parse("stead://container/start"))
    }

    // MARK: - Разрешение id → запись

    func testResolvesContainerByIDNotByName() {
        let nginx = service(id: "custom-1a2b", name: "Мой веб")
        let resolution = ShortcutResolver.resolve(
            SteadDeepLink(kind: .container, id: "custom-1a2b"),
            services: [nginx],
            groups: []
        )
        XCTAssertEqual(resolution, .container(nginx))
        XCTAssertEqual(resolution.services.map { $0.id }, ["custom-1a2b"])
        XCTAssertNil(resolution.failure)
    }

    func testRenamedServiceStillResolvesBecauseIDIsStable() throws {
        var web = service(id: "custom-1a2b", name: "Старое имя")
        let link = SteadDeepLink(kind: .container, id: "custom-1a2b", action: .start)
        XCTAssertEqual(ShortcutResolver.resolve(link, services: [web], groups: []).services.count, 1)
        // Переименование меняет только то, что видит человек.
        web.displayName = "Новое имя"
        let after = ShortcutResolver.resolve(link, services: [web], groups: [])
        XCTAssertEqual(after.service?.resolvedDisplayName, "Новое имя")
    }

    func testDeletedContainerGivesReasonNotSilence() {
        let resolution = ShortcutResolver.resolve(
            SteadDeepLink(kind: .container, id: "custom-gone"),
            services: [service(id: "custom-1a2b")],
            groups: []
        )
        XCTAssertEqual(resolution, .missing(kind: .container, id: "custom-gone"))
        XCTAssertEqual(resolution.failure?.key, "shortcut.missing.message")
        XCTAssertTrue(resolution.services.isEmpty)
    }

    func testGroupMembersFollowGroupOrderAndSkipDeleted() {
        let first = service(id: "s1", name: "Первый")
        let second = service(id: "s2", name: "Второй")
        let group = ServiceGroup(
            id: "group-1",
            name: "Стек",
            color: .teal,
            memberIDs: ["s2", "s-gone", "s1"]
        )
        let resolution = ShortcutResolver.resolve(
            SteadDeepLink(kind: .group, id: "group-1", action: .start),
            services: [first, second],
            groups: [group]
        )
        XCTAssertEqual(resolution.services.map { $0.id }, ["s2", "s1"], "порядок — как в группе")
        XCTAssertNil(resolution.failure)
    }

    func testEmptyGroupIsFailureWithReason() {
        let group = ServiceGroup(id: "group-2", name: "Пустая", color: .blue, memberIDs: ["s-gone"])
        let resolution = ShortcutResolver.resolve(
            SteadDeepLink(kind: .group, id: "group-2"),
            services: [],
            groups: [group]
        )
        XCTAssertEqual(resolution, .emptyGroup(group))
        XCTAssertEqual(resolution.failure?.key, "shortcut.group.empty")
    }

    func testMissingGroupIsReported() {
        let resolution = ShortcutResolver.resolve(
            SteadDeepLink(kind: .group, id: "group-404"),
            services: [],
            groups: []
        )
        XCTAssertEqual(resolution, .missing(kind: .group, id: "group-404"))
    }

    // MARK: - Что делать при неготовой среде

    func testStartsImmediatelyWhenEngineReady() {
        XCTAssertEqual(ShortcutLaunch.plan(isRunning: false, engineState: .ready), .startNow)
    }

    func testQueuesWhileEnvironmentIsLoading() {
        XCTAssertEqual(ShortcutLaunch.plan(isRunning: false, engineState: .booting), .queueUntilReady)
        XCTAssertEqual(ShortcutLaunch.plan(isRunning: false, engineState: .preparing), .queueUntilReady)
        XCTAssertTrue(LaunchPlan.queueUntilReady.waitsForEngine)
    }

    func testStoppedEngineGoesThroughUsualStart() {
        XCTAssertEqual(ShortcutLaunch.plan(isRunning: false, engineState: .stopped), .waitForEngine)
        XCTAssertEqual(ShortcutLaunch.plan(isRunning: false, engineState: .paused), .waitForEngine)
        XCTAssertEqual(ShortcutLaunch.plan(isRunning: false, engineState: .failed), .waitForEngine)
    }

    func testSecondTapDoesNotRestart() {
        XCTAssertEqual(ShortcutLaunch.plan(isRunning: true, engineState: .ready), .alreadyRunning)
        XCTAssertEqual(ShortcutLaunch.plan(isRunning: true, engineState: .booting), .alreadyRunning)
        XCTAssertFalse(LaunchPlan.alreadyRunning.waitsForEngine)
    }

    // MARK: - Отчёт по группе

    func testGroupReportCountsPartialFailure() {
        let services = (1...3).map { service(id: "s\($0)", name: "Участник \($0)") }
        let report = GroupStartReportBuilder.make(
            groupName: "Стек",
            requested: services,
            isLive: { $0.id != "s2" }
        )
        XCTAssertFalse(report.isComplete)
        XCTAssertEqual(report.started.count, 2)
        XCTAssertEqual(report.failed, ["Участник 2"])
        XCTAssertEqual(report.total, 3)
        XCTAssertEqual(report.message.key, "shortcut.group.report.partial")
        XCTAssertEqual(report.message.values.first, .number(2))
    }

    func testGroupReportQueuedMemberIsNotAFailure() {
        let services = (1...2).map { service(id: "s\($0)", name: "Участник \($0)") }
        let report = GroupStartReportBuilder.make(
            groupName: "Стек",
            requested: services,
            isLive: { _ in false },
            isQueued: { $0.id == "s1" }
        )
        XCTAssertEqual(report.started, ["Участник 1"])
        XCTAssertEqual(report.failed, ["Участник 2"])
    }

    func testGroupReportFullAndTotalFailure() {
        let services = (1...2).map { service(id: "s\($0)", name: "Участник \($0)") }
        let full = GroupStartReportBuilder.make(
            groupName: "Стек", requested: services, isLive: { _ in true }
        )
        XCTAssertTrue(full.isComplete)
        XCTAssertEqual(full.message.key, "shortcut.group.report.full")

        let none = GroupStartReportBuilder.make(
            groupName: "Стек", requested: services, isLive: { _ in false }
        )
        XCTAssertTrue(none.isTotalFailure)
        XCTAssertEqual(none.message.key, "shortcut.group.report.none")
    }

    // MARK: - Тексты есть в каталоге

    func testReportKeysExistInCatalog() {
        let catalog = StringsCatalog.bundled()
        let services = [service(id: "s1", name: "Участник 1")]
        let report = GroupStartReportBuilder.make(
            groupName: "Стек", requested: services, isLive: { _ in false }
        )
        let keys = [
            report.message.key,
            "shortcut.group.report.partial",
            "shortcut.group.report.full",
            "shortcut.missing.message",
            "shortcut.group.empty",
        ]
        for key in keys {
            XCTAssertNotEqual(catalog.text(key, language: "ru"), key, "нет строки \(key)")
            XCTAssertNotEqual(catalog.text(key, language: "en"), key, "нет английской строки \(key)")
        }
    }
}
