import Foundation

/// SHA-256 (FIPS 180-4) без внешних зависимостей.
///
/// Нужен и в Linux-тестах, и в iOS-сборке: проверяет, что `sha256:` в
/// OCI-раскладе — это действительно хеш содержимого, а не просто имя файла.
public enum SHA256 {
    public static func hex(_ data: Data) -> String {
        var hasher = Hasher()
        data.withUnsafeBytes { raw in
            hasher.update(UnsafeRawBufferPointer(raw))
        }
        return hasher.finalizeHex()
    }

    public static func hex(_ bytes: [UInt8]) -> String {
        var hasher = Hasher()
        bytes.withUnsafeBytes { raw in
            hasher.update(UnsafeRawBufferPointer(raw))
        }
        return hasher.finalizeHex()
    }

    public static func digest(_ data: Data) -> [UInt8] {
        var hasher = Hasher()
        data.withUnsafeBytes { raw in
            hasher.update(UnsafeRawBufferPointer(raw))
        }
        return hasher.finalize()
    }

    public struct Hasher: Sendable {
        private var state: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
        ]
        private var buffer = [UInt8](repeating: 0, count: 64)
        private var bufferCount = 0
        private var totalBytes: UInt64 = 0

        public init() {}

        public mutating func update(_ data: Data) {
            data.withUnsafeBytes { raw in
                update(UnsafeRawBufferPointer(raw))
            }
        }

        public mutating func update(_ bytes: [UInt8]) {
            bytes.withUnsafeBytes { raw in
                update(UnsafeRawBufferPointer(raw))
            }
        }

        fileprivate mutating func update(_ bytes: UnsafeRawBufferPointer) {
            guard !bytes.isEmpty else { return }
            totalBytes &+= UInt64(bytes.count)
            var offset = 0

            if bufferCount > 0 {
                let take = min(64 - bufferCount, bytes.count)
                for i in 0..<take {
                    buffer[bufferCount + i] = bytes[offset + i]
                }
                bufferCount += take
                offset += take
                if bufferCount == 64 {
                    buffer.withUnsafeBytes { block in
                        process(UnsafeRawBufferPointer(block))
                    }
                    bufferCount = 0
                }
            }

            while offset + 64 <= bytes.count {
                process(UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + 64)]))
                offset += 64
            }

            if offset < bytes.count {
                let rest = bytes.count - offset
                for i in 0..<rest {
                    buffer[i] = bytes[offset + i]
                }
                bufferCount = rest
            }
        }

        public mutating func finalize() -> [UInt8] {
            let bitLength = totalBytes &* 8
            let remainder = Int(totalBytes % 64)
            let zeroCount = remainder < 56 ? 55 - remainder : 119 - remainder
            var padding: [UInt8] = [0x80]
            padding.append(contentsOf: [UInt8](repeating: 0, count: zeroCount))
            for shift in stride(from: 56, through: 0, by: -8) {
                padding.append(UInt8((bitLength >> UInt64(shift)) & 0xff))
            }
            padding.withUnsafeBytes { raw in
                // Длина уже учтена в bitLength; update лишь дожмёт блоки.
                update(UnsafeRawBufferPointer(raw))
            }
            var result: [UInt8] = []
            result.reserveCapacity(32)
            for value in state {
                result.append(UInt8((value >> 24) & 0xff))
                result.append(UInt8((value >> 16) & 0xff))
                result.append(UInt8((value >> 8) & 0xff))
                result.append(UInt8(value & 0xff))
            }
            return result
        }

        public mutating func finalizeHex() -> String {
            finalize().map { String(format: "%02x", $0) }.joined()
        }

        private mutating func process(_ block: UnsafeRawBufferPointer) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let j = i * 4
                w[i] = (UInt32(block[j]) << 24)
                    | (UInt32(block[j + 1]) << 16)
                    | (UInt32(block[j + 2]) << 8)
                    | UInt32(block[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotateRight(w[i - 15], 7) ^ rotateRight(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotateRight(w[i - 2], 17) ^ rotateRight(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = state[0]
            var b = state[1]
            var c = state[2]
            var d = state[3]
            var e = state[4]
            var f = state[5]
            var g = state[6]
            var h = state[7]

            for i in 0..<64 {
                let s1 = rotateRight(e, 6) ^ rotateRight(e, 11) ^ rotateRight(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let t1 = h &+ s1 &+ ch &+ SHA256.k[i] &+ w[i]
                let s0 = rotateRight(a, 2) ^ rotateRight(a, 13) ^ rotateRight(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                h = g
                g = f
                f = e
                e = d &+ t1
                d = c
                c = b
                b = a
                a = t1 &+ t2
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

        private func rotateRight(_ value: UInt32, _ count: UInt32) -> UInt32 {
            (value >> count) | (value << (32 - count))
        }
    }

    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]
}
