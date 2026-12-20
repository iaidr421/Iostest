import CoreFoundation
import Foundation

/// 无类型 JSON 值：协议信封的 body 是自由结构，用本类型承载。
///
/// 关键约定：**发送出去的字节与参与签名计算的 JSON 文本必须是同一份文本**。
/// 服务端（Jwh.Contracts.SignatureCodec）在验签时会用自己收到的 body 重新规范化后算哈希，
/// 因此这里始终使用 `canonicalJSONString`（键按字典序、无空白）同时用于签名哈希与线上发送。
public enum JSONValue: Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

// MARK: - 解析

extension JSONValue {
    /// 解析 JSON 文本，失败返回 nil。
    public static func parse(_ text: String) -> JSONValue? {
        guard let data = text.data(using: .utf8) else { return nil }
        return parse(data)
    }

    /// 解析 JSON 数据，失败返回 nil。
    public static func parse(_ data: Data) -> JSONValue? {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        return JSONValue(foundationObject: object)
    }

    /// 由 JSONSerialization 的输出构造。
    public init(foundationObject value: Any) {
        if value is NSNull {
            self = .null
            return
        }

        if let string = value as? String {
            self = .string(string)
            return
        }

        if let number = value as? NSNumber {
            if JSONValue.isBooleanNumber(number) {
                self = .bool(number.boolValue)
                return
            }

            let doubleValue = number.doubleValue
            if doubleValue.isFinite && doubleValue == doubleValue.rounded() && abs(doubleValue) < 9.0e15 {
                self = .int(number.int64Value)
            } else {
                self = .double(doubleValue)
            }
            return
        }

        if let array = value as? [Any] {
            self = .array(array.map { JSONValue(foundationObject: $0) })
            return
        }

        if let dictionary = value as? [String: Any] {
            var pairs = [String: JSONValue](minimumCapacity: dictionary.count)
            for (key, item) in dictionary {
                pairs[key] = JSONValue(foundationObject: item)
            }
            self = .object(pairs)
            return
        }

        self = .null
    }

    private static func isBooleanNumber(_ number: NSNumber) -> Bool {
        // JSONSerialization 在 Apple 平台用 __NSCFBoolean 表示 true/false，objCType 为 "c"。
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return true
        }

        return String(cString: number.objCType) == "c"
    }
}

// MARK: - 取值

extension JSONValue {
    public subscript(key: String) -> JSONValue? {
        get {
            if case .object(let pairs) = self {
                return pairs[key]
            }
            return nil
        }
        set {
            guard case .object(var pairs) = self else { return }
            pairs[key] = newValue
            self = .object(pairs)
        }
    }

    public subscript(index: Int) -> JSONValue? {
        if case .array(let items) = self, index >= 0, index < items.count {
            return items[index]
        }
        return nil
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var intValue: Int64? {
        switch self {
        case .int(let value):
            return value
        case .double(let value):
            return value == value.rounded() ? Int64(value) : nil
        case .string(let value):
            return Int64(value)
        default:
            return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .int(let value):
            return Double(value)
        case .double(let value):
            return value
        default:
            return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let items) = self { return items }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let pairs) = self { return pairs }
        return nil
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }
}

// MARK: - 规范化序列化

extension JSONValue {
    /// 键按字典序、无空白的紧凑 JSON；同一份文本既用于签名哈希也用于线上发送。
    public var canonicalJSONString: String {
        var output = String()
        writeCanonical(into: &output)
        return output
    }

    /// 便捷方法：转成 UTF-8 Data 后发送。
    public var canonicalJSONData: Data {
        Data(canonicalJSONString.utf8)
    }

    private func writeCanonical(into output: inout String) {
        switch self {
        case .null:
            output += "null"
        case .bool(let value):
            output += value ? "true" : "false"
        case .int(let value):
            output += String(value)
        case .double(let value):
            output += JSONValue.formatDouble(value)
        case .string(let value):
            JSONValue.appendEscaped(value, into: &output)
        case .array(let items):
            output += "["
            for (index, item) in items.enumerated() {
                if index > 0 { output += "," }
                item.writeCanonical(into: &output)
            }
            output += "]"
        case .object(let pairs):
            output += "{"
            // 与 .NET StringComparer.Ordinal 一致：协议字段均为 ASCII，字典序等价。
            let keys = pairs.keys.sorted()
            for (index, key) in keys.enumerated() {
                if index > 0 { output += "," }
                JSONValue.appendEscaped(key, into: &output)
                output += ":"
                pairs[key]?.writeCanonical(into: &output)
            }
            output += "}"
        }
    }

    private static func formatDouble(_ value: Double) -> String {
        guard value.isFinite else { return "null" }
        // 整数值写成整数字面量，保证服务端「解析后再序列化」时得到同一文本。
        if value == value.rounded() && abs(value) < 1.0e15 {
            return String(Int64(value))
        }
        return String(value)
    }

    /// 与 .NET Utf8JsonWriter 默认编码器对齐：转义控制字符、非 ASCII 以及 HTML 敏感字符。
    private static func appendEscaped(_ value: String, into output: inout String) {
        output += "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"":
                output += "\\\""
            case "\\":
                output += "\\\\"
            case "\u{08}":
                output += "\\b"
            case "\u{0C}":
                output += "\\f"
            case "\n":
                output += "\\n"
            case "\r":
                output += "\\r"
            case "\t":
                output += "\\t"
            default:
                let code = scalar.value
                if code < 0x20 || code > 0x7E || needsDefaultEncoderEscape(code) {
                    appendUnicodeEscape(code, into: &output)
                } else {
                    output.unicodeScalars.append(scalar)
                }
            }
        }
        output += "\""
    }

    private static func needsDefaultEncoderEscape(_ code: UInt32) -> Bool {
        switch code {
        case 0x3C, 0x3E, 0x26, 0x27, 0x2B:
            // < > & ' + ：System.Text.Json 默认编码器会转义这几个 HTML 敏感字符。
            return true
        default:
            return false
        }
    }

    private static func appendUnicodeEscape(_ code: UInt32, into output: inout String) {
        if code <= 0xFFFF {
            output += String(format: "\\u%04X", code)
        } else {
            let value = code - 0x10000
            let high = 0xD800 + (value >> 10)
            let low = 0xDC00 + (value & 0x3FF)
            output += String(format: "\\u%04X\\u%04X", high, low)
        }
    }
}

// MARK: - 便捷构造

extension JSONValue {
    /// 可选字符串转 JSON：nil 记为 null。
    public static func optional(_ value: String?) -> JSONValue {
        guard let value = value else { return .null }
        return .string(value)
    }

    /// 可选整数转 JSON：nil 记为 null。
    public static func optional(_ value: Int64?) -> JSONValue {
        guard let value = value else { return .null }
        return .int(value)
    }
}
