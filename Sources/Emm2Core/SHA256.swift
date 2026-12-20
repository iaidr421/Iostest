import Foundation

/// 纯 Swift 的 SHA-256 / HMAC-SHA256。
///
/// 为什么不直接用 CryptoKit：HELLO 签名是客户端唯一强依赖的密码学运算，
/// 用自实现可让 `Sources/Emm2Core` 保持零平台依赖，便于在 macOS/Linux 上跑单测，
/// 也便于与服务端常量表逐字节对照（方案 §5.4.2.2 给出的固定向量）。
public enum SHA256 {
    private static let roundConstants: [UInt32] = [
        0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5, 0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
        0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3, 0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
        0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC, 0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
        0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7, 0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
        0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13, 0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
        0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3, 0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
        0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5, 0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
        0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208, 0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2
    ]

    /// 32 位循环右移（SHA-256 的 σ/Σ 函数使用）。
    private static func rotr(_ value: UInt32, _ count: UInt32) -> UInt32 {
        (value >> count) | (value << (32 - count))
    }

    /// 计算 SHA-256 摘要。
    public static func hash(_ message: [UInt8]) -> [UInt8] {
        var h0: UInt32 = 0x6A09E667
        var h1: UInt32 = 0xBB67AE85
        var h2: UInt32 = 0x3C6EF372
        var h3: UInt32 = 0xA54FF53A
        var h4: UInt32 = 0x510E527F
        var h5: UInt32 = 0x9B05688C
        var h6: UInt32 = 0x1F83D9AB
        var h7: UInt32 = 0x5BE0CD19

        var padded = message
        let bitLength = UInt64(message.count) * 8
        padded.append(0x80)
        while padded.count % 64 != 56 {
            padded.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            padded.append(UInt8((bitLength >> UInt64(shift)) & 0xFF))
        }

        var schedule = [UInt32](repeating: 0, count: 64)
        var offset = 0
        while offset < padded.count {
            for index in 0..<16 {
                let base = offset + index * 4
                schedule[index] = (UInt32(padded[base]) << 24)
                    | (UInt32(padded[base + 1]) << 16)
                    | (UInt32(padded[base + 2]) << 8)
                    | UInt32(padded[base + 3])
            }

            for index in 16..<64 {
                let s0 = rotr(schedule[index - 15], 7) ^ rotr(schedule[index - 15], 18) ^ (schedule[index - 15] >> 3)
                let s1 = rotr(schedule[index - 2], 17) ^ rotr(schedule[index - 2], 19) ^ (schedule[index - 2] >> 10)
                schedule[index] = schedule[index - 16] &+ s0 &+ schedule[index - 7] &+ s1
            }

            var a = h0
            var b = h1
            var c = h2
            var d = h3
            var e = h4
            var f = h5
            var g = h6
            var h = h7

            for index in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let choose = (e & f) ^ (~e & g)
                let temp1 = h &+ s1 &+ choose &+ roundConstants[index] &+ schedule[index]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let majority = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ majority

                h = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }

            h0 = h0 &+ a
            h1 = h1 &+ b
            h2 = h2 &+ c
            h3 = h3 &+ d
            h4 = h4 &+ e
            h5 = h5 &+ f
            h6 = h6 &+ g
            h7 = h7 &+ h

            offset += 64
        }

        var digest = [UInt8]()
        digest.reserveCapacity(32)
        for word in [h0, h1, h2, h3, h4, h5, h6, h7] {
            digest.append(UInt8((word >> 24) & 0xFF))
            digest.append(UInt8((word >> 16) & 0xFF))
            digest.append(UInt8((word >> 8) & 0xFF))
            digest.append(UInt8(word & 0xFF))
        }
        return digest
    }

    /// 计算 SHA-256 摘要（Data 入口）。
    public static func hash(_ message: Data) -> [UInt8] {
        hash([UInt8](message))
    }

    /// 小写十六进制摘要。
    public static func hexDigest(_ message: [UInt8]) -> String {
        hexString(hash(message))
    }

    /// 小写十六进制摘要（字符串按 UTF-8 编码）。
    public static func hexDigest(_ message: String) -> String {
        hexDigest(Array(message.utf8))
    }

    /// HMAC-SHA256，返回 32 字节原始摘要。
    public static func hmac(key: [UInt8], message: [UInt8]) -> [UInt8] {
        let blockSize = 64
        var normalizedKey = key
        if normalizedKey.count > blockSize {
            normalizedKey = hash(normalizedKey)
        }
        if normalizedKey.count < blockSize {
            normalizedKey.append(contentsOf: [UInt8](repeating: 0, count: blockSize - normalizedKey.count))
        }

        var innerPad = [UInt8](repeating: 0, count: blockSize)
        var outerPad = [UInt8](repeating: 0, count: blockSize)
        for index in 0..<blockSize {
            innerPad[index] = normalizedKey[index] ^ 0x36
            outerPad[index] = normalizedKey[index] ^ 0x5C
        }

        let innerDigest = hash(innerPad + message)
        return hash(outerPad + innerDigest)
    }

    /// HMAC-SHA256 后取 Base64，用于 HELLO 签名。
    public static func hmacBase64(key: [UInt8], message: String) -> String {
        Data(hmac(key: key, message: Array(message.utf8))).base64EncodedString()
    }

    /// 小写十六进制字符串。
    public static func hexString(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var output = [UInt8]()
        output.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            output.append(digits[Int(byte >> 4)])
            output.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: output, as: UTF8.self)
    }
}
