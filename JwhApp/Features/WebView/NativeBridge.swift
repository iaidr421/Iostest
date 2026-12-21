import Foundation
import WebKit

/// WebView 与原生之间的 JS Bridge（方案 §8.1 NativeBridge）。
///
/// 白名单方法：`login`、`startTask`、`stopTask`、`getDeviceStatus`、`openWithdrawal`、`openSupport`、`getSession`。
/// 安全约束：
/// - 只接受来自本 App 创建的主框架（`isMainFrame` 且来源为内置文件或 `webBaseURL` 同源）；
/// - 参数按类型与长度校验；
/// - **绝不执行页面传来的脚本**，原生只回 JSON 数据。
final class NativeBridge: NSObject, WKScriptMessageHandler {
    static let handlerName = "emm2Native"

    /// 白名单方法（含页面跳转与公告读写）。
    static let allowedMethods: Set<String> = [
        "login", "startTask", "stopTask", "getDeviceStatus", "openWithdrawal", "openSupport", "getSession",
        "getNotices", "markNoticesRead", "getAppInfo", "switchTab"
    ]

    /// 注入到页面文档开头的桥接脚本：暴露 `window.Emm2Native.invoke(method, payload)`（返回 Promise）
    /// 与 `window.Emm2Native.on(event, handler)`（只订阅原生事件，不轮询）。
    static let bootstrapScript = """
    (function () {
      if (window.Emm2Native) { return; }
      var pending = {};
      var seq = 0;
      var listeners = {};

      function resolve(callId, ok, payloadJson) {
        var entry = pending[callId];
        if (!entry) { return; }
        delete pending[callId];
        var payload = null;
        try { payload = payloadJson ? JSON.parse(payloadJson) : null; } catch (e) { payload = null; }
        if (ok) { entry.resolve(payload); } else { entry.reject(payload || { code: 'BRIDGE_ERROR' }); }
      }

      function emit(name, payloadJson) {
        var handlers = listeners[name] || [];
        var payload = null;
        try { payload = payloadJson ? JSON.parse(payloadJson) : null; } catch (e) { payload = null; }
        for (var i = 0; i < handlers.length; i++) {
          try { handlers[i](payload); } catch (e) { /* 页面自身异常不影响原生 */ }
        }
      }

      function invoke(method, payload) {
        return new Promise(function (resolvePromise, rejectPromise) {
          seq += 1;
          var callId = 'c' + Date.now() + '_' + seq;
          pending[callId] = { resolve: resolvePromise, reject: rejectPromise };
          try {
            window.webkit.messageHandlers.\(handlerName).postMessage({
              callId: callId,
              method: String(method),
              payload: payload || {}
            });
          } catch (e) {
            delete pending[callId];
            rejectPromise({ code: 'BRIDGE_UNAVAILABLE' });
          }
        });
      }

      function on(name, handler) {
        if (!listeners[name]) { listeners[name] = []; }
        listeners[name].push(handler);
      }

      window.Emm2Native = { invoke: invoke, on: on, __resolve: resolve, __emit: emit };
    })();
    """

    /// 当前注册的页面容器（同一时刻每个页面最多一个）。
    private var registered: [WebPage: WeakWebView] = [:]
    private let lock = NSLock()

    weak var environment: AppEnvironment?

    // MARK: - 注册

    func register(_ webView: WKWebView, page: WebPage) {
        lock.lock()
        registered[page] = WeakWebView(value: webView)
        lock.unlock()
    }

    func unregister(_ webView: WKWebView) {
        lock.lock()
        registered = registered.filter { $0.value.value !== webView }
        lock.unlock()
    }

    // MARK: - 原生 → 页面事件（方案 §8.1：sessionChanged / taskStateChanged / noticeUpdated / balanceUpdated）

    func emitSessionChanged() {
        guard let environment = environment else { return }
        let payload = environment.sessionPayload()
        emit(event: "sessionChanged", payload: payload)
    }

    func emitTaskStateChanged(_ payload: JSONValue) {
        emit(event: "taskStateChanged", payload: payload)
    }

    func emitNoticeUpdated() {
        guard let environment = environment else { return }
        emit(event: "noticeUpdated", payload: environment.notices.payload())
    }

    func emitBalanceUpdated() {
        // 余额不做本地缓存（方案 §8.1），事件只用于告诉页面「该刷新了」。
        emit(event: "balanceUpdated", payload: .object(["refresh": .bool(true)]))
    }

