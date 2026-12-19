import Foundation
import XCTest
import CodecKit
import Ext4Kit
import OCIKit
import DockerAPIKit
import DockerStoreKit
import QEMUKit
@testable import SteadCore

enum TestSupport {
    static func makeTempDir(_ name: String = "stead-test") -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func write(_ bytes: [UInt8], to url: URL) throws {
        try Data(bytes).write(to: url)
    }
}

final class ZlibTests: XCTestCase {
    func testDeflateInflateRoundTrip() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.bin")
        let packed = dir.appendingPathComponent("packed.zlib")
        let unpacked = dir.appendingPathComponent("unpacked.bin")

        let bytes = (0..<(3 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
        try TestSupport.write(bytes, to: source)

        let deflater = try ZlibDeflater(url: packed)
        try deflater.write(Data(bytes[0..<1_000_000]))
        try deflater.write(Data(bytes[1_000_000..<bytes.count]))
        try deflater.finish()

        let size = try ZlibFile.inflate(from: packed, to: unpacked)
        XCTAssertEqual(size, Int64(bytes.count))
        XCTAssertEqual(try Data(contentsOf: unpacked), Data(bytes))
    }

    func testTruncatedStreamThrows() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let packed = dir.appendingPathComponent("packed.zlib")
        let deflater = try ZlibDeflater(url: packed)
        try deflater.write(Data(repeating: 9, count: 200_000))
        try deflater.finish()
        let full = try Data(contentsOf: packed)
        let cut = dir.appendingPathComponent("cut.zlib")
        try full.prefix(full.count / 2).write(to: cut)
        XCTAssertThrowsError(try ZlibReader(url: cut).expectEnd())
    }
}

final class SparseImageTests: XCTestCase {
    func testPackUnpackRoundTripKeepsZeroHoles() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = dir.appendingPathComponent("image.bin")
        let stream = dir.appendingPathComponent("image.zlib")
        let map = dir.appendingPathComponent("image.map.json")

        let size = 6 * 1024 * 1024 + 123
        var bytes = [UInt8](repeating: 0, count: size)
        // Хвост первого МиБ, середина второго и самый конец файла.
        for index in (1024 * 1024 - 4096)..<(1024 * 1024) { bytes[index] = UInt8(truncatingIfNeeded: index) }
        bytes[2 * 1024 * 1024 + 5] = 0xAB
        bytes[size - 1] = 0xCD
        try TestSupport.write(bytes, to: image)

        let packedMap = try SparseImage.pack(image: image, stream: stream, map: map)
        XCTAssertEqual(packedMap.size, Int64(size))
        // Куски по 1 МиБ: первый кусок (хвост в конце МиБ) попадает целиком,
        // середина — отдельный кусок, хвост файла — последний кусок.
        XCTAssertEqual(packedMap.extents.count, 3)
        XCTAssertEqual(packedMap.extents[0].offset, 0)
        XCTAssertEqual(packedMap.extents[0].length, Int64(1024 * 1024))
        XCTAssertEqual(packedMap.extents[1].offset, Int64(2 * 1024 * 1024))
        XCTAssertEqual(packedMap.extents[2].offset, Int64(6 * 1024 * 1024))
        XCTAssertEqual(packedMap.extents[2].length, 123)
        // Нулевой кусок 1–2 МиБ в поток не попал.
        XCTAssertEqual(packedMap.totalLength, Int64(2 * 1024 * 1024 + 123))

