import SwiftUI
import WebKit

/// WebView 容器（方案 §8.1 WebViewShell）。
///
/// 每个页面一个 WKWebView：注入 `window.Emm2Native` 桥接脚本、注册同名 message handler、
/// 加载内置页面或服务端 `10180` 页面。
struct WebViewShell: UIViewRepresentable {
    let page: WebPage
    let bridge: NativeBridge

    func makeCoordinator() -> Coordinator {
        Coordinator(page: page, bridge: bridge)
    }

    func makeUIView(context: Context) -> WKWebView {
        let userContentController = WKUserContentController()
        userContentController.add(context.coordinator, name: NativeBridge.handlerName)
        userContentController.addUserScript(WKUserScript(
            source: NativeBridge.bootstrapScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        let configuration = WKWebViewConfiguration()
        configuration.userContentController = userContentController
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never

        context.coordinator.webView = webView
        bridge.register(webView, page: page)
        load(page: page, in: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // 页面内容由服务端驱动，原生不做增量更新。
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.bridge.unregister(webView)
    }

    private func load(page: WebPage, in webView: WKWebView) {
        guard let url = page.url else {
            webView.loadHTMLString(WebViewShell.missingPageHTML(page: page), baseURL: nil)
            return
        }

        if url.isFileURL {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    private static func missingPageHTML(page: WebPage) -> String {
        """
        <!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(page.title)</title></head>
        <body style="font-family:-apple-system;padding:24px;color:#333">
        <h2>\(page.title)</h2>
        <p>未找到页面资源（\(page.localFileName)），也未配置远端页面地址 <code>AppConfig.webBaseURL</code>。</p>
        </body></html>
        """
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let page: WebPage
        let bridge: NativeBridge
        weak var webView: WKWebView?

        init(page: WebPage, bridge: NativeBridge) {
            self.page = page
            self.bridge = bridge
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // 页面加载完成后推一次登录态，避免页面首帧拿不到 session。
            bridge.emitSessionChanged()
        }
    }
}
