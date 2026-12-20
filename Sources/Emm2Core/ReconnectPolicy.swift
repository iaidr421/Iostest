import Foundation

/// 断线重连退避（方案 §5.6.1）：1、2、4、8、16 秒，之后固定 30 秒，带 ±20% 抖动。
///
/// 两套口径：
/// - 网络类断开：持续重试，永不放弃；
/// - 鉴权失败（AUTH_FAILED）：连续 6 次后退避停止，提示重新登录。
public struct ReconnectPolicy {
    /// 前几次的快速退避序列（秒）。
    public var quickDelays: [TimeInterval]
    /// 稳定期的固定退避（秒）。
    public var steadyDelay: TimeInterval
    /// 抖动比例，0.2 表示 ±20%。
    public var jitterRatio: Double
    /// 连接稳定多久后重置计数（秒）。
    public var stableResetInterval: TimeInterval
    /// 鉴权失败连续次数上限。
    public var maxAuthFailures: Int

    /// 连续失败次数。
    public private(set) var consecutiveFailures: Int
    /// 连续鉴权失败次数。
    public private(set) var authFailures: Int

    public init(
        quickDelays: [TimeInterval] = [1, 2, 4, 8, 16],
        steadyDelay: TimeInterval = 30,
        jitterRatio: Double = 0.2,
        stableResetInterval: TimeInterval = 60,
        maxAuthFailures: Int = 6
    ) {
        self.quickDelays = quickDelays
        self.steadyDelay = steadyDelay
        self.jitterRatio = jitterRatio
        self.stableResetInterval = stableResetInterval
        self.maxAuthFailures = maxAuthFailures
        self.consecutiveFailures = 0
        self.authFailures = 0
    }

    /// 第 attempt 次失败后的基础退避（未加抖动），attempt 从 1 开始。
    public func baseDelay(attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return quickDelays.first ?? steadyDelay }
        if attempt <= quickDelays.count {
            return quickDelays[attempt - 1]
        }
        return steadyDelay
    }

    /// 加抖动后的退避；`unitRandom` ∈ [0,1]，0.5 表示不偏移（便于单测）。
    public func delay(attempt: Int, unitRandom: Double) -> TimeInterval {
        let clamped = min(max(unitRandom, 0.0), 1.0)
        let factor = 1.0 - jitterRatio + 2.0 * jitterRatio * clamped
        return baseDelay(attempt: attempt) * factor
    }

    /// 记录一次连接失败；返回下次重连等待秒数，nil 表示应停止重连（需重新登录）。
    public mutating func recordFailure(isAuthFailure: Bool, unitRandom: Double? = nil) -> TimeInterval? {
        if isAuthFailure {
            authFailures += 1
            if authFailures >= maxAuthFailures {
                return nil
            }
        } else {
            authFailures = 0
        }

        consecutiveFailures += 1
        let random = unitRandom ?? Double.random(in: 0.0...1.0)
        return delay(attempt: consecutiveFailures, unitRandom: random)
    }

    /// 连接已稳定运行到重置阈值时调用，清零计数。
    public mutating func recordStable() {
        consecutiveFailures = 0
        authFailures = 0
    }

    /// 给定本次连接已持续时长，判断是否应重置计数。
    public mutating func resetIfStable(elapsed: TimeInterval) -> Bool {
        guard elapsed >= stableResetInterval else { return false }
        recordStable()
        return true
    }

    /// 归零，用于用户主动重连。
    public mutating func reset() {
        consecutiveFailures = 0
        authFailures = 0
    }
}