        // Ключи JSON совпадают с форматом scripts/pack-sparse.py.
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: map)) as? [String: Any]
        XCTAssertNotNil(json?["size"])
        XCTAssertEqual(json?["block_size"] as? Int, 4096)
        XCTAssertNotNil(json?["runs"])

        let restored = dir.appendingPathComponent("restored.bin")
        try SparseImage.unpack(stream: stream, map: map, image: restored)
        XCTAssertEqual(try Data(contentsOf: restored), Data(bytes))
        // Поток сжат: нулевые дыры в него не попали.
        let streamSize = TestSupport.fileSize(stream)
        XCTAssertLessThan(streamSize, 256 * 1024)
    }

    func testPackSkipsUnallocatedHoles() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = dir.appendingPathComponent("sparse.bin")
        let stream = dir.appendingPathComponent("sparse.zlib")
        let map = dir.appendingPathComponent("sparse.map.json")
        let restored = dir.appendingPathComponent("restored.bin")

        let size: Int64 = 4 << 30
        let offset: Int64 = (3 << 30) + 512 * 1024
        let payload = [UInt8](repeating: 0xAB, count: 4096)
        guard FileManager.default.createFile(atPath: image.path, contents: nil) else {
            XCTFail("не создался образ")
            return
        }
        let writer = try FileHandle(forWritingTo: image)
        try writer.truncate(atOffset: UInt64(size))
        try writer.seek(toOffset: UInt64(offset))
        try writer.write(contentsOf: Data(payload))
        try writer.close()

        let started = Date()
        let packedMap = try SparseImage.pack(image: image, stream: stream, map: map)
        // На 4 ГиБ с одной занятой страницей старая побайтовая проверка шла минуты.
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertEqual(packedMap.size, size)
        XCTAssertEqual(packedMap.extents.count, 1)
        XCTAssertEqual(packedMap.extents[0].offset, 3 << 30)
        XCTAssertEqual(packedMap.extents[0].length, Int64(1024 * 1024))
        XCTAssertLessThan(TestSupport.fileSize(stream), 64 * 1024)

        try SparseImage.unpack(stream: stream, map: map, image: restored)
        let attributes = try FileManager.default.attributesOfItem(atPath: restored.path)
        XCTAssertEqual((attributes[.size] as? NSNumber)?.int64Value, size)
        let reader = try FileHandle(forReadingFrom: restored)
        try reader.seek(toOffset: UInt64(offset))
        XCTAssertEqual(try reader.read(upToCount: payload.count), Data(payload))
        try reader.seek(toOffset: 0)
        XCTAssertEqual(try reader.read(upToCount: 64), Data(repeating: 0, count: 64))
        try reader.close()
    }

    func testBadMapIsRejected() throws {
        let map = SparseMap(size: 4096, runs: [[0, 8192]])
        XCTAssertThrowsError(try map.validate())
        let overlapping = SparseMap(size: 8192, runs: [[0, 4096], [2048, 2048]])
        XCTAssertThrowsError(try overlapping.validate())
    }

    func testRealTemplateMapParses() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let mapURL = root.appendingPathComponent("App/Resources/data.img.map.json")
        guard FileManager.default.fileExists(atPath: mapURL.path) else {
            throw XCTSkip("шаблон гостя не подготовлен (нет App/Resources/data.img.map.json)")
        }
        let map = try JSONDecoder().decode(SparseMap.self, from: Data(contentsOf: mapURL))
        try map.validate()
        XCTAssertGreaterThan(map.size, 0)
    }
}

extension TestSupport {
    static func fileSize(_ url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }
}

final class GoldenSnapshotTests: XCTestCase {
    func testUsableOnlyWithMatchingIdentityAndMagic() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = SteadPaths(root: dir)
        try paths.ensureDirectories()
        let store = GoldenSnapshotStore(paths: paths)

        XCTAssertFalse(store.isUsable(guestIdentity: "stamp-1", memoryMB: 2048, cpus: 4))

