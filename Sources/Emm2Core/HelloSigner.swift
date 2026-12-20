import Foundation

/// HELLO 建连签名（方案 §5.4.2、§5.4.2.2；对照 src/Jwh.Contracts/Protocol/SignatureCodec.cs）。
///
/// 签名串：
/// `EMM2-AUTH|{deviceId}|{installationId}|{protocolVersion}|{ts}|{nonce}|{seq}|{sha256Hex(bodyWithoutSignature)}`
/// 签名值：`Base64(HMAC-SHA256(key, 签名串))`，key 为 deviceSecret **Base64 解码后的原始字节**。
public enum HelloSigner {
    /// 签名相关错误。
    public enum SignError: Error, Equatable {
        /// deviceSecret 不是合法 Base64 或为空。
        case invalidSecret
    }

    /// 去掉 signature 字段后的规范化 JSON（键按字典序、无空白）。
    public static func canonicalBody(_ body: JSONValue) -> String {
        guard case .object(var pairs) = body else {
            return body.canonicalJSONString
        }
        pairs.removeValue(forKey: "signature")
        return JSONValue.object(pairs).canonicalJSONString
    }

    /// 规范化 body 的 SHA-256 十六进制摘要。
    public static func bodySHA256Hex(_ body: JSONValue) -> String {
        SHA256.hexDigest(canonicalBody(body))
    }

    /// 拼装签名串（installationId 统一小写，与服务端 ToLowerInvariant 一致）。
    public static func signingString(
        deviceId: String,
        installationId: String,
        protocolVersion: Int,
        ts: Int64,
        nonce: String,
        seq: Int64,
        bodySHA256Hex: String
    ) -> String {
        let parts: [String] = [
            ProtocolConstants.authMagic,
            deviceId,
            installationId.lowercased(),
            String(protocolVersion),
            String(ts),
            nonce,
            String(seq),
            bodySHA256Hex
        ]
        return parts.joined(separator: "|")
    }

    /// 计算签名（Base64）。
    public static func signature(secretBase64: String, signingString: String) throws -> String {
        guard let keyData = Data(base64Encoded: secretBase64), !keyData.isEmpty else {
            throw SignError.invalidSecret
        }
        return SHA256.hmacBase64(key: [UInt8](keyData), message: signingString)
    }

    /// 给 HELLO body 补 nonce 与 signature，返回可直接放入信封的 body。
    ///
    /// - Parameters:
    ///   - ts: 信封的 ts，签名字段用的是信封时间戳而不是 body 内的时间。
    ///   - seq: 信封的 seq。
    public static func signHelloBody(
        body: JSONValue,
        deviceId: String,
        installationId: String,
        protocolVersion: Int,
        ts: Int64,
        seq: Int64,
        nonce: String,
        secretBase64: String
    ) throws -> JSONValue {
        var signed = body
        signed["nonce"] = .string(nonce)
        let canonical = signingString(
            deviceId: deviceId,
            installationId: installationId,
            protocolVersion: protocolVersion,
            ts: ts,
            nonce: nonce,
            seq: seq,
            bodySHA256Hex: bodySHA256Hex(signed)
        )
        signed["signature"] = .string(try signature(secretBase64: secretBase64, signingString: canonical))
        return signed
    }

    /// 生成 nonce：32 位十六进制（UUID 去连字符），与服务端联调桩 Guid("N") 长度一致。
    public static func newNonce() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}
