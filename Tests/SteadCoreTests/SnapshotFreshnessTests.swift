// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Правило «писать состояние или не писать» проверяется без телефона и без
/// QEMU: это чистая функция над двумя фактами — менялось ли состояние и лежит
/// ли снимок на диске.
///
/// Владелец увидел обратное на живом прогоне: сразу после `snapshot.restore`
/// приложение снова снимало 350 МБ. Поэтому «после восстановления — пропуск»
/// здесь не пожелание, а утверждение теста.
final class SnapshotFreshnessTests: XCTestCase {
    /// Строка журнала по-русски: ядро отдаёт ключ и аргументы, слова выбирает
    /// приложение.
    private func ruText(_ message: LocalizedMessage?) -> String {
        guard let message else { return "" }
        return message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    // MARK: - Флаг «состояние менялось»

    func testNewSessionStartsDirty() {
        // После убийства процесса правды о состоянии нет ни у кого: лишняя
        // запись дешевле, чем пропущенная.
        XCTAssertTrue(SnapshotFreshness().isDirty)
        XCTAssertNil(SnapshotFreshness().lastChange)
    }

    func testSavedClearsDirtyAndChangeSetsIt() {
        var freshness = SnapshotFreshness(isDirty: true)
        freshness.changed(.containers)
        XCTAssertTrue(freshness.isDirty)
        XCTAssertEqual(freshness.lastChange, .containers)

        freshness.saved()
        XCTAssertFalse(freshness.isDirty)
        XCTAssertNil(freshness.lastChange, "после снимка причин «грязно» больше нет")

        freshness.changed(.images)
        XCTAssertTrue(freshness.isDirty)
        XCTAssertEqual(freshness.lastChange, .images)
    }

    func testCleanFreshnessIgnoresChangeInInitializer() {
        // `isDirty: false` и причина одновременно — противоречие; причина
        // обязана исчезнуть, иначе журнал назовёт изменение, которого нет.
        let freshness = SnapshotFreshness(isDirty: false, lastChange: .volumes)
        XCTAssertFalse(freshness.isDirty)
        XCTAssertNil(freshness.lastChange)
    }

    // MARK: - Решение о записи

    func testColdBootAlwaysSavesBasePoint() {
        // Холодный старт — это первый запуск или сброс состояния: снимка нет
        // по определению, и без базовой точки убийство сразу после готовности
        // даёт холодную загрузку.
        for dirty in [true, false] {
            let decision = SnapshotSavePolicy.decide(
                origin: .coldBoot,
                freshness: SnapshotFreshness(isDirty: dirty),
                snapshotOnDisk: dirty
            )
            XCTAssertTrue(decision.saves)
            XCTAssertNil(decision.journalLine, "запись называет себя строкой «начинаю»")
        }
    }

    func testRestoredNeverSavesAtStartup() {
        // Снимок только что восстановили: перезапись тех же 350 МБ — износ
        // флеша и задержка на каждом старте.
        let decision = SnapshotSavePolicy.decide(
            origin: .restored,
            freshness: SnapshotFreshness(isDirty: false),
            snapshotOnDisk: false
        )
        XCTAssertFalse(decision.saves)
        XCTAssertEqual(
            ruText(decision.journalLine),
            "snapshot.save: пропуск, причина=снимок только что восстановлен — перезаписывать нечего"
        )
    }

    func testLeavingScreenSavesWhenStateChanged() {
        var freshness = SnapshotFreshness(isDirty: false)
        freshness.changed(.containers)
        let decision = SnapshotSavePolicy.decide(
            origin: .leavingScreen,
            freshness: freshness,
            snapshotOnDisk: true
        )
        XCTAssertTrue(decision.saves)
        XCTAssertNil(decision.journalLine)
    }

    func testLeavingScreenSkipsWhenNothingChanged() {
        let decision = SnapshotSavePolicy.decide(
            origin: .leavingScreen,
            freshness: SnapshotFreshness(isDirty: false),
            snapshotOnDisk: true
        )
        XCTAssertFalse(decision.saves)
        // Требование владельца дословно: по этой строке видно, что записи не
        // было не из-за отказа.
        XCTAssertEqual(ruText(decision.journalLine), "snapshot.save: пропуск, причина=состояние не менялось")
    }

    func testLeavingScreenSavesWhenSnapshotIsGone() {
        // После восстановления файл состояния израсходован и удалён. Чистый
        // флаг здесь не повод молчать: без записи следующий старт будет
        // холодным.
        let decision = SnapshotSavePolicy.decide(
            origin: .leavingScreen,
            freshness: SnapshotFreshness(isDirty: false),
            snapshotOnDisk: false
        )
        XCTAssertTrue(decision.saves)
    }

    // MARK: - Строки журнала

    func testSkipJournalLinesHaveSingleFormat() {
        // Карточка: «любой пропуск — в журнал: snapshot.save: пропуск, причина=…».
        for line in [
            SnapshotJournal.saveSkippedUnchanged(),
            SnapshotJournal.saveSkippedRestored(),
            SnapshotJournal.saveSkipped(.untranslated("Docker ещё не готов"), code: "engine-not-ready"),
        ] {
            XCTAssertTrue(
                ruText(line).hasPrefix("snapshot.save: пропуск, причина="),
                "единый формат пропуска: \(ruText(line))"
            )
        }
    }

    func testChangeDescriptionsAreReadable() {
        // Слова идут в журнал и в разбор; машинные имена там не нужны.
        for change in [
            SnapshotFreshness.Change.containers,
            .images,
            .volumes,
            .settings,
            .command,
        ] {
            let text = ruText(change.message)
            XCTAssertFalse(text.isEmpty)
            XCTAssertFalse(text.contains(change.rawValue), "описание — словами, а не кодом")
        }
    }
}
