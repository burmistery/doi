// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

/// Ресурсы гостя: честный предел, отказ без отката, персистентность и
/// несовместимость снимка при смене RAM/ядер.
final class GuestResourcesTests: XCTestCase {
    /// Бюджет, в который помещается 3 ГБ гостя: 3072 + 384 + 256 = 3712.
    private let budget3GB = MemoryBudget(appLimitMB: 3712)
    /// Бюджет по факту устройства: гость не больше 1 ГБ.
    private let budget1GB = MemoryBudget(appLimitMB: 1664)

    // MARK: - Пределы и отказ

    func testThreeGigabytesAcceptedWhenBudgetFits() {
        let decision = ResourcePolicy.evaluate(memoryMB: 3072, cpuCount: 4, budget: budget3GB)
        XCTAssertEqual(decision, .accepted(GuestResources(memoryMB: 3072, cpuCount: 4)))
    }

    func testAboveBudgetRejectedWithNamedLimit() {
        let decision = ResourcePolicy.evaluate(memoryMB: 3328, cpuCount: 2, budget: budget3GB)
        guard case .rejected(let rejection) = decision else {
            return XCTFail("значение выше бюджета обязано отклоняться")
        }
        XCTAssertEqual(rejection, .memoryAboveLimit(requestedMB: 3328, limitMB: 3072))
        XCTAssertEqual(
            rejection.message,
            LocalizedMessage("resources.memory.limit", .number(3072)),
            "сообщение называет предел в МБ"
        )
        XCTAssertNil(decision.accepted, "отказ ничего не подрезает молча")
    }

    func testJetsamFallbackNamesHonestLimit() {
        // Без ответа системы потолок приложения оценён в 1536 МБ (гость 1536 МБ
        // убивался jetsam, 1024 МБ доживал). Из него вычитаются резерв QEMU и
        // приложения 384 МБ и запас 256 МБ: 1536 − 384 − 256 = 896 МБ, по шагу
        // 256 МБ — максимум 768 МБ.
        let budget = DeviceProfile(
            totalRAMBytes: 8_000_000_000,
            osMajorVersion: 26,
            modelIdentifier: "test",
            appMemoryLimitBytes: nil
        ).memoryBudget
        XCTAssertEqual(budget.appLimitMB, 1536)
        XCTAssertEqual(budget.maxGuestMemoryMB, 768)
        let decision = ResourcePolicy.evaluate(memoryMB: 3072, cpuCount: 4, budget: budget)
        XCTAssertEqual(decision.rejection, .memoryAboveLimit(requestedMB: 3072, limitMB: 768))
        XCTAssertEqual(
            decision.rejection?.message,
            LocalizedMessage("resources.memory.limit", .number(768)),
            "поле называет реальный максимум в МБ, а не «2 ГБ»"
        )
    }

    func testLegacyBudgetRejectsTwoGigabytesHonestly() {
        let decision = ResourcePolicy.evaluate(memoryMB: 2048, cpuCount: 2, budget: budget1GB)
        XCTAssertEqual(decision.rejection, .memoryAboveLimit(requestedMB: 2048, limitMB: 1024))
    }

    func testMemoryMinimumAndStep() {
        XCTAssertEqual(
            ResourcePolicy.evaluate(memoryMB: 256, cpuCount: 2, budget: budget3GB).rejection,
            .memoryBelowMinimum(requestedMB: 256, minimumMB: 512)
        )
        XCTAssertEqual(
            ResourcePolicy.evaluate(memoryMB: 1024 + 128, cpuCount: 2, budget: budget3GB).rejection,
            .memoryNotOnStep(requestedMB: 1152, stepMB: 256)
        )
    }

    func testCPUBounds() {
        XCTAssertEqual(
            ResourcePolicy.evaluate(memoryMB: 1024, cpuCount: 0, budget: budget3GB).rejection,
            .cpuBelowMinimum(requested: 0, minimum: 1)
        )
        XCTAssertEqual(
            ResourcePolicy.evaluate(memoryMB: 1024, cpuCount: 5, budget: budget3GB).rejection,
            .cpuAboveLimit(requested: 5, limit: 4)
        )
        XCTAssertEqual(
            ResourcePolicy.evaluate(memoryMB: 1024, cpuCount: 1, budget: budget3GB),
            .accepted(GuestResources(memoryMB: 1024, cpuCount: 1))
        )
    }

