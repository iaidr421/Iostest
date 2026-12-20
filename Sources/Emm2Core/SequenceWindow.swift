import Foundation

/// 连接内入站 seq 窗口（方案 §5.2.1）：接受 [highest+1, highest+64]，窗口内重复与过期帧拒绝。
///
/// 实现与 src/Jwh.Contracts/Protocol/SequenceWindow.cs 保持一致：
/// 服务端对「超前」的 seq 是宽容的（重置掩码后接受），客户端也按同一口径判定，
/// 避免同一份帧在两个方向上得出不同结论。
public struct SequenceWindow {
    /// seq 校验结论。
    public enum Result: Equatable {
        /// 可处理。
        case accepted
        /// 窗口内重复，丢弃。
        case duplicate
        /// 小于等于已收到的最小窗口，或超出允许窗口。
        case outOfWindow
        /// seq 非法（小于 1）。
        case invalid
    }

    private let windowSize: Int
    private var highestSeq: Int64
    private var receivedMask: UInt64

    public init(windowSize: Int = ProtocolConstants.sequenceWindowSize) {
        self.windowSize = windowSize
        self.highestSeq = 0
        self.receivedMask = 0
    }

    /// 已接受的最高 seq。
    public var highest: Int64 {
        highestSeq
    }

    /// 校验并按需推进窗口。
    public mutating func accept(_ seq: Int64) -> Result {
        if seq <= 0 {
            return .invalid
        }

        if highestSeq == 0 {
            if seq > Int64(windowSize) {
                return .outOfWindow
            }
            highestSeq = seq
            receivedMask = 1
            return .accepted
        }

        if seq > highestSeq {
            let shift = seq - highestSeq
            if shift >= 64 {
                receivedMask = 0
            } else {
                receivedMask = receivedMask << UInt64(shift)
            }
            receivedMask = receivedMask | 1
            highestSeq = seq
            return .accepted
        }

        let age = highestSeq - seq
        if age >= 64 || age >= Int64(windowSize) {
            return .outOfWindow
        }

        let bit: UInt64 = 1 << UInt64(age)
        if (receivedMask & bit) != 0 {
            return .duplicate
        }

        receivedMask = receivedMask | bit
        return .accepted
    }
}
