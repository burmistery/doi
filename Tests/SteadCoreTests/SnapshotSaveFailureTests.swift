// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Причина отказа сохранения состояния обязана быть **названной**: карточка
/// требует один понятный код на каждый случай (нет места, оборвано, нет qcow2,
/// таймаут). Эти тесты держат набор кодов и то, что они доезжают до журнала.
final class SnapshotSaveFailureTests: XCTestCase {
    /// Текст сообщения ядра по-русски: ядро отдаёт ключ и аргументы, слова
    /// выбирает приложение.
    private func ru(_ message: LocalizedMessage) -> String {
        let text = message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
        XCTAssertNotEqual(text, message.key, "у ключа «\(message.key)» нет строки в каталоге")
        return text
    }
    /// Текст без проверки ключа: причина от движка переводить нечего, и её
    /// текст совпадает с ключом (`untranslated`).
    private func plain(_ message: LocalizedMessage) -> String {
        message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    /// Все причины, какие бывают. Новый случай в движке обязан попасть сюда:
    /// без этого он молча станет `unknown` и «причина не названа».
    private let everyFailure: [SnapshotSaveFailure] = [
        .timeout, .noSpace, .engineRefused, .engineGone,
        .writeFailed, .needsQcow2, .backgroundExpired, .busy, .engineStale,
        .cancelled, .monitorGone, .unknown,
    ]

    func testEveryFailureHasCodeTechnicalAndHumanText() {
        for failure in everyFailure {
            XCTAssertFalse(failure.rawValue.isEmpty, "у \(failure) нет кода")
            XCTAssertFalse(ru(failure.technical).isEmpty, "у \(failure) нет текста для журнала")
            XCTAssertFalse(ru(failure.human).isEmpty, "у \(failure) нет текста для экрана")
        }
    }

    /// Коды не повторяются: иначе по журналу не отличить «нет места» от таймаута.
    func testCodesAreUnique() {
        let codes = everyFailure.map(\.rawValue)
        XCTAssertEqual(Set(codes).count, codes.count, "коды причин повторяются: \(codes)")
    }

    /// На экране — словарь интерфейса, без внутренних слов.
    func testHumanTextUsesOnlyUserFacingWords() {
        let forbidden = [
            "Docker", "движк", "гост", "виртуал", "qemu", "restore", "boot",
            "abort", "raw", "qcow2", "vmstate", "qmp",
        ]
        for failure in everyFailure {
            let human = ru(failure.human).lowercased()
            for word in forbidden + ["снимок", "snapshot"] {
                XCTAssertFalse(
                    human.contains(word),
                    "«\(human)» содержит внутреннее слово «\(word)»"
                )
            }
        }
    }

    /// Код движка (`stead_qemu_last_error_code`) превращается в причину, а
    /// незнакомый код — в `unknown`, а не в «всё хорошо».
    func testEngineTokensMapToFailures() {
        XCTAssertEqual(SnapshotSaveFailure(token: "timeout"), .timeout)
        XCTAssertEqual(SnapshotSaveFailure(token: "no-space"), .noSpace)
        XCTAssertEqual(SnapshotSaveFailure(token: "engine-refused"), .engineRefused)
        XCTAssertEqual(SnapshotSaveFailure(token: "engine-gone"), .engineGone)
        XCTAssertEqual(SnapshotSaveFailure(token: "write-failed"), .writeFailed)
        XCTAssertEqual(SnapshotSaveFailure(token: "need-qcow2"), .needsQcow2)
        XCTAssertEqual(SnapshotSaveFailure(token: "cancelled"), .cancelled)
        XCTAssertEqual(SnapshotSaveFailure(token: "busy"), .busy)
        XCTAssertEqual(SnapshotSaveFailure(token: "engine-stale"), .engineStale)
        // QMP не принял подключение за секунду: ответа нет вовсе, и это
        // отдельная причина — «движок не отвечает», а не «движок отказал».
        XCTAssertEqual(SnapshotSaveFailure(token: "monitor-gone"), .monitorGone)
        XCTAssertEqual(SnapshotSaveFailure(token: "что-то новое"), .unknown)
        XCTAssertEqual(SnapshotSaveFailure(token: ""), .unknown)
    }

    /// Ошибка несёт и код для решения, и текст движка для журнала.
    func testSaveErrorKeepsCodeAndEngineText() {
        let error = SnapshotSaveError(.timeout, detail: "состояние снимается дольше 25 с")
        XCTAssertEqual(error.code, "timeout")
        XCTAssertEqual(error.detail, "состояние снимается дольше 25 с")
        XCTAssertTrue(ru(error.message).hasPrefix("timeout: "))
        XCTAssertTrue(ru(error.message).contains("состояние снимается дольше 25 с"))
    }

    /// Атомарная замена не удалась: `errno` обязан стать кодом причины, а не
    /// `unknown`. Иначе по журналу не понять, повторять попытку (оборванная
    /// запись) или разбираться с диском (нет места).
    func testCommitErrorMapsErrnoToFailureCode() {
        #if canImport(Glibc) || canImport(Darwin)
        XCTAssertEqual(SnapshotCommitError(errorNumber: ENOSPC).failure, .noSpace)
        XCTAssertEqual(SnapshotCommitError(errorNumber: EACCES).failure, .writeFailed)
        let described = ru(SnapshotCommitError(errorNumber: ENOSPC).message)
        XCTAssertTrue(described.hasPrefix("не удалось заменить файл состояния: "))
        XCTAssertTrue(described.contains("errno \(ENOSPC)"))
        #endif
    }

    /// Журнал: код первым, затем причина, затем ответ движка.
    func testSaveFailedLineCarriesCodeAndDetail() {
        let line = SnapshotJournal.saveFailed(
            .noSpace,
            detail: .untranslated("No space left on device")
        )
        XCTAssertEqual(
            ru(line),
            "snapshot.save: отказ — код=no-space; на диске не хватило места под файл состояния"
                + " (No space left on device)"
        )
    }

    /// Ошибка движка `engine-refused` в журнале не должна показывать сырые
    /// `%@`: технический текст — обычная строка, формат — у внешней строки.
    func testEngineRefusedHasNoRawFormatPlaceholders() {
        let technical = ru(SnapshotSaveFailure.engineRefused.technical)
        XCTAssertFalse(technical.contains("%@"), "сырой формат в тексте: \(technical)")
        let line = ru(SnapshotJournal.saveFailed(
            .engineRefused,
            detail: .untranslated("Can't migrate the vm that was paused due to previous migration")
        ))
        XCTAssertFalse(line.contains("%@"), "сырой формат в строке журнала: \(line)")
        XCTAssertTrue(line.contains("код=engine-refused"))
        XCTAssertTrue(line.contains("Docker отказал снимать состояние"))
        XCTAssertTrue(line.contains("Can't migrate"))
    }

    /// Список удалённых временных снимков — данные, а не ключ перевода.
    func testResetTemporariesListIsNotRenderedAsMissingTranslation() {
        let line = ru(SnapshotJournal.resetTemporaries(removed: ["temp-3", "temp-2", "temp-1"]))
        XCTAssertEqual(
            line,
            "snapshot.reset: временные снимки удалены (temp-3, temp-2, temp-1)"
        )
    }

    /// Попытка запоминает код: следующий запуск называет причину, не разбирая текст.
    func testAttemptStoresCodeForNextLaunch() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-save-code-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SnapshotStore(directory: directory)

        store.writeAttempt(
            SnapshotAttempt(
                result: .failed,
                reason: SnapshotSaveFailure.timeout.technical,
                code: SnapshotSaveFailure.timeout.rawValue
            )
        )
        let attempt = try XCTUnwrap(store.loadAttempt())
        XCTAssertEqual(attempt.code, "timeout")
        XCTAssertEqual(
            ru(try XCTUnwrap(attempt.failureReason)),
            "код=timeout; Docker не дописал файл состояния за отведённое время"
        )
    }

