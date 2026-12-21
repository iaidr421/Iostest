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
        "\(appVersionShort)(\(appBuild))"
    }

    /// 语义化版本号（`CFBundleShortVersionString`）：脚本 `manifest.minAppVersion` 比对用。
    static var appVersionShort: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    /// 构建号（`CFBundleVersion`）。
    static var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    }

    /// 页面展示用版本文案（页面不写死版本号，统一由 `getSession/getAppInfo` 下发）。
    static var appVersionText: String {
        "版本 \(appVersionShort) (Build \(appBuild))"
    }

    // MARK: - 仅调试

    /// **仅调试**：登录页（`Resources/WebPages/login.html`）预填的调试账号，两处数值保持一致。
    ///
    /// 服务端当前不校验口令，账号只按用户名解析；这里仅供本地联调与真机自测，
    /// 不要把正式账号写进常量，也不要在登录业务流程（`AuthService`/`NativeBridge`）里默认使用它。
    static let debugLogin = (loginName: "dev-login-01", password: "dev123456")

    /// 客户端页面接口基地址（方案 §8.1：独立公网 HTTPS 端口 `10180`），与页面同源。
    /// 为 nil 时页面走内置文件，`webToken` 与公告/余额接口不联网。
    static var webAPIBaseURL: URL? {
        webBaseURL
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

    // MARK: - 任务执行（方案 §7.5）

    /// 等待 `TASK_ACCEPT_OK` 的超时；超时后用同一 `attemptId` 重发（方案 §5.3）。
    static let acceptOkTimeout: TimeInterval = 10

    /// `TASK_ACCEPT` 重发次数上限（超过即放弃本单元并重新 `TASK_PULL`）。
    static let acceptRetryCount = 2

    /// 等待 `RESULT_ACK` 的超时；超时则本地排队重发（方案 §7.5 第 8 步）。
    static let resultAckTimeout: TimeInterval = 15

    /// `TASK_RESULT` 就地重试次数上限，超过后转入待重发队列（重连后补发）。
    static let maxResultRetries = 4

    /// 单元结束、上报结果之后再次 `TASK_PULL` 的延迟。
    static let pullRetryDelay: TimeInterval = 3

    /// 「已开始且空闲」时的兜底轮询基准间隔：主动 `TASK_PULL`，拿到单元或停止任务后停表。
    static let idlePullInterval: TimeInterval = 5

    /// 空轮退避上限：连续无任务时兜底轮询按倍数退避到该间隔，避免空队列上按固定节奏猛打。
    static let idlePullMaxInterval: TimeInterval = 60

    /// 失败证据里的日志范围：本次执行前 N 分钟（方案 §7.5 第 7 步）。
    static let evidenceLogWindowMinutes = 10

    /// 失败截图 JPEG 质量（方案 §5.2.2：统一 q80）。
    static let evidenceJPEGQuality: CGFloat = 0.8

    /// 单件证据上传的总超时（含 MEDIA_BEGIN/分片/MEDIA_END）。
    static let evidenceUploadTimeout: TimeInterval = 90

    /// 证据上传失败后转入待补传队列，保留天数（超期清理）。
    static let evidencePendingTTLDays = 7

    /// 待补传队列的后台重试间隔（秒）。
    static let evidenceRetryInterval: TimeInterval = 300

    // MARK: - 素材与脚本下载（方案 §5.2.2、§5.3）

    /// `MEDIA_PULL` 等待服务端 ACK / `MEDIA_PUSH` 的超时。
    static let mediaPullAckTimeout: TimeInterval = 15

    /// 单次素材传输（从 `MEDIA_PUSH` 到 `MEDIA_END`）的超时；超时保留已落盘分片以便续传。
    static let mediaTransferTimeout: TimeInterval = 120

    /// 等待服务端推送脚本包（`MEDIA_PUSH purpose=script`）的超时。
    static let scriptSyncTimeout: TimeInterval = 120

    /// 素材缓存保留天数（方案 §8「MediaStore：TTL 7 天」）。
    static let mediaCacheTTLDays = 7

    /// 素材缓存总容量上限（方案 §8「总 2 GB」）。
    static let mediaCacheLimitBytes: Int64 = 2 * 1024 * 1024 * 1024
}