    func testDefaultGuestMemoryIs1024NotMaximum() {
        // Предел iOS 3456 МБ: гость может до 2816 МБ, но по умолчанию берём
        // 1024 МБ, а не максимум — при 2816 приложение у стенки jetsam.
        let budget = MemoryBudget(appLimitMB: 3456)
        XCTAssertEqual(budget.maxGuestMemoryMB, 2816)
        XCTAssertEqual(budget.recommendedGuestMemoryMB, 1024)
        XCTAssertEqual(
            DeviceProfile(
                totalRAMBytes: 8_000_000_000,
                osMajorVersion: 26,
                modelIdentifier: "test",
                appMemoryLimitBytes: 3_456_000_000
            ).memoryBudget.recommendedGuestMemoryMB,
            1024
        )
    }

    func testHighMemoryWarningNamesVerifiedBoundary() {
        XCTAssertNil(ResourcePolicy.highMemoryWarning(memoryMB: 1024), "1024 — рабочий дефолт")
        XCTAssertNil(ResourcePolicy.highMemoryWarning(memoryMB: MemoryBudget.minimumGuestMemoryMB))
        XCTAssertEqual(
            ResourcePolicy.highMemoryWarning(memoryMB: 1536),
            LocalizedMessage("resources.memory.warning"),
            "1536 — проверенная граница: система убивала приложение"
        )
        XCTAssertEqual(
            ResourcePolicy.highMemoryWarning(memoryMB: 2816),
            LocalizedMessage("resources.memory.warning"),
            "выбор 2816 МБ предупреждает о близости к пределу iOS"
        )
        XCTAssertEqual(
            ResourcePolicy.evaluate(memoryMB: 2816, cpuCount: 2, budget: MemoryBudget(appLimitMB: 3456)),
            .accepted(GuestResources(memoryMB: 2816, cpuCount: 2)),
            "пользовательское значение в пределах лимита применяется как есть"
        )
    }

    func testGigabyteLabel() {
        XCTAssertEqual(GuestResources.gigabytes(2048), "2")
        XCTAssertEqual(GuestResources.gigabytes(3072), "3")
        XCTAssertEqual(GuestResources.gigabytes(1536), "1.5")
    }

    // MARK: - Сообщения о применении и откате

    func testPendingNoticeNamesRequestedAndRunningMemory() {
        let notice = ResourcePolicy.pendingNotice(
            running: GuestResources(memoryMB: 2048, cpuCount: 2),
            requested: GuestResources(memoryMB: 3072, cpuCount: 2)
        )
        XCTAssertEqual(
            notice,
            LocalizedMessage("resources.pending.memory", .text("3"), .text("2"))
        )
    }

    func testPendingNoticeCPUAndBoth() {
        let cpu = ResourcePolicy.pendingNotice(
            running: GuestResources(memoryMB: 1024, cpuCount: 2),
            requested: GuestResources(memoryMB: 1024, cpuCount: 4)
        )
        XCTAssertEqual(cpu, LocalizedMessage("resources.pending.cpu", .number(4), .number(2)))
        XCTAssertNil(ResourcePolicy.pendingNotice(
            running: GuestResources(memoryMB: 1024, cpuCount: 2),
            requested: GuestResources(memoryMB: 1024, cpuCount: 2)
        ))
    }

    func testRollbackReturnsLastWorkingConfiguration() {
        let working = GuestResources(memoryMB: 1024, cpuCount: 2)
        let failed = GuestResources(memoryMB: 3072, cpuCount: 4)
        XCTAssertEqual(
            ResourcePolicy.rollback(failed: failed, working: working, budget: budget3GB),
            working
        )
        XCTAssertNil(
            ResourcePolicy.rollback(failed: failed, working: nil, budget: budget3GB),
            "нечему учиться — рабочего значения нет"
        )
        XCTAssertNil(
            ResourcePolicy.rollback(failed: working, working: working, budget: budget3GB),
            "совпадает — возвращаться некуда"
        )
        XCTAssertNil(
            ResourcePolicy.rollback(
                failed: failed,
                working: GuestResources(memoryMB: 3072, cpuCount: 4),
                budget: budget1GB
            ),
            "рабочее значение тоже вне бюджета — не обещаем невозможное"
        )
        let bigBudget = MemoryBudget(appLimitMB: 3456)
        XCTAssertNil(
            ResourcePolicy.rollback(
                failed: GuestResources(memoryMB: 1536, cpuCount: 2),
                working: GuestResources(memoryMB: 2816, cpuCount: 2),
                budget: bigBudget
            ),
            "максимум 2816 при откате не выбирается: именно он упирается в jetsam"
        )
    }

