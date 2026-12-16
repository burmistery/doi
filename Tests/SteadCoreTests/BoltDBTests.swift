import Foundation
import XCTest
@testable import SteadCore

final class BoltDBTests: XCTestCase {
    func testRoundTripTree() throws {
        let root = BoltBucket()
        root.sequence = 7
        let v1 = root.ensureBucket("v1")
        v1.setValue("version", Data([0x08]))
        let moby = v1.ensureBucket("moby")
        let images = moby.ensureBucket("images")
        let image = images.ensureBucket("docker.io/library/test:latest")
        image.setValue("createdat", Data([1, 2, 3]))
        let target = image.ensureBucket("target")
        target.setValue("digest", "sha256:abc")
        let labels = image.ensureBucket("labels")
        labels.setValue("a", "b")
        v1.setValue("binary", Data([0, 1, 2, 255]))

        let db = BoltDB(pageSize: 4096, txid: 3, root: root)
        let encoded = try db.serialized()
        XCTAssertGreaterThanOrEqual(encoded.count, 4096 * 4)
        XCTAssertEqual(encoded.u32le(16), BoltDB.magic)
        XCTAssertEqual(encoded.u64le(16 + 48), 4)

        let decoded = try BoltDB(data: encoded)
        XCTAssertEqual(decoded.txid, 4)
        XCTAssertEqual(decoded.root.sequence, 7)
        XCTAssertEqual(decoded.root.bucket("v1")?.value("version"), Data([0x08]))
        XCTAssertEqual(decoded.root.bucket("v1")?.value("binary"), Data([0, 1, 2, 255]))
        let decodedImage = decoded.root.bucket("v1")?.bucket("moby")?.bucket("images")?
            .bucket("docker.io/library/test:latest")
        XCTAssertEqual(decodedImage?.bucket("target")?.value("digest").map { String(decoding: $0, as: UTF8.self) }, "sha256:abc")
        XCTAssertEqual(decodedImage?.bucket("labels")?.value("a").map { String(decoding: $0, as: UTF8.self) }, "b")
    }

    func testManyKeysSplitIntoBranchPages() throws {
        let root = BoltBucket()
        let big = root.ensureBucket("big")
        for index in 0..<500 {
            big.setValue(String(format: "key-%04d", index), Data(repeating: UInt8(index % 251), count: 40))
        }
        let encoded = try BoltDB(root: root).serialized()
        let decoded = try BoltDB(data: encoded)
        let bucket = try XCTUnwrap(decoded.root.bucket("big"))
        XCTAssertEqual(bucket.values.count, 500)
        for index in 0..<500 {
            let key = String(format: "key-%04d", index)
            XCTAssertEqual(bucket.value(key)?.count, 40)
            XCTAssertEqual(bucket.value(key)?.first, UInt8(index % 251))
        }
    }

    func testLargeValueOverflowPage() throws {
        let root = BoltBucket()
        let bucket = root.ensureBucket("blobs")
        let payload = Data((0..<(4096 * 3 + 17)).map { UInt8($0 & 0xFF) })
        bucket.setValue("one", payload)
        bucket.setValue("two", Data("tail".utf8))
        let decoded = try BoltDB(data: try BoltDB(root: root).serialized())
        XCTAssertEqual(decoded.root.bucket("blobs")?.value("one"), payload)
        XCTAssertEqual(decoded.root.bucket("blobs")?.value("two"), Data("tail".utf8))
    }

    func testEmptyBucketAndSequencePreserved() throws {
        let root = BoltBucket()
        let snapshots = root.ensureBucket("snapshots")
        snapshots.sequence = 42
        let encoded = try BoltDB(root: root).serialized()
        let decoded = try BoltDB(data: encoded)
        XCTAssertEqual(decoded.root.bucket("snapshots")?.sequence, 42)
        XCTAssertEqual(decoded.root.bucket("snapshots")?.values.count, 0)
    }

    func testVarintEncoding() {
        XCTAssertEqual(BoltDB.varint(0), Data([0]))
        XCTAssertEqual(BoltDB.varint(2), Data([4]))
        XCTAssertEqual(BoltDB.varint(63), Data([126]))
        XCTAssertEqual(BoltDB.varint(64), Data([128, 1]))
        XCTAssertEqual(BoltDB.varint(-1), Data([1]))
        XCTAssertEqual(BoltDB.decodeVarint(Data([4])), 2)
        XCTAssertEqual(BoltDB.decodeVarint(Data([128, 1])), 64)
        XCTAssertEqual(BoltDB.decodeVarint(Data([1])), -1)
        XCTAssertEqual(BoltDB.uvarint(1), Data([1]))
        XCTAssertEqual(BoltDB.uvarint(300), Data([0xAC, 0x02]))
    }

    func testCorruptedMetaFails() throws {
        let root = BoltBucket()
        root.ensureBucket("v1").setValue("x", "y")
        var bytes = try BoltDB(root: root).serialized()
        // Портим оба файла meta-страниц: checksum не сойдётся.
        bytes[16 + 56] ^= 0xFF
        bytes[4096 + 16 + 56] ^= 0xFF
        XCTAssertThrowsError(try BoltDB(data: bytes)) { error in
            XCTAssertEqual(error as? BoltDBError, .badChecksum)
        }
    }
}