    private func emit(event: String, payload: JSONValue) {
        let argument = payload.canonicalJSONString
        let script = "window.Emm2Native && window.Emm2Native.__emit(\(NativeBridge.jsString(event)), \(NativeBridge.jsString(argument)));"

        lock.lock()
        let views = registered.values.compactMap { $0.value }
        lock.unlock()

        DispatchQueue.main.async {
            for webView in views {
                webView.evaluateJavaScript(script, completionHandler: nil)
            }
        }
    }

    // MARK: - 页面 → 原生

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == NativeBridge.handlerName,
              let body = message.body as? [String: Any],
              let callId = body["callId"] as? String,
              let method = body["method"] as? String else {
            return
        }

        let replyTarget = message.webView
        let payload = (body["payload"] as? [String: Any]) ?? [:]

        guard NativeBridge.allowedMethods.contains(method) else {
            reply(to: replyTarget, callId: callId, ok: false, payload: NativeBridge.errorPayload(code: "METHOD_NOT_ALLOWED", message: "方法不在白名单：\(method)"))
            return
        }

        guard NativeBridge.isTrusted(message: message) else {
            reply(to: replyTarget, callId: callId, ok: false, payload: NativeBridge.errorPayload(code: "SOURCE_REJECTED", message: "页面来源不可信"))
            return
        }