    func testMemoryProposalDoesNotOverrideFixedResources() {
        let defaults = makeDefaults()
        let store = GuestResourceStore(defaults: defaults)
        store.save(GuestResources(memoryMB: 1536, cpuCount: 2))
        XCTAssertNil(store.loadProposal())
        let proposal = MemoryProposal(failedMB: 1536, proposedMB: 1024)
        store.saveProposal(proposal)
        XCTAssertEqual(GuestResourceStore(defaults: defaults).loadProposal(), proposal)
        XCTAssertEqual(
            store.load(budget: budget3GB),
            GuestResources.fixed,
            "старое предложение и сохранённый выбор не подменяют фиксированные ресурсы"
        )
        XCTAssertNil(store.loadProposal(), "миграция молча убирает прежнее предложение")
        XCTAssertEqual(
            proposal.notice,
            LocalizedMessage("boot.memory.reduced", .number(1536), .number(1024))
        )
    }

    func testRollbackNoticeNamesBothConfigurations() {
        let notice = ResourcePolicy.rollbackNotice(
            failed: GuestResources(memoryMB: 3072, cpuCount: 4),
            restored: GuestResources(memoryMB: 1024, cpuCount: 2)
        )
        XCTAssertEqual(
            notice,
            LocalizedMessage("resources.rollback", .text("3"), .number(4), .text("1"), .number(2))
        )
    }

    // MARK: - Фиксированные ресурсы и игнорирование старого выбора

    private func makeDefaults(_ name: String = #function) -> UserDefaults {
        let suite = "GuestResourcesTests.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // SteadCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // корень пакета
    }

    func testFixedVMResourcesAre2048MBAndTwoCores() {
        XCTAssertEqual(GuestResources.fixedMemoryMB, 2048)
        XCTAssertEqual(GuestResources.fixedCPUCount, 2)
        XCTAssertEqual(GuestResources.fixed, GuestResources(memoryMB: 2048, cpuCount: 2))
        let config = SectionBudget(
            guestMemoryMB: GuestResources.fixed.memoryMB,
            cpuCount: GuestResources.fixed.cpuCount
        )
        XCTAssertEqual(config.guestMemoryMB, 2048, "конфиг ВМ — фиксированные 2048 МБ")
        XCTAssertEqual(config.cpuCount, 2, "конфиг ВМ — фиксированные 2 vCPU")
    }

    func testSavedOldValuesAreIgnoredAndMigratedToFixed() {
        let defaults = makeDefaults()
        let store = GuestResourceStore(defaults: defaults)
        store.save(GuestResources(memoryMB: 3072, cpuCount: 4))
        defaults.set(1024, forKey: GuestResourceStore.legacyMemoryKey)
        defaults.set(4, forKey: GuestResourceStore.legacyCPUKey)
        XCTAssertEqual(
            GuestResourceStore(defaults: defaults).load(budget: budget3GB),
            GuestResources.fixed,
            "сохранённые старые значения пользователя игнорируются"
        )
        let migrated = defaults.data(forKey: GuestResourceStore.resourcesKey)
            .flatMap { try? JSONDecoder().decode(GuestResources.self, from: $0) }
        XCTAssertEqual(migrated, GuestResources.fixed, "миграция без запроса пишет фиксированную конфигурацию")
        XCTAssertNil(defaults.object(forKey: GuestResourceStore.legacyMemoryKey))
        XCTAssertNil(defaults.object(forKey: GuestResourceStore.legacyCPUKey))
    }

    func testWorkingConfigurationRoundtrip() {
        let defaults = makeDefaults()
        let store = GuestResourceStore(defaults: defaults)
        XCTAssertNil(store.loadWorking())
        store.saveWorking(GuestResources(memoryMB: 1024, cpuCount: 2))
        XCTAssertEqual(
            GuestResourceStore(defaults: defaults).loadWorking(),
            GuestResources(memoryMB: 1024, cpuCount: 2)
        )
    }

    func testStoredValueIsIgnoredEvenIfItDidNotFitOldBudget() {
        let defaults = makeDefaults()
        let store = GuestResourceStore(defaults: defaults)
        store.save(GuestResources(memoryMB: 3072, cpuCount: 4))
        XCTAssertEqual(
            store.load(budget: budget1GB),
            GuestResources.fixed,
            "старое значение отклонённого размера тоже заменяется фиксированным"
        )
    }

