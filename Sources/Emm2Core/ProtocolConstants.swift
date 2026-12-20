import Foundation

/// 线上协议常量，与 src/Jwh.Contracts/ProtocolConstants.cs 及方案 §5.2.1、§5.4.2 保持一致。
public enum ProtocolConstants {
    /// HELLO 握手签名串前缀（方案 §5.4.2）。
    public static let authMagic = "EMM2-AUTH"

    /// 逐帧签名魔数，P1 未启用，仅保留常量（方案 §5.4.2「信任边界与逐帧签名」）。
    public static let frameMagic = "EMM2-FRAME"

    /// 信封字段 v 的当前值。
    public static let frameVersion = 1

    /// 单条文本帧上限 64 KB。
    public static let maxTextFrameBytes = 64 * 1024

    /// 入站 seq 期望窗口大小（方案 §5.2.1）。
    public static let sequenceWindowSize = 64

    /// 指令 ID 长度：26 位 ULID。
    public static let commandIdLength = 26

    /// HELLO 允许的时钟偏差（秒），对应 ERROR CLOCK_SKEW（方案 §5.4.2 第 3 步）。
    public static let clockSkewSeconds = 300

    /// sessionToken 默认有效期（分钟）。
    public static let sessionTokenMinutes = 30

    /// 心跳周期（毫秒），服务端可经 HELLO_OK.heartbeatMs 覆盖（方案 §5.5）。
    public static let heartbeatIntervalMs = 10_000

    /// 服务端判定离线的连续丢心跳时长（秒）。
    public static let heartbeatTimeoutSeconds = 30

    /// 业务关闭码（方案 §5.4.2.2）。
    public enum CloseCode {
        /// 会话失效 / 未鉴权 / sessionToken 过期。
        public static let authRequired = 4401
        /// 设备被吊销。
        public static let revoked = 4403
        /// 心跳超时。
        public static let heartbeatTimeout = 4408
        /// 会话被新连接接管。
        public static let takeover = 4409
    }
}