        handle(method: method, payload: payload, callId: callId, replyTarget: replyTarget)
    }

    private func handle(method: String, payload: [String: Any], callId: String, replyTarget: WKWebView?) {
        guard let environment = environment else {
            reply(to: replyTarget, callId: callId, ok: false, payload: NativeBridge.errorPayload(code: "ENV_MISSING", message: "环境未初始化"))
            return
        }

        switch method {
        case "getSession":
            reply(to: replyTarget, callId: callId, ok: true, payload: environment.sessionPayload())

        case "getDeviceStatus":
            reply(to: replyTarget, callId: callId, ok: true, payload: environment.deviceStatusPayload())

        case "getAppInfo":
            // 版本号统一由原生下发（页面不写死），来源 Info.plist 的 MARKETING_VERSION / CURRENT_PROJECT_VERSION。
            reply(to: replyTarget, callId: callId, ok: true, payload: .object([
                "appVersion": .string(AppConfig.appVersionShort),
                "appBuild": .string(AppConfig.appBuild),
                "appVersionText": .string(AppConfig.appVersionText),
                "platform": .int(Int64(AppConfig.platform)),
                "model": .string(environment.device.model),
                "osVersion": .string(environment.device.osVersion)
            ]))

        case "getNotices":
            environment.notices.refresh { payload in
                self.reply(to: replyTarget, callId: callId, ok: true, payload: payload)
            }

        case "markNoticesRead":
            // 「全部已读」回写原生：原生负责持久化已读明细并推 noticeUpdated（服务端无已读上报接口）。
            let ids = (payload["ids"] as? [Any])?.compactMap { $0 as? String } ?? []
            let markAll = payload["all"] as? Bool ?? ids.isEmpty
            let result = environment.notices.markRead(ids: markAll ? [] : ids)
            self.emit(event: "noticeUpdated", payload: result)
            reply(to: replyTarget, callId: callId, ok: true, payload: result)

        case "switchTab":
            let tab = (payload["tab"] as? String ?? "").lowercased()
            guard let page = WebPage(rawValue: tab), WebPage.tabPages.contains(page) else {
                reply(to: replyTarget, callId: callId, ok: false, payload: NativeBridge.errorPayload(code: "INVALID_ARGUMENT", message: "未知标签页：\(tab)"))
                return
            }
            DispatchQueue.main.async {
                environment.state.selectedTab = page
            }
            reply(to: replyTarget, callId: callId, ok: true, payload: .object(["tab": .string(page.rawValue)]))

        case "login":
            let loginName = (payload["loginName"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let password = payload["password"] as? String ?? ""
            let save = payload["saveCredentials"] as? Bool ?? true

            guard !loginName.isEmpty, loginName.count <= 128 else {
                reply(to: replyTarget, callId: callId, ok: false, payload: NativeBridge.errorPayload(code: "INVALID_ARGUMENT", message: "用户名不合法"))
                return
            }
            guard !password.isEmpty, password.count <= 256 else {
                reply(to: replyTarget, callId: callId, ok: false, payload: NativeBridge.errorPayload(code: "INVALID_ARGUMENT", message: "密码不合法"))
                return
            }

            environment.auth.login(loginName: loginName, password: password, saveCredentials: save) { result in
                switch result {
                case .success:
                    self.reply(to: replyTarget, callId: callId, ok: true, payload: environment.sessionPayload())
                    self.emitSessionChanged()
                case .failure(let error):
                    self.reply(to: replyTarget, callId: callId, ok: false, payload: NativeBridge.errorPayload(code: NativeBridge.code(for: error), message: NativeBridge.message(for: error)))
                }
            }

        case "startTask":
            environment.tasks.startTask { result in
                switch result {
                case .success:
                    self.reply(to: replyTarget, callId: callId, ok: true, payload: .object(["running": .bool(true)]))
                case .failure(let error):
                    self.reply(to: replyTarget, callId: callId, ok: false, payload: NativeBridge.errorPayload(code: NativeBridge.code(for: error), message: NativeBridge.message(for: error)))
                }
            }

        case "stopTask":
            let reason = payload["reason"] as? String ?? "USER_STOPPED"
            environment.tasks.stopTask(reason: reason) { ok in
                self.reply(to: replyTarget, callId: callId, ok: ok, payload: .object(["running": .bool(false)]))
            }

        case "openWithdrawal", "openSupport":
            // 页面本身即提现/客服页，原生侧只回执；真正的页面跳转由标签栏完成。
            reply(to: replyTarget, callId: callId, ok: true, payload: .object(["accepted": .bool(true)]))

        default:
            reply(to: replyTarget, callId: callId, ok: false, payload: NativeBridge.errorPayload(code: "METHOD_NOT_ALLOWED", message: "方法不在白名单"))
        }
    }

    private func reply(to webView: WKWebView?, callId: String, ok: Bool, payload: JSONValue) {
        guard let webView = webView else { return }
        let script = "window.Emm2Native && window.Emm2Native.__resolve(\(NativeBridge.jsString(callId)), \(ok ? "true" : "false"), \(NativeBridge.jsString(payload.canonicalJSONString)));"
        DispatchQueue.main.async {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
    }

    // MARK: - 校验工具

    private static func isTrusted(message: WKScriptMessage) -> Bool {
        guard message.frameInfo.isMainFrame else { return false }
        guard let url = message.webView?.url else { return false }

        if url.isFileURL {
            return true
        }

        guard let base = AppConfig.webBaseURL, let baseHost = base.host else {
            return false
        }
        return url.host == baseHost && url.scheme == base.scheme
    }

    private static func errorPayload(code: String, message: String) -> JSONValue {
        .object([
            "code": .string(code),
            "message": .string(message)
        ])
    }

    private static func code(for error: Error) -> String {
        if let authError = error as? AuthService.AuthError {
            switch authError {
            case .invalidInput:
                return "INVALID_ARGUMENT"
            case .thirdPartyFailed:
                return "THIRD_PARTY_FAILED"
            case .transport:
                return "TRANSPORT_ERROR"
            case .server(let code, _):
                return code
            case .missingDeviceSecret:
                return "SECRET_MISSING"
            }
        }

        if let taskError = error as? TaskCoordinator.TaskError {
            switch taskError {
            case .environmentNotReady:
                return "ENV_NOT_READY"
            case .notConnected:
                return "NOT_CONNECTED"
            }
        }

        return "UNKNOWN_ERROR"
    }

    private static func message(for error: Error) -> String {
        if let authError = error as? AuthService.AuthError {
            switch authError {
            case .invalidInput(let text), .thirdPartyFailed(let text), .transport(let text):
                return text
            case .server(_, let message):
                return message
            case .missingDeviceSecret:
                return "设备密钥缺失，请重新登录"
            }
        }

        if let taskError = error as? TaskCoordinator.TaskError {
            switch taskError {
            case .environmentNotReady(let text):
                return text
            case .notConnected:
                return "连接未就绪"
            }
        }

        return "\(error)"
    }

    /// 生成安全的 JS 字符串字面量（避免页面内容破坏脚本）。
    private static func jsString(_ value: String) -> String {
        var output = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"":
                output += "\\\""
            case "\\":
                output += "\\\\"
            case "\n":
                output += "\\n"
            case "\r":
                output += "\\r"
            case "\u{2028}":
                output += "\\u2028"
            case "\u{2029}":
                output += "\\u2029"
            default:
                output.unicodeScalars.append(scalar)
            }
        }
        return output + "\""
    }
}

/// 弱引用容器，避免 Bridge 持有 WKWebView 造成循环。
private final class WeakWebView {
    weak var value: WKWebView?

    init(value: WKWebView?) {
        self.value = value
    }
}
