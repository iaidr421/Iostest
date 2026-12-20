import Foundation

/// WebView 承载的页面清单（方案 §8.1「客户端页面清单」）。
///
/// 页面正文由服务端在独立公网 HTTPS 端口 `10180` 托管，改版不发 App；
/// `AppConfig.webBaseURL` 为 nil 时回退到 App 内置页面（`Resources/WebPages`），
/// 仅用于没有服务端时的模拟器自测。
enum WebPage: String, CaseIterable, Hashable {
    case login
    case task
    case withdraw
    case notice
    case support

    /// 标签栏标题；登录页不为 nil 但由登录态门控。
    var title: String {
        switch self {
        case .login: return "登录"
        case .task: return "任务"
        case .withdraw: return "提现"
        case .notice: return "公告"
        case .support: return "客服"
        }
    }

    /// 服务端路径（相对 `AppConfig.webBaseURL`）。
    var remotePath: String {
        "/" + rawValue
    }

    /// 内置页面文件名。
    var localFileName: String {
        rawValue + ".html"
    }

    /// 标签栏里的页面（登录页单独门控，不入 Tab）。
    static var tabPages: [WebPage] {
        [.task, .withdraw, .notice, .support]
    }

    /// 解析页面地址：优先远端，缺失时回退内置文件。
    var url: URL? {
        if let base = AppConfig.webBaseURL {
            return URL(string: remotePath, relativeTo: base)
        }
        return Bundle.main.url(forResource: rawValue, withExtension: "html", subdirectory: "WebPages")
    }
}
