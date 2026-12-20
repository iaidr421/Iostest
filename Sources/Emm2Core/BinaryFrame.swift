import Foundation

/// 二进制帧（方案 §5.2.2）：32 字节头 + 分片负载，承载截图、控件树、日志包、脚本包。
///
/// 头字段：magic 4 / ver 1 / flags 1 / headerLen 2 / transferId 16 / chunkIndex 4 / chunkCount 4，
/// 除 transferId 外多字节字段均为小端。
///
/// 待确认（与 E5 服务端二进制通道对齐时定稿）：transferId 的 16 字节取 GUID 的哪种排布，
/// 这里按 RFC 4122（UUID 大端）实现；.NET `Guid.ToByteArray()` 对前三段是小端，
/// 若服务端用 `Guid.ToByteArray()` 需改为同款排布，否则只在跨端联调时表现为 transferId 不匹配。
public struct BinaryFrame: Equatable {
    public static let headerLength = 32
    public static let magic: [UInt8] = [0x45, 0x32, 0x42, 0x31]
    /// 建议分片大小 256 KB，上限 512 KB。
    public static let recommendedChunkSize = 256 * 1024
    public static let maxChunkSize = 512 * 1024

    public var version: UInt8
    public var isLastChunk: Bool
    public var transferId: UUID
    public var chunkIndex: UInt32
    public var chunkCount: UInt32
    public var payload: [UInt8]

    public init(
        transferId: UUID,
        chunkIndex: UInt32,
        chunkCount: UInt32,
        isLastChunk: Bool,
        payload: [UInt8],
        version: UInt8 = 1
    ) {
        self.version = version
        self.isLastChunk = isLastChunk
        self.transferId = transferId
        self.chunkIndex = chunkIndex
        self.chunkCount = chunkCount
        self.payload = payload
    }

    /// 序列化为字节流。
    public func encoded() -> Data {
        var data = Data(capacity: BinaryFrame.headerLength + payload.count)
        data.append(contentsOf: BinaryFrame.magic)
        data.append(version)
        data.append(isLastChunk ? 1 : 0)
        BinaryFrame.appendUInt16(&data, UInt16(BinaryFrame.headerLength))
        data.append(contentsOf: BinaryFrame.transferIdBytes(transferId))
        BinaryFrame.appendUInt32(&data, chunkIndex)
        BinaryFrame.appendUInt32(&data, chunkCount)
        data.append(contentsOf: payload)
        return data
    }

    /// 解析字节流。
    public static func decode(_ data: Data) throws -> BinaryFrame {
        let bytes = [UInt8](data)
        guard bytes.count >= headerLength else {
            throw BinaryFrameError.truncated
        }
        guard Array(bytes[0..<4]) == magic else {
            throw BinaryFrameError.invalidMagic
        }
        guard bytes[4] == 1 else {
            throw BinaryFrameError.unsupportedVersion(bytes[4])
        }

        let declaredHeaderLength = Int(readUInt16(bytes, offset: 6))
        guard declaredHeaderLength == headerLength else {
            throw BinaryFrameError.invalidHeaderLength(declaredHeaderLength)
        }

        let transferId = UUID(uuid: (
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15],
            bytes[16], bytes[17], bytes[18], bytes[19],
            bytes[20], bytes[21], bytes[22], bytes[23]
        ))

        return BinaryFrame(
            transferId: transferId,
            chunkIndex: readUInt32(bytes, offset: 24),
            chunkCount: readUInt32(bytes, offset: 28),
            isLastChunk: (bytes[5] & 0x01) != 0,
            payload: Array(bytes[headerLength...]),
            version: bytes[4]
        )
    }

    /// 把一段文件数据切成帧（供上报日志包 / 证据时使用）。
    public static func slice(
        _ data: Data,
        transferId: UUID,
        chunkSize: Int = BinaryFrame.recommendedChunkSize
    ) -> [BinaryFrame] {
        let bytes = [UInt8](data)
        let size = max(1, min(chunkSize, maxChunkSize))
        var frames: [BinaryFrame] = []

        if bytes.isEmpty {
            return [BinaryFrame(transferId: transferId, chunkIndex: 0, chunkCount: 1, isLastChunk: true, payload: [])]
        }

        var offset = 0
        while offset < bytes.count {
            let end = min(offset + size, bytes.count)
            let payload = Array(bytes[offset..<end])
            frames.append(BinaryFrame(
                transferId: transferId,
                chunkIndex: UInt32(frames.count),
                chunkCount: 0,
                isLastChunk: end >= bytes.count,
                payload: payload
            ))
            offset = end
        }

        let total = UInt32(frames.count)
        return frames.map { frame in
            var updated = frame
            updated.chunkCount = total
            return updated
        }
    }

    private static func transferIdBytes(_ transferId: UUID) -> [UInt8] {
        withUnsafeBytes(of: transferId.uuid) { rawBuffer in
            Array(rawBuffer)
        }
    }

    private static func appendUInt16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private static func readUInt16(_ bytes: [UInt8], offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32(_ bytes: [UInt8], offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}

/// 二进制帧解析错误。
public enum BinaryFrameError: Error, Equatable {
    case truncated
    case invalidMagic
    case unsupportedVersion(UInt8)
    case invalidHeaderLength(Int)
}