    func testResourceSelectionFieldsAreAbsentFromUI() throws {
        let views = try String(
            contentsOf: root.appendingPathComponent("App/Sources/Stead/Views.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(views.contains("ResourcesView"), "экрана выбора ресурсов больше нет")
        XCTAssertFalse(views.contains("settings.resources"), "входа «Ресурсы» в настройках больше нет")
        XCTAssertFalse(views.contains("resources.memory.label"), "ползунка памяти в UI нет")
        XCTAssertFalse(views.contains("resources.cores.section"), "выбора ядер в UI нет")
        let about = try String(
            contentsOf: root.appendingPathComponent("App/Sources/Stead/AboutView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(about.contains("about.docker.resources"))
        XCTAssertTrue(about.contains("GuestResources.fixedMemoryMB"))
        XCTAssertTrue(about.contains("GuestResources.fixedCPUCount"))
    }

    // MARK: - Снимки несовместимы при смене ресурсов

    private let fingerprint = RuntimeFingerprint(
        appVersion: "1.0",
        qemuVersion: "9.2.0",
        guestImageDigest: "sha256:abc"
    )

    private func manifest(memory: Int, cpus: Int) -> SnapshotManifest {
        SnapshotManifest(
            fingerprint: fingerprint,
            memoryMB: memory,
            cpuCount: cpus,
            diskSizeGB: 8,
            createdAt: Date(timeIntervalSince1970: 0),
            valid: true,
            disks: [SnapshotDisk(fileName: "guest.img", format: "raw")],
            stateBytes: 100
        )
    }

    func testSnapshotIncompatibleWhenRAMChanges() {
        let decision = SnapshotPolicy.decide(
            snapshot: manifest(memory: 2048, cpus: 2),
            currentFingerprint: fingerprint,
            requestedMemoryMB: 3072,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 8,
            currentDisks: [SnapshotDisk(fileName: "guest.img", format: "raw")]
        )
        XCTAssertEqual(decision, .coldBoot(reason: .resourcesChanged))
    }

    func testSnapshotIncompatibleWhenCPUsChange() {
        let decision = SnapshotPolicy.decide(
            snapshot: manifest(memory: 2048, cpus: 2),
            currentFingerprint: fingerprint,
            requestedMemoryMB: 2048,
            requestedCPUCount: 4,
            requestedDiskSizeGB: 8,
            currentDisks: [SnapshotDisk(fileName: "guest.img", format: "raw")]
        )
        XCTAssertEqual(decision, .coldBoot(reason: .resourcesChanged))
    }

    func testSnapshotRestoresWhenResourcesMatch() {
        let decision = SnapshotPolicy.decide(
            snapshot: manifest(memory: 2048, cpus: 4),
            currentFingerprint: fingerprint,
            requestedMemoryMB: 2048,
            requestedCPUCount: 4,
            requestedDiskSizeGB: 8,
            currentDisks: [SnapshotDisk(fileName: "guest.img", format: "raw")]
        )
        XCTAssertEqual(decision, .restoreSnapshot)
    }

    /// Смена ресурсов делает снимок несовместимым, но не мусором: при откате
    /// к прежним ресурсам он снова подходит, поэтому при холодном старте с
    /// новыми ресурсами его не удаляют.
    func testResourcesChangedKeepsSnapshotForRollback() {
        let diagnosis = SnapshotGate.diagnose(
            capability: SnapshotCapability(
                disks: [SnapshotDisk(fileName: "guest.img", format: "raw")],
                saveMethod: .fileMigration,
                canRestore: true
            ),
            stateBytes: 100,
            partialBytes: nil,
            manifest: manifest(memory: 2048, cpus: 2),
            manifestError: nil,
            currentFingerprint: fingerprint,
            requestedMemoryMB: 3072,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 8
        )
        XCTAssertEqual(diagnosis.primary, .stale(.resourcesChanged))
        XCTAssertEqual(
            diagnosis.primary?.warrantsDiscard,
            false,
            "снимок прежней конфигурации нужен для отката"
        )
    }

    func testUpdatedAppStillDiscardsStaleSnapshot() {
        let diagnosis = SnapshotGate.diagnose(
            capability: SnapshotCapability(
                disks: [SnapshotDisk(fileName: "guest.img", format: "raw")],
                saveMethod: .fileMigration,
                canRestore: true
            ),
            stateBytes: 100,
            partialBytes: nil,
            manifest: manifest(memory: 2048, cpus: 2),
            manifestError: nil,
            currentFingerprint: RuntimeFingerprint(
                appVersion: "2.0",
                qemuVersion: "9.2.0",
                guestImageDigest: "sha256:abc"
            ),
            requestedMemoryMB: 2048,
            requestedCPUCount: 2,
            requestedDiskSizeGB: 8
        )
        XCTAssertEqual(diagnosis.primary?.warrantsDiscard, true)
    }
}