        try FileManager.default.createDirectory(at: paths.goldenDir, withIntermediateDirectories: true)
        try TestSupport.write(Array("QEVM".utf8) + [1, 2, 3, 4], to: paths.goldenVMState)
        try StateDisk.create(at: paths.goldenState)
        // Снимок старой версии 4 (в него входили рабочие диски) не используем.
        var oldMeta = GoldenMeta(
            createdAt: Date(), guestIdentity: "stamp-1",
            vmstateBytes: 8
        )
        oldMeta.version = 4
        try store.writeMeta(oldMeta)
        XCTAssertFalse(store.isUsable(guestIdentity: "stamp-1", memoryMB: 2048, cpus: 4))
        // Снимок текущей версии без конфигурации машины (старый golden до
        // 2048 МБ / 4 vCPU) непригоден: QEMU не примет с ним другую RAM/CPU.
        try store.writeMeta(GoldenMeta(
            createdAt: Date(), guestIdentity: "stamp-1",
            vmstateBytes: 8
        ))
        XCTAssertFalse(store.isUsable(guestIdentity: "stamp-1", memoryMB: 2048, cpus: 4))
        try store.writeMeta(GoldenMeta(
            createdAt: Date(), guestIdentity: "stamp-1",
            vmstateBytes: 8, memoryMB: 2048, cpus: 4
        ))
        XCTAssertTrue(store.filesPresent)
        XCTAssertTrue(store.isUsable(guestIdentity: "stamp-1", memoryMB: 2048, cpus: 4))
        XCTAssertFalse(store.isUsable(guestIdentity: "stamp-2", memoryMB: 2048, cpus: 4))
        XCTAssertFalse(store.isUsable(guestIdentity: "stamp-1", memoryMB: 1024, cpus: 4))
        XCTAssertFalse(store.isUsable(guestIdentity: "stamp-1", memoryMB: 2048, cpus: 2))

        // Без файла состояния снимок неполный.
        try FileManager.default.removeItem(at: paths.goldenVMState)
        XCTAssertFalse(store.filesPresent)
        XCTAssertFalse(store.isUsable(guestIdentity: "stamp-1", memoryMB: 2048, cpus: 4))
        try TestSupport.write(Array("QEVM".utf8) + [1, 2, 3, 4], to: paths.goldenVMState)

        // Без qcow2-копии для восстановления в текущем процессе снимок тоже
        // неполный: старый golden без state.qcow2 должен пересняться.
        try FileManager.default.removeItem(at: paths.goldenState)
        XCTAssertFalse(store.filesPresent)
        XCTAssertFalse(store.isUsable(guestIdentity: "stamp-1", memoryMB: 2048, cpus: 4))
        try StateDisk.create(at: paths.goldenState)
        XCTAssertTrue(store.isUsable(guestIdentity: "stamp-1", memoryMB: 2048, cpus: 4))

        // Чужой файл состояния (-incoming с ним уронил бы QEMU через exit()).
        try TestSupport.write(Array("NOPE".utf8), to: paths.goldenVMState)
        XCTAssertFalse(store.isUsable(guestIdentity: "stamp-1", memoryMB: 2048, cpus: 4))

        // Метаданные читаются и содержат только состояние ВМ (без дисков).
        try TestSupport.write(Array("QEVM".utf8) + [1, 2, 3, 4], to: paths.goldenVMState)
        let meta = try XCTUnwrap(store.readMeta())
        XCTAssertEqual(meta.version, GoldenMeta.currentVersion)
        XCTAssertEqual(meta.vmstateBytes, 8)
        XCTAssertEqual(meta.memoryMB, 2048)
        XCTAssertEqual(meta.cpus, 4)
    }

    func testStateDiskIsValidQcow2AndGoldenCopyStaysImmutable() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = SteadPaths(root: dir)
        try paths.ensureDirectories()

        try StateDisk.create(at: paths.goldenState)
        XCTAssertTrue(StateDisk.hasValidHeader(paths.goldenState))
        let attrs = try FileManager.default.attributesOfItem(atPath: paths.goldenState.path)
        XCTAssertEqual((attrs[.size] as? NSNumber)?.intValue, StateDisk.clusterBytes * 4)
        let header = try Data(contentsOf: paths.goldenState).prefix(StateDisk.headerBytes)
        XCTAssertEqual(Data(header.prefix(4)), StateDisk.magic)
        // size — big-endian 256 МиБ.
        XCTAssertEqual(header[24..<32].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }, StateDisk.virtualSizeBytes)

        // Рабочая копия создаётся из golden; правка копии не трогает golden.
        try StateDisk.prepare(work: paths.stateWork, golden: paths.goldenState)
        let goldenBefore = try Data(contentsOf: paths.goldenState)
        var work = try Data(contentsOf: paths.stateWork)
        work[StateDisk.clusterBytes * 3] = 0x7f
        try work.write(to: paths.stateWork)
        XCTAssertEqual(try Data(contentsOf: paths.goldenState), goldenBefore)

        // Пустой рабочий диск для холодной загрузки тоже валиден.
        try StateDisk.prepare(work: paths.stateWork, golden: nil)
        XCTAssertTrue(StateDisk.hasValidHeader(paths.stateWork))
    }
}

