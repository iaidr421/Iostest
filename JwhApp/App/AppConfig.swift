import Foundation

/// 编译期写死的连接与运行参数。
/// 方案 §5.1：域名与端口在 App 内编译期写死；改版通过重签覆盖安装。
enum AppConfig {
    /// 设备长连接地址。
    ///
    /// 注意：方案 §5.1 写的是 `wss://{host}:{port}/device`，而当前服务端实现
    /// （src/Jwh.Communication/Program.cs）把 WebSocket 端点映射在 `/ws`，默认监听 `http://0.0.0.0:10443`。
    /// 这里以服务端实现为准；生产环境换成 `wss://{host}:10443/ws` 并强制 TLS 1.2+。
    static let gatewayURL = URL(string: "ws://127.0.0.1:10443/ws")!

    /// WebView 页面托管地址（方案 §8.1：独立公网 HTTPS 端口 10180）。
    /// 为 nil 时加载 App 内置本地页面（Resources/WebPages），只用于无服务端时的模拟器自测。
    static let webBaseURL: URL? = nil

    /// 当前 App 版本（随构建号写入 Info.plist）。
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(version)(\(build))"
    }

    /// 协议版本，写入信封 v 与 HELLO body.protocolVersion。
    static let protocolVersion = ProtocolConstants.frameVersion

    /// 平台枚举：10 iOS / 20 Android（方案 §7.3）。
    static let platform = 10

    /// 本机 WDA 基地址（方案 §8.6：客户端只探测，不拉起）。
    static let wdaBaseURL = URL(string: "http://127.0.0.1:8100")!

    /// 单次 WDA 请求超时（方案 §7.5：WDA HTTP 超时 30 秒）。
    static let wdaRequestTimeout: TimeInterval = 30

    /// 本地日志保留天数（方案 §8.1 ClientLogger）。
    static let logRetentionDays = 3

    /// 每天清理日志的时刻（小时，24 小时制）。
    static let logCleanupHour = 3

    /// 远端开关 `client.pip.enabled` 的本地默认值（方案 §8.12：默认开）。
    static let defaultPiPEnabled = true

    /// 单条文本帧上限（方案 §5.2.1）。
    static let maxTextFrameBytes = ProtocolConstants.maxTextFrameBytes

    /// 心跳周期默认值，可被 HELLO_OK.heartbeatMs 覆盖。
    static let defaultHeartbeatMs = ProtocolConstants.heartbeatIntervalMs
}
