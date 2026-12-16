import CSHA256
import Foundation

/// SHA-256 (FIPS 180-4); сам расчёт в C (`Sources/CSHA256`), чтобы debug-сборка
/// iOS не хешировала OCI-слои на скорости Swift -Onone.
///
/// Нужен и в Linux-тестах, и в iOS-сборке: проверяет, что `sha256:` в
/// OCI-раскладе — это действительно хеш содержимого, а не просто имя файла.
public enum SHA256 {
    public static func hex(_ data: Data) -> String {
        var hasher = Hasher()
        hasher.update(data)
        return hasher.finalizeHex()
    }

    public static func hex(_ bytes: [UInt8]) -> String {
        var hasher = Hasher()
        bytes.withUnsafeBytes { raw in
            hasher.update(raw)
        }
        return hasher.finalizeHex()
    }

    public static func digest(_ data: Data) -> [UInt8] {
        var hasher = Hasher()
        hasher.update(data)
        return hasher.finalize()
    }

    public struct Hasher: Sendable {
        private var ctx = stead_sha256_ctx()

        public init() {
            stead_sha256_init(&ctx)
        }

        public mutating func update(_ data: Data) {
            data.withUnsafeBytes { raw in
                update(raw)
            }
        }

        public mutating func update(_ bytes: [UInt8]) {
            bytes.withUnsafeBytes { raw in
                update(raw)
            }
        }

        mutating func update(_ bytes: UnsafeRawBufferPointer) {
            guard !bytes.isEmpty else { return }
            let base = bytes.bindMemory(to: UInt8.self).baseAddress
            stead_sha256_update(&ctx, base, bytes.count)
        }

        public mutating func finalize() -> [UInt8] {
            var hash = [UInt8](repeating: 0, count: 32)
            hash.withUnsafeMutableBufferPointer { buffer in
                stead_sha256_final(&ctx, buffer.baseAddress)
            }
            return hash
        }

        public mutating func finalizeHex() -> String {
            let bytes = finalize()
            let digits: [UInt8] = Array("0123456789abcdef".utf8)
            var text = [UInt8](repeating: 0, count: 64)
            for (index, byte) in bytes.enumerated() {
                text[index * 2] = digits[Int(byte >> 4)]
                text[index * 2 + 1] = digits[Int(byte & 0x0f)]
            }
            return String(decoding: text, as: UTF8.self)
        }
    }
}