final class SessionLogTests: XCTestCase {
    func testNewSessionFilePerLaunchAndOldOnesRemain() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = try SessionLog(directory: dir, startedAt: Date(timeIntervalSince1970: 1_700_000_000))
        first.info("engine", "первый запуск")
        first.debug("qmp", "команда: pause")
        first.error("engine", "ошибка в две\nстроки")
        first.close()

        let second = try SessionLog(directory: dir, startedAt: Date(timeIntervalSince1970: 1_700_000_100))
        second.info("app", "второй запуск")
        second.close()

        XCTAssertNotEqual(first.fileURL, second.fileURL)
        let sessions = SessionLog.sessions(in: dir)
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions[0].url, second.fileURL)

        let firstText = SessionLog.readText(at: first.fileURL)
        XCTAssertTrue(firstText.contains("I engine  первый запуск"))
        XCTAssertTrue(firstText.contains("E engine  ошибка в две"))
        XCTAssertTrue(firstText.contains("  строки"))
        XCTAssertTrue(firstText.contains(" D qmp  команда: pause"))
        let debugLine = firstText.split(separator: "\n").first { $0.contains(" D qmp  ") }
        XCTAssertNotNil(debugLine)
        if let debugLine {
            let pattern = #"^\d{2}:\d{2}:\d{2}\.\d{3} \+\d+\.\d{3} D qmp  команда: pause$"#
            XCTAssertNotNil(String(debugLine).range(of: pattern, options: .regularExpression))
        }
        XCTAssertTrue(SessionLog.readText(at: second.fileURL).contains("I app  второй запуск"))
        // Сессии читаются в обратном порядке (новая первой), текст первой — с D-строкой.
        XCTAssertEqual(sessions.first?.url, second.fileURL)
        XCTAssertEqual(SessionLog.readText(at: sessions[1].url), firstText)
    }

    func testPruneKeepsNewest() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var base = Date(timeIntervalSince1970: 1_700_000_000)
        var logs: [SessionLog] = []
        for _ in 0..<(SessionLog.keepSessions + 3) {
            let log = try SessionLog(directory: dir, startedAt: base)
            log.info("app", "запуск")
            log.close()
            logs.append(log)
            base = base.addingTimeInterval(60)
        }
        let sessions = SessionLog.sessions(in: dir)
        XCTAssertEqual(sessions.count, SessionLog.keepSessions)
        XCTAssertEqual(sessions[0].url, logs.last?.fileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: logs[0].fileURL.path))
    }
}

final class EngineStatusTests: XCTestCase {
    func testPhasesMapToIndicator() {
        var status = EngineStatus()
        XCTAssertEqual(status.indicator, .idle)
        XCTAssertFalse(status.isBusy)

        status.phase = .waitingDocker
        XCTAssertEqual(status.indicator, .busy)
        XCTAssertTrue(status.isBusy)

        status.markReady(.golden)
        XCTAssertTrue(status.isReady)
        XCTAssertEqual(status.indicator, .ready)
        XCTAssertEqual(status.source, .golden)
        XCTAssertTrue(status.title.contains("из снапшота"))

        status.markReady(.cold)
        XCTAssertTrue(status.title.contains("с нуля"))

        status.fail("таймаут")
        XCTAssertEqual(status.indicator, .failed)
        XCTAssertEqual(status.detail, "таймаут")
        XCTAssertFalse(status.isBusy)
    }

