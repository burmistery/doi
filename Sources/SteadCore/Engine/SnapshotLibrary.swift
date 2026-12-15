// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Запись о снимке для списка на экране «Состояние» и для выбора цепочки.
public struct SnapshotRecord: Equatable, Sendable, Identifiable {
    public var name: String
    public var kind: SnapshotKind
    public var status: SnapshotStatus
    public var reason: SnapshotReason?
    public var createdAt: Date
    public var bytes: Int64
    public var dockerVersion: String?
    public var guestStamp: String?
    public var manifest: SnapshotManifest?

    public var id: String { name }

    public init(
        name: String,
        kind: SnapshotKind,
        status: SnapshotStatus,
        reason: SnapshotReason? = nil,
        createdAt: Date,
        bytes: Int64,
        dockerVersion: String? = nil,
        guestStamp: String? = nil,
        manifest: SnapshotManifest? = nil
    ) {
        self.name = name
        self.kind = kind
        self.status = status
        self.reason = reason
        self.createdAt = createdAt
        self.bytes = bytes
        self.dockerVersion = dockerVersion
        self.guestStamp = guestStamp
        self.manifest = manifest
    }
}

/// Золотой снимок признан недействительным: гость обновился.
public struct GoldenInvalidation: Equatable, Sendable {
    public var oldStamp: String
    public var newStamp: String

    public init(oldStamp: String, newStamp: String) {
        self.oldStamp = oldStamp
        self.newStamp = newStamp
    }
}

/// Успешная запись временного снимка и имена вытесненных старых.
public struct TemporaryCommit: Equatable, Sendable {
    public var record: SnapshotRecord
    public var evicted: [String]

    public init(record: SnapshotRecord, evicted: [String]) {
        self.record = record
        self.evicted = evicted
    }
}

/// Куда движок пишет состояние до того, как снимок станет видимым.
///
/// Запись идёт в скрытый каталог `.staging-<uuid>`: пока файл не дописан и не
/// переименован, `records()` его не видит. Поэтому прерванная запись не может
/// считаться успешным снимком и не затирает ни золотой, ни прошлый временный.
public struct SnapshotStaging: Sendable {
    public let directory: URL
    public let kind: SnapshotKind
    public let reason: SnapshotReason?

    public var store: SnapshotStore { SnapshotStore(directory: directory) }
    public var partialURL: URL { directory.appendingPathComponent(SnapshotFiles.partialName) }

    public init(directory: URL, kind: SnapshotKind, reason: SnapshotReason? = nil) {
        self.directory = directory
        self.kind = kind
        self.reason = reason
    }
}

/// Каталог снимков рядом с образами среды.
///
/// Раскладка:
/// ```
/// snapshots/
///   golden/       vmstate.bin + vmstate.json   (никогда не перезаписывается временными)
///   temp-1/       ...
///   temp-2/       ...
///   golden.invalid                              (золотой помечен недействительным)
/// ```
///
/// Временные снимки — цепочка последних: новый пишется в отдельный каталог и
/// не трогает прежние; вытесняются только самые старые, и только пока остаётся
/// не меньше `minimumTemporary` успешных. Золотой создаётся один раз и
/// меняется только явным сбросом или после смены образа гостя.
public struct SnapshotLibrary: Sendable {
    public static let goldenName = "golden"
    public static let temporaryPrefix = "temp-"
    public static let snapshotsDirectoryName = "snapshots"
    public static let invalidMarkerName = "golden.invalid"
    public static let defaultMaxTemporary = 3
    public static let defaultMinimumTemporary = 2

    /// Каталог среды (`Application Support/Guest`).
    public let directory: URL
    public let maxTemporary: Int
    public let minimumTemporary: Int

    public init(
        directory: URL,
        maxTemporary: Int = SnapshotLibrary.defaultMaxTemporary,
        minimumTemporary: Int = SnapshotLibrary.defaultMinimumTemporary
    ) {
        self.directory = directory
        self.maxTemporary = max(1, maxTemporary)
        self.minimumTemporary = max(1, minimumTemporary)
    }

    public var rootURL: URL {
        directory.appendingPathComponent(Self.snapshotsDirectoryName, isDirectory: true)
    }

