import Foundation
import UIKit

/// 本机 WDA HTTP 封装（方案 §7.6、§8.6）。
///
/// 边界：只探测与调用 `http://127.0.0.1:8100`，**不做任何启动/拉起 WDA 的动作**
/// （WDA 由用户在自己的 PC 上签名安装并手动启动，方案 §8.6）。
final class WdaClient {
    struct Status: Equatable {
        var reachable: Bool
        var ready: Bool
        var version: String?
        var message: String?
    }

    enum WdaError: Error {
        case notReady
        case timeout
        case sessionCreateFailed(String)
        case appLaunchFailed(String)
        case invalidResponse(String)
        case http(Int, String)
    }

    private let baseURL: URL
    private let session: URLSession
    private let logger: ClientLogger
    private let lock = NSLock()
    private var cached: Status = Status(reachable: false, ready: false, version: nil, message: "未探测")
    private var currentSessionId: String?

    init(
        baseURL: URL = AppConfig.wdaBaseURL,
        timeout: TimeInterval = AppConfig.wdaRequestTimeout,
        logger: ClientLogger
    ) {
        self.baseURL = baseURL
        self.logger = logger

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    /// 最近一次探测结果（心跳上报 wdaReady 用，避免阻塞）。
    var cachedStatus: Status {
        lock.lock()
        defer { lock.unlock() }
        return cached
    }

    var isReady: Bool {
        cachedStatus.ready
    }

    // MARK: - 状态探测

    /// 轻量探测 `/status`，不建会话（方案 §8.6：建连后 / 每次心跳各探测一次）。
    func probeStatus(completion: @escaping (Status) -> Void) {
        request(path: "/status", method: "GET", body: nil) { [weak self] result in
            guard let self = self else { return }
            let status: Status
            switch result {
            case .failure(let error):
                status = Status(reachable: false, ready: false, version: nil, message: WdaClient.describe(error))
            case .success(let value):
                let ready = value["value"]?["ready"]?.boolValue ?? false
                let version = value["value"]?["build"]?["version"]?.stringValue
                status = Status(reachable: true, ready: ready, version: version, message: ready ? "就绪" : "未就绪")
            }

            self.lock.lock()
            self.cached = status
            self.lock.unlock()

            completion(status)
        }
    }

    /// 同步版本（脚本 `ctx.ui.isReady()` 与 HELLO 前的快速判断用）。
    func probeStatusSync(timeout: TimeInterval = 5) -> Status {
        let result = requestSync(path: "/status", method: "GET", body: nil, timeout: timeout)
        let status: Status
        switch result {
        case .failure(let error):
            status = Status(reachable: false, ready: false, version: nil, message: WdaClient.describe(error))
        case .success(let value):
            let ready = value["value"]?["ready"]?.boolValue ?? false
            status = Status(
                reachable: true,
                ready: ready,
                version: value["value"]?["build"]?["version"]?.stringValue,
                message: ready ? "就绪" : "未就绪"
            )
        }

        lock.lock()
        cached = status
        lock.unlock()
        return status
    }

    // MARK: - 会话

    /// 建会话：`shouldWaitForQuiescence=false` 减少等待（方案 §7.6）。
    func createSession(completion: @escaping (Result<String, WdaError>) -> Void) {
        let body = JSONValue.object([
            "capabilities": .object([
                "alwaysMatch": .object([:]),
                "firstMatch": .array([.object(["shouldWaitForQuiescence": .bool(false)])])
            ])
        ])

        request(path: "/session", method: "POST", body: body) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
                completion(.failure(.sessionCreateFailed(WdaClient.describe(error))))
            case .success(let value):
                guard let sessionId = value["value"]?["sessionId"]?.stringValue, !sessionId.isEmpty else {
                    completion(.failure(.sessionCreateFailed("返回缺少 sessionId")))
                    return
                }
                self.lock.lock()
                self.currentSessionId = sessionId
                self.lock.unlock()
                self.logger.info("WDA 会话已建立：\(sessionId)", tag: "Wda")
                completion(.success(sessionId))
            }
        }
    }

    /// 复用会话；没有则新建。
    func ensureSession(completion: @escaping (Result<String, WdaError>) -> Void) {
        lock.lock()
        let existing = currentSessionId
        lock.unlock()

        if let existing = existing {
            completion(.success(existing))
            return
        }
        createSession(completion: completion)
    }

    func deleteSession(completion: ((Bool) -> Void)? = nil) {
        lock.lock()
        let existing = currentSessionId
        currentSessionId = nil
        lock.unlock()

        guard let sessionId = existing else {
            completion?(true)
            return
        }

        request(path: "/session/\(sessionId)", method: "DELETE", body: nil) { result in
            switch result {
            case .success:
                completion?(true)
            case .failure(let error):
                self.logger.warn("删除 WDA 会话失败：\(WdaClient.describe(error))", tag: "Wda")
                completion?(false)
            }
        }
    }

    // MARK: - 目标 App 操作

    func launch(bundleId: String, completion: @escaping (Result<Void, WdaError>) -> Void) {
        withSession { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let sessionId):
                let body = JSONValue.object(["bundleId": .string(bundleId)])
                self.request(path: "/session/\(sessionId)/wda/apps/launch", method: "POST", body: body) { result in
                    switch result {
                    case .success:
                        completion(.success(()))
                    case .failure(let error):
                        completion(.failure(.appLaunchFailed(WdaClient.describe(error))))
                    }
                }
            }
        }
    }

    func activate(bundleId: String, completion: @escaping (Result<Void, WdaError>) -> Void) {
        withSession { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let sessionId):
                let body = JSONValue.object(["bundleId": .string(bundleId)])
                self.request(path: "/session/\(sessionId)/wda/apps/activate", method: "POST", body: body) { result in
                    switch result {
                    case .success:
                        completion(.success(()))
                    case .failure(let error):
                        completion(.failure(.appLaunchFailed(WdaClient.describe(error))))
                    }
                }
            }
        }
    }

    /// 控件树 XML（原生侧解析，不交给 JS，方案 §7.4.1）。
    func source(completion: @escaping (Result<String, WdaError>) -> Void) {
        withSession { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let sessionId):
                self.request(path: "/session/\(sessionId)/source", method: "GET", body: nil) { result in
                    switch result {
                    case .failure(let error):
                        completion(.failure(error))
                    case .success(let value):
                        completion(.success(value["value"]?.stringValue ?? ""))
                    }
                }
            }
        }
    }

    // MARK: - 交互

    /// 按屏幕比例坐标点击（方案 §7.4 `ctx.ui.tapAt`）。
    func tap(x: Double, y: Double, completion: @escaping (Result<Void, WdaError>) -> Void) {
        let point = WdaClient.screenPoint(x: x, y: y)
        tapScreenPoint(x: point.x, y: point.y, completion: completion)
    }

    /// 按屏幕点（非比例）点击：`ctx.ui.tap` 在控件 frame 内随机取点后走这里。
    func tapScreenPoint(x: Double, y: Double, completion: @escaping (Result<Void, WdaError>) -> Void) {
        withSession { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let sessionId):
                let body = JSONValue.object(["x": .double(x), "y": .double(y)])
                self.request(path: "/session/\(sessionId)/wda/tap", method: "POST", body: body) { result in
                    completion(result.map { _ in () })
                }
            }
        }
    }

    /// 滑动（入参是归一化坐标，方案 §7.4 `ctx.ui.swipe`；WDA 接口要的是屏幕点）。
    func swipe(
        fromX: Double,
        fromY: Double,
        toX: Double,
        toY: Double,
        durationMs: Int,
        completion: @escaping (Result<Void, WdaError>) -> Void
    ) {
        let from = WdaClient.screenPoint(x: fromX, y: fromY)
        let to = WdaClient.screenPoint(x: toX, y: toY)
        withSession { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let sessionId):
                let body = JSONValue.object([
                    "fromX": .double(from.x),
                    "fromY": .double(from.y),
                    "toX": .double(to.x),
                    "toY": .double(to.y),
                    "duration": .double(Double(durationMs) / 1000.0)
                ])
                self.request(path: "/session/\(sessionId)/wda/dragfromtoforduration", method: "POST", body: body) { result in
                    completion(result.map { _ in () })
                }
            }
        }
    }

    /// 向当前焦点输入文本（方案 §7.6：需先聚焦输入框）。
    func typeText(_ text: String, completion: @escaping (Result<Void, WdaError>) -> Void) {
        withSession { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let sessionId):
                let body = JSONValue.object(["value": .array(text.map { .string(String($0)) })])
                self.request(path: "/session/\(sessionId)/wda/keys", method: "POST", body: body) { result in
                    completion(result.map { _ in () })
                }
            }
        }
    }

    func pressHome(completion: @escaping (Result<Void, WdaError>) -> Void) {
        request(path: "/wda/homescreen", method: "POST", body: nil) { result in
            completion(result.map { _ in () })
        }
    }

    /// 截图，返回 JPEG/PNG 原始字节（WDA 返回 base64）。
    func screenshot(completion: @escaping (Result<Data, WdaError>) -> Void) {
        request(path: "/screenshot", method: "GET", body: nil) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let value):
                guard let base64 = value["value"]?.stringValue,
                      let data = Data(base64Encoded: base64) else {
                    completion(.failure(.invalidResponse("截图缺少 base64 值")))
                    return
                }
                completion(.success(data))
            }
        }
    }

    /// 读剪贴板（取作品链接，方案 §7.6 / `ctx.ui.getClipboard`）。
    func clipboard(completion: @escaping (Result<String, WdaError>) -> Void) {
        request(path: "/wda/getPasteboard", method: "GET", body: nil) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let value):
                completion(.success(value["value"]?.stringValue ?? ""))
            }
        }
    }

    // MARK: - 元素查询与操作（方案 §7.6：优先用 WDA 元素接口，失败再由原生解析 /source）

    /// 查元素 id；`using` 取 WDA 支持的值：`accessibility id` / `name` / `predicate string` / `class chain` / `xpath`。
    func findElementSync(using: String, value: String, timeout: TimeInterval = 10) -> Result<String, WdaError> {
        guard let sessionId = ensureSessionSync() else {
            return .failure(.sessionCreateFailed("无可用会话"))
        }
        let body = JSONValue.object([
            "using": .string(using),
            "value": .string(value)
        ])
        let result = requestSync(path: "/session/\(sessionId)/element", method: "POST", body: body, timeout: timeout)
        switch result {
        case .failure(let error):
            return .failure(error)
        case .success(let payload):
            let element = payload["value"]?["ELEMENT"]?.stringValue
                ?? payload["value"]?["element-6066-11e4-a52e-4f735466cecf"]?.stringValue
            guard let elementId = element, !elementId.isEmpty else {
                return .failure(.invalidResponse("未找到元素"))
            }
            return .success(elementId)
        }
    }

    /// 元素矩形（屏幕点）。
    func elementRectSync(elementId: String, timeout: TimeInterval = 10) -> Result<CGRect, WdaError> {
        guard let sessionId = ensureSessionSync() else {
            return .failure(.sessionCreateFailed("无可用会话"))
        }
        let result = requestSync(
            path: "/session/\(sessionId)/element/\(elementId)/rect",
            method: "GET",
            body: nil,
            timeout: timeout
        )
        switch result {
        case .failure(let error):
            return .failure(error)
        case .success(let payload):
            guard let value = payload["value"] else {
                return .failure(.invalidResponse("rect 响应缺少 value"))
            }
            let x = value["x"]?.doubleValue ?? 0
            let y = value["y"]?.doubleValue ?? 0
            let width = value["width"]?.doubleValue ?? 0
            let height = value["height"]?.doubleValue ?? 0
            return .success(CGRect(x: x, y: y, width: width, height: height))
        }
    }

    func clickElementSync(elementId: String, timeout: TimeInterval = 10) -> Result<Void, WdaError> {
        guard let sessionId = ensureSessionSync() else {
            return .failure(.sessionCreateFailed("无可用会话"))
        }
        return requestSync(
            path: "/session/\(sessionId)/element/\(elementId)/click",
            method: "POST",
            body: .object([:]),
            timeout: timeout
        ).map { _ in () }
    }

    /// 元素是否仍存在且可见；端点不可用返回 nil（无法判定）。
    func elementDisplayedSync(elementId: String, timeout: TimeInterval = 10) -> Bool? {
        guard let sessionId = ensureSessionSync() else { return nil }
        let result = requestSync(
            path: "/session/\(sessionId)/element/\(elementId)/displayed",
            method: "GET",
            body: nil,
            timeout: timeout
        )
        guard case .success(let payload) = result else { return nil }
        return payload["value"]?.boolValue
    }

    /// 读元素属性（如 `label` / `name` / `value`）。
    func elementAttributeSync(elementId: String, name: String, timeout: TimeInterval = 10) -> String? {
        guard let sessionId = ensureSessionSync() else { return nil }
        let result = requestSync(
            path: "/session/\(sessionId)/element/\(elementId)/attribute/\(name)",
            method: "GET",
            body: nil,
            timeout: timeout
        )
        guard case .success(let payload) = result else { return nil }
        return payload["value"]?.stringValue
    }

    /// 归一化坐标（0–1）→ 屏幕点。
    static func screenPoint(x: Double, y: Double) -> (x: Double, y: Double) {
        let bounds: CGRect
        if Thread.isMainThread {
            bounds = UIScreen.main.bounds
        } else {
            bounds = DispatchQueue.main.sync { UIScreen.main.bounds }
        }
        let clampedX = Swift.min(Swift.max(x, 0), 1)
        let clampedY = Swift.min(Swift.max(y, 0), 1)
        return (Double(bounds.width) * clampedX, Double(bounds.height) * clampedY)
    }

    // MARK: - 失败码映射（方案 §7.7）

    static func failureCode(for error: WdaError) -> String {
        switch error {
        case .notReady:
            return "WDA_NOT_READY"
        case .timeout:
            return "WDA_TIMEOUT"
        case .sessionCreateFailed:
            return "SESSION_CREATE_FAILED"
        case .appLaunchFailed:
            return "APP_LAUNCH_FAILED"
        case .invalidResponse, .http:
            return "WDA_TIMEOUT"
        }
    }

    static func describe(_ error: WdaError) -> String {
        switch error {
        case .notReady:
            return "WDA 未就绪"
        case .timeout:
            return "WDA 请求超时"
        case .sessionCreateFailed(let reason):
            return "建会话失败：\(reason)"
        case .appLaunchFailed(let reason):
            return "启动 App 失败：\(reason)"
        case .invalidResponse(let reason):
            return "响应无法解析：\(reason)"
        case .http(let status, let reason):
            return "HTTP \(status)：\(reason)"
        }
    }

    // MARK: - 底层请求

    func withSession(completion: @escaping (Result<String, WdaError>) -> Void) {
        ensureSession(completion: completion)
    }

    private func request(
        path: String,
        method: String,
        body: JSONValue?,
        completion: @escaping (Result<JSONValue, WdaError>) -> Void
    ) {
        guard let url = URL(string: path, relativeTo: baseURL) else {
            completion(.failure(.invalidResponse("路径非法：\(path)")))
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body = body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body.canonicalJSONData
        }

        session.dataTask(with: request) { data, response, error in
            if let error = error as NSError? {
                if error.code == NSURLErrorTimedOut {
                    completion(.failure(.timeout))
                } else {
                    completion(.failure(.notReady))
                }
                return
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                completion(.failure(.invalidResponse("非 HTTP 响应")))
                return
            }

            let payload = data ?? Data()
            guard (200...299).contains(httpResponse.statusCode) else {
                let text = String(data: payload, encoding: .utf8) ?? ""
                completion(.failure(.http(httpResponse.statusCode, text)))
                return
            }

            guard let value = JSONValue.parse(payload) else {
                completion(.failure(.invalidResponse("JSON 解析失败")))
                return
            }
            completion(.success(value))
        }.resume()
    }

    /// 同步请求：仅供脚本线程调用（脚本 API 是同步阻塞风格，方案 §7.4）。
    func requestSync(path: String, method: String = "GET", body: JSONValue? = nil, timeout: TimeInterval = 30) -> Result<JSONValue, WdaError> {
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<JSONValue, WdaError> = .failure(.timeout)

        request(path: path, method: method, body: body) { result in
            outcome = result
            semaphore.signal()
        }

        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            return .failure(.timeout)
        }
        return outcome
    }

    /// 同步取控件树。
    func sourceSync(timeout: TimeInterval = 30) -> Result<String, WdaError> {
        guard let sessionId = ensureSessionSync() else {
            return .failure(.sessionCreateFailed("无可用会话"))
        }
        let result = requestSync(path: "/session/\(sessionId)/source", body: nil, timeout: timeout)
        switch result {
        case .failure(let error):
            return .failure(error)
        case .success(let value):
            return .success(value["value"]?.stringValue ?? "")
        }
    }

    /// 同步建/复用会话。
    func ensureSessionSync(timeout: TimeInterval = 30) -> String? {
        lock.lock()
        let existing = currentSessionId
        lock.unlock()
        if let existing = existing {
            return existing
        }

        let body = JSONValue.object([
            "capabilities": .object([
                "alwaysMatch": .object([:]),
                "firstMatch": .array([.object(["shouldWaitForQuiescence": .bool(false)])])
            ])
        ])
        let result = requestSync(path: "/session", method: "POST", body: body, timeout: timeout)
        guard case .success(let value) = result,
              let sessionId = value["value"]?["sessionId"]?.stringValue else {
            return nil
        }

        lock.lock()
        currentSessionId = sessionId
        lock.unlock()
        return sessionId
    }
}
