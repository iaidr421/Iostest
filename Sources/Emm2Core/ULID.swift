import Foundation

/// 26 位 ULID 生成，与 src/Jwh.Contracts/Protocol/Ulid.cs 逐字节对齐：
/// 48 位毫秒时间戳（10 字符）+ 80 位随机数（16 字符），Crockford Base32 编码。
public enum ULID {
    private static let alphabet: [Character] = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// 生成新的指令 ID。
    public static func newId(now: Date = Date()) -> String {
        let timestampMs = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        return newId(timestampMs: timestampMs)
    }

    /// 指定时间戳生成（便于单测）。
    public static func newId(timestampMs: Int64) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in 0..<6 {
            bytes[index] = UInt8((timestampMs >> Int64((5 - index) * 8)) & 0xFF)
        }

        var generator = SystemRandomNumberGenerator()
        for index in 6..<16 {
            bytes[index] = UInt8.random(in: 0...255, using: &generator)
        }

        return encode(bytes)
    }

    /// 是否为合法的 26 位 ULID 文本。
    public static func isValid(_ text: String) -> Bool {
        guard text.count == 26 else { return false }
        return text.allSatisfy { character in alphabet.contains(character) }
    }

    private static func encode(_ bytes: [UInt8]) -> String {
        var characters = [Character](repeating: "0", count: 26)

        var timestamp: UInt64 = 0
        for index in 0..<6 {
            timestamp = (timestamp << 8) | UInt64(bytes[index])
        }
        for index in stride(from: 9, through: 0, by: -1) {
            characters[index] = alphabet[Int(timestamp & 0x1F)]
            timestamp >>= 5
        }

        var high: UInt64 = 0
        for index in 6..<11 {
            high = (high << 8) | UInt64(bytes[index])
        }
        for index in stride(from: 17, through: 10, by: -1) {
            characters[index] = alphabet[Int(high & 0x1F)]
            high >>= 5
        }

        var low: UInt64 = 0
        for index in 11..<16 {
            low = (low << 8) | UInt64(bytes[index])
        }
        for index in stride(from: 25, through: 18, by: -1) {
            characters[index] = alphabet[Int(low & 0x1F)]
            low >>= 5
        }

        return String(characters)
    }
}