    public var invalidMarkerURL: URL {
        rootURL.appendingPathComponent(Self.invalidMarkerName)
    }

    public var goldenStore: SnapshotStore { store(named: Self.goldenName) }

    public func store(named name: String) -> SnapshotStore {
        SnapshotStore(directory: rootURL.appendingPathComponent(name, isDirectory: true))
    }

    public func directoryURL(named name: String) -> URL {
        rootURL.appendingPathComponent(name, isDirectory: true)
    }

    // MARK: - Список снимков

    /// Все снимки: золотой первым, затем временные от новых к старым.
    public func records() -> [SnapshotRecord] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: rootURL.path)) ?? []
        var golden: SnapshotRecord?
        var temps: [(generation: Int, record: SnapshotRecord)] = []

        for name in names {
            let kind: SnapshotKind
            let generation: Int
            if name == Self.goldenName {
                kind = .golden
                generation = Int.max
            } else if name.hasPrefix(Self.temporaryPrefix),
                      let number = Int(name.dropFirst(Self.temporaryPrefix.count)) {
                kind = .temporary
                generation = number
            } else {
                continue
            }
            let store = store(named: name)
            guard let manifest = store.loadManifest() else { continue }
            let namedKind = manifest.kind ?? kind
            let resolvedKind: SnapshotKind = name == Self.goldenName ? .golden : (namedKind == .golden ? .temporary : namedKind)
            let stateBytes = store.stateBytes ?? 0
            let status: SnapshotStatus
            if let stored = manifest.status {
                status = stored
            } else {
                status = (store.isComplete && manifest.valid && stateBytes >= SnapshotStateFormat.minimumBytes)
                    ? .ok : .failed
            }
            // Золотой, помеченный недействительным после смены образа гостя,
            // в списке виден как неуспешный, пока его не заменит новый.
            let effectiveStatus: SnapshotStatus =
                name == Self.goldenName
                && FileManager.default.fileExists(atPath: invalidMarkerURL.path)
                ? .failed : status
            let record = SnapshotRecord(
                name: name,
                kind: resolvedKind,
                status: effectiveStatus,
                reason: manifest.reason,
                createdAt: manifest.createdAt,
                bytes: stateBytes,
                dockerVersion: manifest.dockerVersion,
                guestStamp: manifest.fingerprint.guestImageDigest,
                manifest: manifest
            )
            if resolvedKind == .golden, name == Self.goldenName {
                golden = record
            } else if resolvedKind == .temporary {
                temps.append((generation, record))
            }
        }

        temps.sort { lhs, rhs in
            if lhs.generation != rhs.generation { return lhs.generation > rhs.generation }
            return lhs.record.createdAt > rhs.record.createdAt
        }
        var result: [SnapshotRecord] = []
        if let golden { result.append(golden) }
        result.append(contentsOf: temps.map(\.record))
        return result
    }

    /// Успешные временные снимки от новых к старым.
    public func successfulTemporaries() -> [SnapshotRecord] {
        records().filter { $0.kind == .temporary && $0.status == .ok }
    }

    /// Временные снимки все, от новых к старым (включая неуспешные).
    public func allTemporaries() -> [SnapshotRecord] {
        records().filter { $0.kind == .temporary }
    }

    /// Есть ли действующий золотой снимок.
    ///
    /// - Parameter guestStamp: отпечаток текущего образа гостя. Если передан,
    ///   золотой от другого образа действующим не считается.
    public func hasValidGolden(guestStamp: String? = nil) -> Bool {
        guard !FileManager.default.fileExists(atPath: invalidMarkerURL.path) else { return false }
        let store = goldenStore
        guard store.isComplete, let manifest = store.loadManifest() else { return false }
        guard manifest.valid, manifest.status != .failed else { return false }
        // Золотой не зависит от пользовательских образов: сверяем только образ
        // гостя (без `|images:`).
        if let guestStamp,
           SnapshotStamp.guestOnly(manifest.fingerprint.guestImageDigest)
            != SnapshotStamp.guestOnly(guestStamp) { return false }
        return true
    }

    /// Цепочка восстановления без проверки совместимости: сначала последний
    /// успешный временный, затем предыдущие, в конце — золотой.
    public func restoreCandidates() -> [SnapshotRecord] {
        var result = successfulTemporaries()
        if hasValidGolden(), let golden = records().first(where: { $0.kind == .golden && $0.name == Self.goldenName }) {
            result.append(golden)
        }
        return result
    }

    // MARK: - Проверка и выбор по цепочке

    /// Диагноз конкретного снимка по фактам на диске — тем же правилом
    /// `SnapshotGate`, что и для одиночного снимка прежней сборки.
    public func diagnosis(
        for name: String,
        capability: SnapshotCapability,
        currentFingerprint: RuntimeFingerprint,
        memoryMB: Int,
        cpuCount: Int,
        diskSizeGB: Int,
        lastSaveFailure: LocalizedMessage? = nil,
        freeMB: Int? = nil,
        manifestError: String? = nil
    ) -> SnapshotDiagnosis {
        let store = store(named: name)
        let manifest = store.loadManifest()
        let unreadable: String? = (manifest == nil && store.manifestBytes != nil)
            ? (manifestError ?? "unreadable")
            : nil
        return SnapshotGate.diagnose(
            capability: capability,
            stateBytes: store.stateBytes,
            partialBytes: store.partialBytes,
            manifest: manifest,
            manifestError: unreadable,
            currentFingerprint: currentFingerprint,
            requestedMemoryMB: memoryMB,
            requestedCPUCount: cpuCount,
            requestedDiskSizeGB: diskSizeGB,
            lastSaveFailure: lastSaveFailure,
            freeMB: freeMB,
            stateLooksValid: SnapshotStateFormat.looksLikeState(store.stateURL)
        )
    }

    /// Цепочка восстановления с отсевом непригодных: испорченный или
    /// несовместимый последний временный не попадает в выбор, и следующий
    /// кандидат — предыдущий временный или золотой.
    public func restorableChain(
        capability: SnapshotCapability,
        currentFingerprint: RuntimeFingerprint,
        memoryMB: Int,
        cpuCount: Int,
        diskSizeGB: Int,
        lastSaveFailure: LocalizedMessage? = nil,
        freeMB: Int? = nil,
        manifestError: String? = nil
    ) -> [SnapshotRecord] {
        restoreCandidates().filter { record in
            diagnosis(
                for: record.name,
                capability: capability,
                currentFingerprint: currentFingerprint,
                memoryMB: memoryMB,
                cpuCount: cpuCount,
                diskSizeGB: diskSizeGB,
                lastSaveFailure: lastSaveFailure,
                freeMB: freeMB,
                manifestError: manifestError
            ).isRestorable
        }
    }

    // MARK: - Образ гостя обновился

    /// Сверить снимки с текущим образом гостя.
    ///
    /// - Временные снимки от другого образа удаляются всегда.
    /// - Если золотой снят с другого образа — он помечается недействительным
    ///   (`golden.invalid`), все старые временные удаляются, а вызывающий
    ///   получает повод для строки журнала. Сам старый каталог удаляется после
    ///   успешного создания нового золотого (`commitGolden`).
    @discardableResult
    public func reconcile(guestStamp: String) -> GoldenInvalidation? {
        // Временные от старой ОС не годятся ни для чего.
        var removedTemps: [String] = []
        for name in temporaryNames() {
            let manifest = store(named: name).loadManifest()
            if manifest == nil || manifest?.fingerprint.guestImageDigest != guestStamp {
                removeDirectory(named: name)
                removedTemps.append(name)
            }
        }

        // Золотой сверяем только по образу гостя (без `|images:`): смена
        // набора пользовательских образов его не инвалидирует.
        guard let golden = goldenStore.loadManifest(),
              SnapshotStamp.guestOnly(golden.fingerprint.guestImageDigest)
                != SnapshotStamp.guestOnly(guestStamp) else {
            _ = removedTemps
            return nil
        }
        let alreadyInvalid = FileManager.default.fileExists(atPath: invalidMarkerURL.path)
        if !alreadyInvalid {
            ensureRoot()
            try? Data(guestStamp.utf8).write(to: invalidMarkerURL, options: .atomic)
        }
        // Все временные от прежней ОС уходят: даже если отпечаток совпал по
        // случайности, после смены образа цепочка отката недействительна.
        for name in temporaryNames() {
            removeDirectory(named: name)
        }
        guard !alreadyInvalid else { return nil }
        return GoldenInvalidation(
            oldStamp: golden.fingerprint.guestImageDigest,
            newStamp: guestStamp
        )
    }

    /// Пометить снимки недействительными после изменения диска данных (vdb)
    /// на хосте: в файле состояния хранится старый RAM containerd и кэш ФС,
    /// поэтому ни золотой, ни временные снимки больше не годятся.
    ///
    /// Механика та же, что у ``reconcile(guestStamp:)``: все временные
    /// удаляются, золотой получает маркер `golden.invalid`. Каталог золотого
    /// не трогается — его снесёт следующий успешный `commitGolden`.
    ///
    /// - Returns: были ли снимки (маркер/временные), которые пришлось погасить.
    @discardableResult
    public func invalidateForDataDiskChange(reason: String) -> Bool {
        var changed = false
        for name in temporaryNames() {
            removeDirectory(named: name)
            changed = true
        }
        if cleanupStaging(prefix: ".staging-") > 0 {
            changed = true
        }
        let alreadyInvalid = FileManager.default.fileExists(atPath: invalidMarkerURL.path)
        if !alreadyInvalid {
            ensureRoot()
            try? Data(reason.utf8).write(to: invalidMarkerURL, options: .atomic)
            changed = true
        }
        return changed
    }

    // MARK: - Запись

    /// Начать запись временного снимка в скрытый каталог.
    public func beginTemporary(reason: SnapshotReason) -> SnapshotStaging {
        makeStaging(kind: .temporary, reason: reason)
    }

    /// Начать запись золотого снимка в скрытый каталог.
    public func beginGolden() -> SnapshotStaging {
        makeStaging(kind: .golden, reason: nil)
    }

    /// Сделать временный снимок видимым и вытеснить старые.
    ///
    /// Сначала `.part` проверяется и переименовывается в `vmstate.bin`, затем
    /// пишется отпечаток, и только потом каталог целиком переименовывается в
    /// `temp-N`. Прерванная запись остаётся в `.staging-*` и снимком не
    /// считается.
    public func commitTemporary(
        staging: SnapshotStaging,
        manifest: SnapshotManifest
    ) throws -> TemporaryCommit {
        var prepared = manifest
        prepared.kind = .temporary
        prepared.status = .ok
        prepared.reason = staging.reason
        prepared.valid = true
        let bytes = try finalizeStaging(staging, manifest: &prepared)

        ensureRoot()
        let number = nextTemporaryNumber()
        let name = "\(Self.temporaryPrefix)\(number)"
        let destination = directoryURL(named: name)
        if rename(staging.directory.path, destination.path) != 0 {
            throw SnapshotCommitError(errorNumber: errno)
        }

        let evicted = evictTemporaries(
            keeping: maxTemporary,
            minimum: minimumTemporary
        )
        pruneFailedTemporaries(keeping: 1)

        let record = SnapshotRecord(
            name: name,
            kind: .temporary,
            status: .ok,
            reason: prepared.reason,
            createdAt: prepared.createdAt,
            bytes: bytes,
            dockerVersion: prepared.dockerVersion,
            guestStamp: prepared.fingerprint.guestImageDigest,
            manifest: prepared
        )
        return TemporaryCommit(record: record, evicted: evicted)
    }

    /// Записать неудачную попытку временного снимка, чтобы она была видна в
    /// списке со статусом `failed`. Состояние в ней не сохраняется.
    @discardableResult
    public func abortTemporary(
        staging: SnapshotStaging,
        manifest: SnapshotManifest
    ) -> SnapshotRecord? {
        var prepared = manifest
        prepared.kind = .temporary
        prepared.status = .failed
        prepared.reason = staging.reason
        prepared.valid = false
        prepared.stateBytes = nil
        let stagingStore = staging.store
        try? FileManager.default.removeItem(at: stagingStore.partialURL)
        try? FileManager.default.removeItem(at: stagingStore.stateURL)

        do {
            try stagingStore.writeManifest(prepared)
            ensureRoot()
            let number = nextTemporaryNumber()
            let name = "\(Self.temporaryPrefix)\(number)"
            let destination = directoryURL(named: name)
            guard rename(staging.directory.path, destination.path) == 0 else {
                throw SnapshotCommitError(errorNumber: errno)
            }
            pruneFailedTemporaries(keeping: 1)
            return SnapshotRecord(
                name: name,
                kind: .temporary,
                status: .failed,
                reason: prepared.reason,
                createdAt: prepared.createdAt,
                bytes: 0,
                dockerVersion: prepared.dockerVersion,
                guestStamp: prepared.fingerprint.guestImageDigest,
                manifest: prepared
            )
        } catch {
            removeDirectory(at: staging.directory)
            return nil
        }
    }

    /// Сделать золотой снимок действующим. Прежний золотой (в том числе
    /// помеченный недействительным) удаляется только после успешной подмены.
    public func commitGolden(staging: SnapshotStaging, manifest: SnapshotManifest) throws {
        var prepared = manifest
        prepared.kind = .golden
        prepared.status = .ok
        prepared.reason = nil
        prepared.valid = true
        _ = try finalizeStaging(staging, manifest: &prepared)

        ensureRoot()
        let destination = directoryURL(named: Self.goldenName)
        var old: URL?
        if FileManager.default.fileExists(atPath: destination.path) {
            let trash = rootURL.appendingPathComponent(".old-golden-\(UUID().uuidString)", isDirectory: true)
            if rename(destination.path, trash.path) != 0 {
                throw SnapshotCommitError(errorNumber: errno)
            }
            old = trash
        }
        if rename(staging.directory.path, destination.path) != 0 {
            let code = errno
            if let old {
                _ = rename(old.path, destination.path)
            }
            throw SnapshotCommitError(errorNumber: code)
        }
        if let old {
            removeDirectory(at: old)
        }
        try? FileManager.default.removeItem(at: invalidMarkerURL)
    }

    // MARK: - Сброс и удаление

    /// «Сбросить временные снимки»: убрать все `temp-*`, золотой не трогать.
    @discardableResult
    public func removeTemporaries() -> [String] {
        let names = temporaryNames()
        for name in names {
            removeDirectory(named: name)
        }
        cleanupStaging(prefix: ".staging-")
        pruneFailedTemporaries(keeping: 0)
        return names
    }

    /// «Сбросить всё»: убрать все снимки, включая золотой и недописанные.
    /// Данные среды (`guest.img`, `docker-data.img`) не затрагиваются.
    @discardableResult
    public func removeAllSnapshots() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: rootURL.path)) ?? []
        for name in names {
            removeDirectory(at: rootURL.appendingPathComponent(name))
        }
        return names
    }

    /// Удалить один снимок по имени (испорченный кандидат цепочки).
    public func discard(named name: String) {
        removeDirectory(named: name)
    }

    /// Убрать сирот прошлых оборванных записей из скрытых каталогов.
    /// Возвращает число убранных staging-каталогов: по нему старт понимает,
    /// что прошлое сохранение снимка не дописали при закрытии приложения.
    @discardableResult
    public func cleanupStaging(prefix: String = ".staging-") -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: rootURL.path)) ?? []
        var removedStaging = 0
        for name in names where name.hasPrefix(prefix) {
            removeDirectory(at: rootURL.appendingPathComponent(name))
            removedStaging += 1
        }
        let leftovers = names.filter { $0.hasPrefix(".old-golden-") }
        for name in leftovers {
            removeDirectory(at: rootURL.appendingPathComponent(name))
        }
        return removedStaging
    }

    // MARK: - Перенос одиночного снимка прежней сборки

    /// Снимок прежней сборки лежал прямо в каталоге среды (`vmstate.bin` +
    /// `vmstate.json`). Переносим его в `snapshots/golden`, чтобы обновление
    /// приложения не обернулось холодной загрузкой на ровном месте.
    @discardableResult
    public func migrateLegacyIfNeeded() -> Bool {
        let legacy = SnapshotStore(directory: directory)
        guard legacy.isComplete else { return false }
        if hasValidGolden() { return false }
        if FileManager.default.fileExists(atPath: directoryURL(named: Self.goldenName).path) { return false }
        guard let original = legacy.loadManifest() else {
            // Манифест не читается — оставляем как есть: diagnose назовёт причину.
            return false
        }
        ensureRoot()
        let stagingDirectory = rootURL.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        } catch {
            return false
        }
        let stagingStore = SnapshotStore(directory: stagingDirectory)
        var manifest = original
        manifest.kind = .golden
        if manifest.status == nil { manifest.status = manifest.valid ? .ok : .failed }
        do {
            // Копируем, а не переносим: если что-то сорвётся до переименования,
            // прежний снимок останется на месте целиком.
            try FileManager.default.copyItem(at: legacy.stateURL, to: stagingStore.stateURL)
            try stagingStore.writeManifest(manifest)
            let destination = directoryURL(named: Self.goldenName)
            if rename(stagingDirectory.path, destination.path) != 0 {
                throw SnapshotCommitError(errorNumber: errno)
            }
            try? FileManager.default.removeItem(at: legacy.stateURL)
            try? FileManager.default.removeItem(at: legacy.manifestURL)
            try? FileManager.default.removeItem(at: legacy.partialURL)
            return true
        } catch {
            removeDirectory(at: stagingDirectory)
            return false
        }
    }

    // MARK: - Внутреннее

    private func ensureRoot() {
        try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    private func makeStaging(kind: SnapshotKind, reason: SnapshotReason?) -> SnapshotStaging {
        ensureRoot()
        let url = rootURL.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return SnapshotStaging(directory: url, kind: kind, reason: reason)
    }

    private func finalizeStaging(_ staging: SnapshotStaging, manifest: inout SnapshotManifest) throws -> Int64 {
        let store = staging.store
        let bytes = store.partialBytes ?? 0
        guard bytes >= SnapshotStateFormat.minimumBytes,
              SnapshotStateFormat.looksLikeState(store.partialURL) else {
            throw SnapshotCommitError(
                errorNumber: EINVAL,
                reason: LocalizedMessage(
                    "journal.snapshot.partial.not.state",
                    .text(SnapshotFiles.partialName),
                    .message(SnapshotBlocker.bytes(bytes))
                )
            )
        }
        try store.commit()
        manifest.stateBytes = bytes
        try store.writeManifest(manifest)
        return bytes
    }

    private func temporaryNames() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: rootURL.path)) ?? []
        return names.filter { name in
            guard name.hasPrefix(Self.temporaryPrefix) else { return false }
            return Int(name.dropFirst(Self.temporaryPrefix.count)) != nil
        }
    }

    private func nextTemporaryNumber() -> Int {
        let maxNumber = temporaryNames().compactMap { Int($0.dropFirst(Self.temporaryPrefix.count)) }.max() ?? 0
        return maxNumber + 1
    }

    private func generation(of name: String) -> Int {
        Int(name.dropFirst(Self.temporaryPrefix.count)) ?? 0
    }

    /// Вытеснить самые старые успешные временные снимки, не трогая золотой и
    /// не опуская число оставшихся успешных ниже `minimum`.
    private func evictTemporaries(keeping limit: Int, minimum: Int) -> [String] {
        var evicted: [String] = []
        while true {
            let successful = allTemporaries()
                .filter { $0.status == .ok }
                .sorted { generation(of: $0.name) < generation(of: $1.name) }
            guard successful.count > limit, successful.count - 1 >= minimum else { break }
            guard let oldest = successful.first else { break }
            removeDirectory(named: oldest.name)
            evicted.append(oldest.name)
        }
        return evicted
    }

    /// Оставить только последние `keeping` неуспешных записей (или ни одной).
    private func pruneFailedTemporaries(keeping: Int) {
        let failed = allTemporaries()
            .filter { $0.status == .failed }
            .sorted { generation(of: $0.name) > generation(of: $1.name) }
        for record in failed.dropFirst(max(0, keeping)) {
            removeDirectory(named: record.name)
        }
    }

    private func removeDirectory(named name: String) {
        removeDirectory(at: directoryURL(named: name))
    }

    private func removeDirectory(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
