import XCTest

/// Узкая проверка конфигурации QEMU: 9p/VirtFS удалён из шима, а образы
/// с iPhone подключаются как read-only virtio-blk (ISO 9660).
final class QEMUArgsConfigurationTests: XCTestCase {
    private func shimSource() throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("App/Sources/QEMUShim/shim.c"), encoding: .utf8)
    }

    func testNoVirtfsArgument() throws {
        let source = try shimSource()
        XCTAssertFalse(source.contains("\"-virtfs\""), "-virtfs не должен собираться")
        XCTAssertFalse(source.contains("\"-fsdev\""), "-fsdev не должен собираться")
        XCTAssertFalse(source.contains("stead_qemu_set_share_directory"))
        XCTAssertFalse(source.contains("mount_tag=steadimg"))
    }

    func testImageISOUsesReadonlyVirtioBlk() throws {
        let source = try shimSource()
        XCTAssertTrue(source.contains("readonly=on,id=images"))
        XCTAssertTrue(source.contains("if=virtio"))
    }
}