    func testMonitorPortIsNextAfterDocker() {
        XCTAssertEqual(EngineStatus.defaultMonitorPort, EngineStatus.defaultDockerPort + 1)
    }
}

final class GuestAssetsTests: XCTestCase {
    func testPrepareUnpacksTemplates() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bundle = dir.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)

        let kernel = bundle.appendingPathComponent("vmlinuz")
        let initramfs = bundle.appendingPathComponent("initramfs-virt")
        try TestSupport.write([1, 2, 3, 4, 5], to: kernel)
        try TestSupport.write([6, 7, 8], to: initramfs)

        // Синтетический корневой диск: 2 МиБ с одним ненулевым байтом.
        let guestImage = dir.appendingPathComponent("source-guest.img")
        var guestBytes = [UInt8](repeating: 0, count: 2 * 1024 * 1024)
        guestBytes[4_000_000 % guestBytes.count] = 0x5A
        try TestSupport.write(guestBytes, to: guestImage)
        let guestZlib = bundle.appendingPathComponent("guest.img.zlib")
        let deflater = try ZlibDeflater(url: guestZlib)
        try deflater.write(Data(guestBytes))
        try deflater.finish()

        // Синтетический диск данных и его разреженный шаблон.
        let dataImage = dir.appendingPathComponent("source-data.img")
        var dataBytes = [UInt8](repeating: 0, count: 2 * 1024 * 1024)
        dataBytes[123] = 0x77
        try TestSupport.write(dataBytes, to: dataImage)
        let dataZlib = bundle.appendingPathComponent("data.img.zlib")
        let dataMap = bundle.appendingPathComponent("data.img.map.json")
        try SparseImage.pack(image: dataImage, stream: dataZlib, map: dataMap)

        // Синтетический диск образов (отдельный ext4) и его шаблон.
        let imagesImage = dir.appendingPathComponent("source-images.img")
        var imagesBytes = [UInt8](repeating: 0, count: 2 * 1024 * 1024)
        imagesBytes[456] = 0x33
        try TestSupport.write(imagesBytes, to: imagesImage)
        let imagesZlib = bundle.appendingPathComponent("images.img.zlib")
        let imagesMap = bundle.appendingPathComponent("images.img.map.json")
        try SparseImage.pack(image: imagesImage, stream: imagesZlib, map: imagesMap)

        let stampDigest = SHA256.hex(Data("guest.img 2 MiB".utf8))
        let stamp = bundle.appendingPathComponent("guest.img.stamp")
        try Data("alpine: 3.20\nsha256: \(stampDigest)\n".utf8).write(to: stamp)

        let paths = SteadPaths(root: dir.appendingPathComponent("work", isDirectory: true))
        let warnings = Warnings()
        let assets = GuestAssets(paths: paths) { warnings.append($0) }
        let templates = GuestTemplates(
            kernel: kernel,
            initramfs: initramfs,
            guestDiskZlib: guestZlib,
            dataDiskZlib: dataZlib,
            dataDiskMap: dataMap,
            imagesDiskZlib: imagesZlib,
            imagesDiskMap: imagesMap,
            stamp: stamp
        )

        XCTAssertFalse(assets.isComplete)
        try assets.prepare(templates: templates)
        XCTAssertTrue(assets.isComplete)
        XCTAssertEqual(try Data(contentsOf: paths.guestDisk), Data(guestBytes))
        XCTAssertEqual(try Data(contentsOf: paths.dataDisk), Data(dataBytes))
        XCTAssertEqual(try Data(contentsOf: paths.imagesDisk), Data(imagesBytes))
        XCTAssertEqual(assets.guestIdentity(templates: templates), "alpine: 3.20\nsha256: \(stampDigest)")
        XCTAssertTrue(warnings.lines.contains { $0.contains("корневой диск готов") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.guestStamp.path))

        // Тот же отпечаток — корневой диск на устройстве не трогаем.
        let markerA = [UInt8](repeating: 0xAA, count: 2 * 1024 * 1024)
        try TestSupport.write(markerA, to: paths.guestDisk)
        try assets.prepare(templates: templates)
        XCTAssertEqual(try Data(contentsOf: paths.guestDisk), Data(markerA))

        // Отпечаток другой сборки (или его нет вовсе, как у старых установок) —
        // корневой диск перераспаковывается из шаблона, иначе на устройстве
        // остаётся старый гость без новых служб (stead-control).
        let markerB = [UInt8](repeating: 0xBB, count: 2 * 1024 * 1024)
        try TestSupport.write(markerB, to: paths.guestDisk)
        try TestSupport.write([0xCC], to: paths.guestStamp)
        try assets.prepare(templates: templates)
        XCTAssertEqual(try Data(contentsOf: paths.guestDisk), Data(guestBytes))
        try FileManager.default.removeItem(at: paths.guestStamp)
        try TestSupport.write(markerB, to: paths.guestDisk)
        try assets.prepare(templates: templates)
        XCTAssertEqual(try Data(contentsOf: paths.guestDisk), Data(guestBytes))
        XCTAssertTrue(warnings.lines.contains { $0.contains("корневой диск от другой сборки") })

        // Повторный prepare не трогает уже созданные диски данных и образов:
        // после сброса золотого снапшота контейнеры, тома и образы остаются.
        let dataMarker = [UInt8](repeating: 0x44, count: 2 * 1024 * 1024)
        let imagesMarker = [UInt8](repeating: 0x55, count: 2 * 1024 * 1024)
        try TestSupport.write(dataMarker, to: paths.dataDisk)
        try TestSupport.write(imagesMarker, to: paths.imagesDisk)
        try assets.prepare(templates: templates)
        XCTAssertEqual(try Data(contentsOf: paths.dataDisk), Data(dataMarker))
        XCTAssertEqual(try Data(contentsOf: paths.imagesDisk), Data(imagesMarker))

        // Старый диск образов меньше шаблона новой сборки: дополняем файл
        // до размера шаблона, не стирая данные (гость расширит ext4 сам).
        let smallImages = [UInt8](repeating: 0x55, count: 1536 * 1024)
        try TestSupport.write(smallImages, to: paths.imagesDisk)
        try assets.prepare(templates: templates)
        let grown = try Data(contentsOf: paths.imagesDisk)
        XCTAssertEqual(grown.count, 2 * 1024 * 1024)
        XCTAssertEqual(grown.prefix(smallImages.count), Data(smallImages))
        XCTAssertEqual(grown[smallImages.count], 0)
        XCTAssertTrue(warnings.lines.contains { $0.contains("диск образов увеличен") })
    }
}

final class LogTailTests: XCTestCase {
    func testReturnsOnlyLastLinesFromByteWindow() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("qemu.log")
        try Data("строка 1\nстрока 2\nстрока 3\n".utf8).write(to: url)
        XCTAssertEqual(LogTail.lastLines(at: url, maxLines: 2), ["строка 2", "строка 3"])
        XCTAssertEqual(LogTail.lastLines(at: url, maxLines: 10), ["строка 1", "строка 2", "строка 3"])
        XCTAssertEqual(LogTail.lastLines(at: url, maxLines: 1, maxBytes: 15), ["строка 3"])
    }

    func testMissingFileGivesEmptyTail() throws {
        let dir = TestSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(LogTail.lastLines(at: dir.appendingPathComponent("нет.log")), [])
    }
}

final class Warnings: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ line: String) {
        lock.lock()
        storage.append(line)
        lock.unlock()
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