    /// Старая запись без кода читается: причина есть, метки нет.
    func testAttemptWithoutCodeStillReadable() {
        let attempt = SnapshotAttempt(result: .failed, reason: .untranslated("migrate: отказано"))
        XCTAssertEqual(plain(try XCTUnwrap(attempt.failureReason)), "migrate: отказано")
    }

    /// Каждая причина проверки из ядра тоже имеет код — и он попадает в строку.
    func testEveryBlockerCodeReachesJournal() {
        let blockers: [SnapshotBlocker] = [
            .engineCannotRestore(.untranslated("нет пути")),
            .savevmNeedsQcow2(disks: ["guest.img"]),
            .engineCannotSave,
            .noStateFile(lastSaveFailure: nil),
            .partialStateOnly(bytes: 1024, lastSaveFailure: .untranslated("код=timeout; недописан")),
            .emptyStateFile(bytes: 0),
            .stateWithoutManifest,
            .unreadableManifest("bad json"),
            .stale(.appUpdated),
            .noSpace(freeMB: 10, neededMB: 20),
            .saveFailed(.untranslated("timeout")),
            .engineRefused(.untranslated("QEVM")),
        ]
        var codes: [String] = []
        for blocker in blockers {
            XCTAssertFalse(blocker.code.isEmpty, "у \(blocker) нет кода")
            codes.append(blocker.code)
            let save = ru(SnapshotJournal.saveRefused(blocker))
            XCTAssertTrue(save.hasPrefix("snapshot.save: отказ — код=\(blocker.code); "))
            let restore = ru(SnapshotJournal.restoreRefused(blocker))
            XCTAssertTrue(restore.hasPrefix("snapshot.restore: отказ — код=\(blocker.code); "))
            let cold = ru(SnapshotJournal.coldBoot(blocker))
            XCTAssertTrue(cold.hasPrefix("boot.cold: причина — код=\(blocker.code); "))
        }
        XCTAssertEqual(Set(codes).count, codes.count, "коды причин проверки повторяются: \(codes)")
    }
}
