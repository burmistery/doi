// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// SHA-256 инкрементально, на чистом Swift.
///
/// Зачем свой: `SteadCore` знает только Foundation и собирается на Linux
/// (`Package.swift` — ни одной внешней зависимости), а `CryptoKit` есть только
/// на Apple-платформах. Контрольная сумма нужна именно в ядре: ею проверяются
/// блобы реестра, и без неё тест «битый слой» не написать.
///
/// Считаем по ходу записи: `update` получает куски по мере прихода из сети,
/// `finalize`/`hexDigest` — только в конце.
public struct SHA256: Sendable {
    /// Первые 32 бита дробных частей кубических корней первых 64 простых чисел.
    private static let constants: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    private var state: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ]
    private var tail: [UInt8] = []
    private var bytesSoFar: UInt64 = 0

    public init() {
        tail.reserveCapacity(64)
    }

    /// Кусками: сеть отдаёт по 8 КБ, файл читается блоками.
    public mutating func update<C: Collection>(_ bytes: C) where C.Element == UInt8 {
        bytesSoFar &+= UInt64(bytes.count)
        var index = bytes.startIndex
        if !tail.isEmpty {
            let need = 64 - tail.count
            let take = min(need, bytes.count)
            tail.append(contentsOf: bytes[index..<bytes.index(index, offsetBy: take)])
            index = bytes.index(index, offsetBy: take)
            if tail.count == 64 {
                compress(tail)
                tail.removeAll(keepingCapacity: true)
            }
        }
        while bytes.distance(from: index, to: bytes.endIndex) >= 64 {
            let end = bytes.index(index, offsetBy: 64)
            compress(Array(bytes[index..<end]))
            index = end
        }
        if index < bytes.endIndex {
            tail.append(contentsOf: bytes[index...])
        }
    }

    public mutating func update(_ data: Data) {
        update(Array(data))
    }

    /// Дополняет сообщение по стандарту и отдаёт 32 байта суммы.
    public mutating func finalize() -> [UInt8] {
        let bitLength = bytesSoFar &* 8
        var padding: [UInt8] = [0x80]
        let afterMark = Int((bytesSoFar &+ 1) % 64)
        let zeros = afterMark <= 56 ? 56 - afterMark : 120 - afterMark
        padding.append(contentsOf: repeatElement(0, count: zeros))
        for shift in stride(from: 56, through: 0, by: -8) {
            padding.append(UInt8((bitLength >> UInt64(shift)) & 0xff))
        }
        // Дополнение приписывается к хвосту и добивает его до целых блоков;
        // счётчик длины уже не нужен.
        tail.append(contentsOf: padding)
        var offset = 0
        while offset < tail.count {
            compress(Array(tail[offset..<(offset + 64)]))
            offset += 64
        }
        tail.removeAll(keepingCapacity: true)
        var digest: [UInt8] = []
        digest.reserveCapacity(32)
        for word in state {
            digest.append(UInt8((word >> 24) & 0xff))
            digest.append(UInt8((word >> 16) & 0xff))
            digest.append(UInt8((word >> 8) & 0xff))
            digest.append(UInt8(word & 0xff))
        }
        return digest
    }

    /// `sha256:<hex>` — в том виде, в каком digest ходит в OCI.
    public mutating func ociDigest() -> String {
        "sha256:" + finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Разовая сумма от готовых данных.
    public static func digest<C: Collection>(of bytes: C) -> String where C.Element == UInt8 {
        var hasher = SHA256()
        hasher.update(bytes)
        return hasher.ociDigest()
    }

    public static func digest(of data: Data) -> String {
        digest(of: [UInt8](data))
    }

    private mutating func compress(_ block: [UInt8]) {
        var w = [UInt32](repeating: 0, count: 64)
        for index in 0..<16 {
            let offset = index * 4
            w[index] = UInt32(block[offset]) << 24
                | UInt32(block[offset + 1]) << 16
                | UInt32(block[offset + 2]) << 8
                | UInt32(block[offset + 3])
        }
        for index in 16..<64 {
            let s0 = rotate(w[index - 15], 7) ^ rotate(w[index - 15], 18) ^ (w[index - 15] >> 3)
            let s1 = rotate(w[index - 2], 17) ^ rotate(w[index - 2], 19) ^ (w[index - 2] >> 10)
            w[index] = w[index - 16] &+ s0 &+ w[index - 7] &+ s1
        }

        var a = state[0], b = state[1], c = state[2], d = state[3]
        var e = state[4], f = state[5], g = state[6], h = state[7]
        for index in 0..<64 {
            let s1 = rotate(e, 6) ^ rotate(e, 11) ^ rotate(e, 25)
            let choose = (e & f) ^ (~e & g)
            let temp1 = h &+ s1 &+ choose &+ Self.constants[index] &+ w[index]
            let s0 = rotate(a, 2) ^ rotate(a, 13) ^ rotate(a, 22)
            let majority = (a & b) ^ (a & c) ^ (b & c)
            let temp2 = s0 &+ majority
            h = g; g = f; f = e
            e = d &+ temp1
            d = c; c = b; b = a
            a = temp1 &+ temp2
        }
        state[0] = state[0] &+ a
        state[1] = state[1] &+ b
        state[2] = state[2] &+ c
        state[3] = state[3] &+ d
        state[4] = state[4] &+ e
        state[5] = state[5] &+ f
        state[6] = state[6] &+ g
        state[7] = state[7] &+ h
    }

    private func rotate(_ value: UInt32, _ amount: UInt32) -> UInt32 {
        (value >> amount) | (value << (32 - amount))
    }
}
