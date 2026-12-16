// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class SHA256Tests: XCTestCase {
    func testKnownVectors() {
        XCTAssertEqual(
            SHA256.hex(Data()),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        XCTAssertEqual(
            SHA256.hex(Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        XCTAssertEqual(
            SHA256.hex(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        )
        let million = Data(repeating: UInt8(ascii: "a"), count: 1_000_000)
        XCTAssertEqual(
            SHA256.hex(million),
            "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        )
    }

    func testChunkedUpdatesMatchOneShot() {
        let payload = Data((0..<5000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        var hasher = SHA256.Hasher()
        var offset = 0
        for chunk in [1, 63, 64, 65, 127, 128, 513, 2048] {
            let end = min(offset + chunk, payload.count)
            hasher.update(payload.subdata(in: offset..<end))
            offset = end
        }
        if offset < payload.count {
            hasher.update(payload.subdata(in: offset..<payload.count))
        }
        XCTAssertEqual(hasher.finalizeHex(), SHA256.hex(payload))
    }

    func testChainIDsFollowOCIRule() {
        let diffs = [
            "sha256:" + SHA256.hex(Data("base".utf8)),
            "sha256:" + SHA256.hex(Data("middle".utf8)),
            "sha256:" + SHA256.hex(Data("top".utf8))
        ]
        let chains = OCIArchive.chainIDs(diffIDs: diffs)
        XCTAssertEqual(chains[0], diffs[0])
        XCTAssertEqual(chains[1], "sha256:" + SHA256.hex(Data("\(chains[0]) \(diffs[1])".utf8)))
        XCTAssertEqual(chains[2], "sha256:" + SHA256.hex(Data("\(chains[1]) \(diffs[2])".utf8)))
    }
}
