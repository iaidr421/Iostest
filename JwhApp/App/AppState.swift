import Combine
import Foundation

/// 全局界面状态：只保存「展示用」数据，敏感凭证一律在 SecureStore（Keychain）。
final class AppState: ObservableObject {
    /// 是否已完成登录（持有设备密钥）。
    @Published var isLoggedIn = false

    /// 连接状态文案。
    @Published var connectionStatus = "未连接"

    /// 当前用户与设备。
    @Published var userName = ""
    @Published var userNo = ""
    @Published var deviceNo = ""

    /// 任务状态。
    @Published var taskRunning = false
    @Published var taskSummary = "空闲"

    /// 环境就绪度。
    @Published var wdaReady = false
    @Published var wdaDetail = "未探测"

    /// 画中画：远端开关 + 本地降级提示。
    @Published var pipEnabled = AppConfig.defaultPiPEnabled
    @Published var pipFallbackVisible = false

    /// 公告未读数，由心跳 hasPending 与页面「全部已读」回写触发刷新。
    @Published var noticeUnread = 0

    /// 当前选中的标签页（页面可通过 `switchTab` 桥接方法切换，方案 §8.1「页内跳转」）。
    @Published var selectedTab: WebPage = .task

    /// 最近一条给用户看的提示（错误或成功）。
    @Published var lastMessage = ""

    /// 首次启动时生成的自检摘要，仅用于本地展示。
    @Published var diagnosticsSummary = ""

    func post(_ message: String) {
        lastMessage = message
    }
}
