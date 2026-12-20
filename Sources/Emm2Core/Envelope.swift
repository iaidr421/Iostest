import Foundation

/// 文本帧统一信封（方案 §5.2.1）：v / type / id / ts / seq / ref / body。
/// 校验顺序与 src/Jwh.Contracts/Protocol/EnvelopeCodec.cs 保持一致。
public struct Envelope: Equatable {
    public var v: Int
    public var type: String
    public var id: String
    public var ts: Int64
    public var seq: Int64
    public var ref: String?
    public var body: JSONValue

    public init(
        type: String,
        seq: Int64,
        body: JSONValue = .object([:]),
        id: String = ULID.newId(),
        ts: Int64 = Envelope.nowMilliseconds(),
        ref: String? = nil,
        v: Int = ProtocolConstants.frameVersion
    ) {
        self.v = v
        self.type = type
        self.id = id
        self.ts = ts
        self.seq = seq
        self.ref = ref
        self.body = body
    }

    /// 当前 UTC 毫秒。
    public static func nowMilliseconds() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }

    /// 转成可发送的 JSON 值；ref 为空时不输出该字段（与服务端 JsonIgnoreCondition.WhenWritingNull 一致）。
    public var jsonValue: JSONValue {
        var pairs: [String: JSONValue] = [
            "v": .int(Int64(v)),
            "type": .string(type),
            "id": .string(id),
            "ts": .int(ts),
            "seq": .int(seq),
            "body": body
        ]
        if let ref = ref {
            pairs["ref"] = .string(ref)
        }
        return .object(pairs)
    }

    /// 规范化紧凑 JSON 文本。
    public var encodedString: String {
        jsonValue.canonicalJSONString
    }

    /// 解析文本帧。
    public static func decode(_ text: String) throws -> Envelope {
        guard let value = JSONValue.parse(text), let pairs = value.objectValue else {
            throw EnvelopeError.invalidJSON
        }

        guard let rawVersion = pairs["v"]?.intValue else {
            throw EnvelopeError.missingField("v")
        }
        let version = Int(rawVersion)
        guard version == ProtocolConstants.frameVersion else {
            throw EnvelopeError.unsupportedVersion(version)
        }

        guard let type = pairs["type"]?.stringValue, !type.isEmpty else {
            throw EnvelopeError.missingField("type")
        }
        guard let id = pairs["id"]?.stringValue, !id.isEmpty else {
            throw EnvelopeError.missingField("id")
        }
        guard id.count == ProtocolConstants.commandIdLength else {
            throw EnvelopeError.invalidCommandId(id)
        }
        guard let ts = pairs["ts"]?.intValue, ts > 0 else {
            throw EnvelopeError.missingField("ts")
        }
        guard let seq = pairs["seq"]?.intValue, seq > 0 else {
            throw EnvelopeError.invalidSequence(seq: pairs["seq"]?.intValue ?? 0)
        }

        return Envelope(
            type: type,
            seq: seq,
            body: pairs["body"] ?? .object([:]),
            id: id,
            ts: ts,
            ref: pairs["ref"]?.stringValue,
            v: version
        )
    }

    /// body 的便捷取值。
    public func bodyString(_ key: String) -> String? {
        body[key]?.stringValue
    }

    public func bodyInt(_ key: String) -> Int64? {
        body[key]?.intValue
    }

    public func bodyBool(_ key: String) -> Bool? {
        body[key]?.boolValue
    }
}

/// 信封解析错误。
public enum EnvelopeError: Error, Equatable {
    case invalidJSON
    case missingField(String)
    case unsupportedVersion(Int)
    case invalidCommandId(String)
    case invalidSequence(seq: Int64)
}
