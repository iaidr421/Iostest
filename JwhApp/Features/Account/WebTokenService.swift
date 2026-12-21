import Foundation

/// 页面短期令牌（方案 §8.1「`webToken` 签发与续期」）。
///
/// - 换取：原生用 `deviceSecret` 对 `EMM2-WEBTOKEN|{deviceId}|{ts}|{nonce}` 做 HMAC-SHA256，
///   `POST /api/v1/web-token` 拿 `webToken` + `expiresAt`（10 分钟有效，绑定 `deviceId` + 当前会话）；
/// - 续期：剩余 < 3 分钟时 `POST /api/v1/web-token/refresh` 滑动续期，成功即推 `sessionChanged`；
/// - 存储：**只在内存**（不落盘、不写 Cookie），退出登录即清空。
final class WebTokenService {
    /// 令牌剩余不足该秒数即续期（方案 §8.1 写「剩余 < 3 分钟」）。
    static let renewBeforeSeconds: TimeInterval = 180

    private let logger: ClientLogger
    private let secureStore: SecureStore
    private let session: URLSession
    private var token: String?
    private var expireAt: Date?
    private var renewTimer: DispatchSourceTimer?
    private var renewing = false
    private let queue = DispatchQueue(label: "com.jwh.emm2.web-token")

    /// 令牌变化（换取成功 / 续期成功 / 清空），主线程回调。
    var onTokenChanged: (() -> Void)?

    init(logger: ClientLogger, secureStore: SecureStore) {
        self.logger = logger
        self.secureStore = secureStore

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    /// 页面可见令牌（nil 表示未换取/已过期）。
    var currentToken: String? {
        queue.sync {
            guard let expireAt = expireAt, expireAt > Date() else { return nil }
            return token
        }
    }

    /// 注入页面的过期时间（UTC 毫秒）。
    var currentExpireAtMilliseconds: Int64? {
        queue.sync {
            guard let expireAt = expireAt else { return nil }
            return Int64(expireAt.timeIntervalSince1970 * 1000)
        }
    }

    /// 登录/建连后调用：立即换取一次，并按有效期安排续期。
    func start() {
        queue.async {
            self.stopTimerLocked()
            self.requestTokenLocked(refresh: false)
        }
    }

    /// 退出登录/断线：清空令牌并停表（页面拿到 null，只做只读展示）。
    func stop() {
        queue.async {
            self.stopTimerLocked()
            let hadToken = self.token != nil
            self.token = nil
            self.expireAt = nil
            if hadToken {
                self.notifyChanged()
            }
        }
    }

    /// 页面或原生需要令牌时调用；没有有效令牌就换取一次。
    func ensure(completion: ((String?) -> Void)? = nil) {
        if let token = currentToken {
            completion?(token)
            return
        }
        queue.async {
            self.requestTokenLocked(refresh: false, completion: completion)
        }
    }

    // MARK: - 请求

    private struct TokenResponse {
        var token: String
        var expireAt: Date
    }

    private func requestTokenLocked(refresh: Bool, completion: ((String?) -> Void)? = nil) {
        guard let base = AppConfig.webAPIBaseURL else {
            logger.debug("未配置页面接口地址（AppConfig.webBaseURL 为空），跳过 webToken", tag: "WebToken")
            completion?(nil)
            return
        }
        guard let deviceId = secureStore.deviceId, !deviceId.isEmpty,
              let secret = secureStore.deviceSecret, !secret.isEmpty else {
            logger.warn("本地缺少 deviceId/deviceSecret，无法换取 webToken", tag: "WebToken")
            completion?(nil)
            return
        }

        let path = refresh ? "/api/v1/web-token/refresh" : "/api/v1/web-token"
        guard let url = URL(string: path, relativeTo: base) else {
            logger.warn("webToken 接口地址非法：\(path)", tag: "WebToken")
            completion?(nil)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if refresh, let token = token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.httpBody = Data("{}".utf8)
        } else {
            let ts = Envelope.nowMilliseconds()
            let nonce = HelloSigner.newNonce()
            let signingString = "EMM2-WEBTOKEN|\(deviceId)|\(ts)|\(nonce)"
            let signature: String
            do {
                signature = try HelloSigner.signature(secretBase64: secret, signingString: signingString)
            } catch {
                logger.error("webToken 签名失败：deviceSecret 不是合法 Base64", tag: "WebToken")
                completion?(nil)
                return
            }
            let body = JSONValue.object([
                "deviceId": .string(deviceId),
                "ts": .int(ts),
                "nonce": .string(nonce),
                "signature": .string(signature)
            ])
            request.httpBody = body.canonicalJSONData
        }

        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            self.queue.async {
                if let error = error {
                    self.logger.warn("webToken 请求失败：\(error.localizedDescription)", tag: "WebToken")
                    completion?(nil)
                    return
                }
                guard let http = response as? HTTPURLResponse, let data = data else {
                    completion?(nil)
                    return
                }
                guard (200...299).contains(http.statusCode) else {
                    let text = String(data: data, encoding: .utf8) ?? ""
                    self.logger.warn("webToken 被拒（HTTP \(http.statusCode)）：\(text.prefix(200))", tag: "WebToken")
                    self.token = nil
                    self.expireAt = nil
                    completion?(nil)
                    return
                }
                guard let parsed = WebTokenService.parseResponse(data) else {
                    self.logger.warn("webToken 响应无法解析", tag: "WebToken")
                    completion?(nil)
                    return
                }

                self.token = parsed.token
                self.expireAt = parsed.expireAt
                self.scheduleRenewLocked()
                self.logger.info(
                    "webToken \(refresh ? "续期" : "换取")成功，有效期至 \(ISO8601DateFormatter().string(from: parsed.expireAt))",
                    tag: "WebToken"
                )
                self.notifyChanged()
                completion?(parsed.token)
            }
        }.resume()
    }

    /// 兼容 `{code,message,data:{webToken,expiresAt}}` 与直接返回 `{webToken,expiresAt}`。
    private static func parseResponse(_ data: Data) -> TokenResponse? {
        guard let root = JSONValue.parse(data) else { return nil }
        let payload = root["data"] ?? root
        guard let token = payload["webToken"]?.stringValue, !token.isEmpty else { return nil }

        let expireAt = WebTokenService.parseDate(payload["expiresAt"])
            ?? Date().addingTimeInterval(600)
        return TokenResponse(token: token, expireAt: expireAt)
    }

    private static func parseDate(_ value: JSONValue?) -> Date? {
        guard let value = value else { return nil }
        if let text = value.stringValue {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) {
                return date
            }
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: text)
        }
        if let milliseconds = value.intValue {
            // 服务端可能回毫秒或秒，按量级判断。
            return milliseconds > 1_000_000_000_000
                ? Date(timeIntervalSince1970: Double(milliseconds) / 1000)
                : Date(timeIntervalSince1970: Double(milliseconds))
        }
        return nil
    }

    // MARK: - 续期

    private func scheduleRenewLocked() {
        stopTimerLocked()
        guard let expireAt = expireAt else { return }

        let delay = Swift.max(5, expireAt.timeIntervalSinceNow - WebTokenService.renewBeforeSeconds)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            guard !self.renewing else { return }
            self.renewing = true
            self.requestTokenLocked(refresh: true) { _ in
                self.queue.async { self.renewing = false }
            }
        }
        timer.resume()
        renewTimer = timer
    }

    private func stopTimerLocked() {
        renewTimer?.cancel()
        renewTimer = nil
    }

    private func notifyChanged() {
        DispatchQueue.main.async {
            self.onTokenChanged?()
        }
    }
}
