import Foundation

/// 第三方账号校验结果（方案 §5.4.1：App 直连第三方，平台不接触密码）。
struct ThirdPartyAuthResult {
    var externalSubAccountId: String
    var displayName: String
    var ticket: String?
    var mobile: String?
    var email: String?
}

/// 第三方校验入口。真实实现由客户侧的第三方登录接口提供，当前只给占位实现。
protocol ThirdPartyAuthProviding {
    func authenticate(
        loginName: String,
        password: String,
        completion: @escaping (Result<ThirdPartyAuthResult, AuthService.AuthError>) -> Void
    )
}

/// 占位实现：不发任何网络请求，按登录名派生稳定的 externalSubAccountId。
///
/// TODO：接入真实第三方校验接口后替换（方案 §5.4.1 第 2 步、§5.4.3）。
/// 注意：**不要**在客户端保存密码明文以外的凭证；密码只在本次登录使用，
/// 勾选「保存用户名密码」时才写入 Keychain。
final class StubThirdPartyAuthProvider: ThirdPartyAuthProviding {
    func authenticate(
        loginName: String,
        password: String,
        completion: @escaping (Result<ThirdPartyAuthResult, AuthService.AuthError>) -> Void
    ) {
        guard !loginName.isEmpty, !password.isEmpty else {
            completion(.failure(.invalidInput("请输入用户名与密码")))
            return
        }

        let derived = "stub-" + String(SHA256.hexDigest(loginName).prefix(16))
        let result = ThirdPartyAuthResult(
            externalSubAccountId: derived,
            displayName: loginName,
            ticket: nil,
            mobile: loginName.contains("@") ? nil : loginName,
            email: loginName.contains("@") ? loginName : nil
        )
        completion(.success(result))
    }
}

/// 登录与设备注册绑定（方案 §5.4.1）。
///
/// 关键流程：`DEVICE_LOGIN` 与 `HELLO` 是**两条独立连接** —— 登录连接回完 `DEVICE_LOGIN_OK`
/// 立即关闭，随后由 `SocketClient` 新建连接发 `HELLO`（`seq` 从 1 重新开始）。
final class AuthService {
    enum AuthError: Error {
        case invalidInput(String)
        case thirdPartyFailed(String)
        case transport(String)
        case server(code: String, message: String)
        case missingDeviceSecret
    }

    private let logger: ClientLogger
    private let secureStore: SecureStore
    private let device: DeviceSnapshot
    private let socket: SocketClient
    private let wda: WdaClient
    private let provider: ThirdPartyAuthProviding
    private let loginEndpoint: URL
    /// 保持登录连接的持有，避免请求返回前被释放。
    private var loginSocket: DeviceLoginSocket?

    /// 登录结果回调（主线程）。
    var onLoginStateChanged: ((Bool) -> Void)?

    init(
        logger: ClientLogger,
        secureStore: SecureStore,
        device: DeviceSnapshot,
        socket: SocketClient,
        wda: WdaClient,
        provider: ThirdPartyAuthProviding = StubThirdPartyAuthProvider(),
        loginEndpoint: URL = AppConfig.gatewayURL
    ) {
        self.logger = logger
        self.secureStore = secureStore
        self.device = device
        self.socket = socket
        self.wda = wda
        self.provider = provider
        self.loginEndpoint = loginEndpoint
    }

    /// 本地是否已有设备身份（决定启动时进登录页还是直接 HELLO）。
    var hasDeviceIdentity: Bool {
        guard let secret = secureStore.deviceSecret, let deviceId = secureStore.deviceId else { return false }
        return !secret.isEmpty && !deviceId.isEmpty
    }

    func login(
        loginName: String,
        password: String,
        saveCredentials: Bool,
        completion: @escaping (Result<Void, AuthError>) -> Void
    ) {
        provider.authenticate(loginName: loginName, password: password) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let thirdParty):
                self.sendDeviceLogin(loginName: loginName, thirdParty: thirdParty) { outcome in
                    switch outcome {
                    case .failure(let error):
                        completion(.failure(error))
                    case .success:
                        if saveCredentials {
                            self.secureStore.saveCredentials(loginName: loginName, password: password)
                        } else {
                            self.secureStore.clearSavedCredentials()
                        }
                        self.secureStore.saveCredentialsEnabled = saveCredentials
                        self.socket.connect()
                        completion(.success(()))
                    }
                }
            }
        }
    }

    /// 退出登录：清空本地设备凭证与页面数据（方案 §8.11）。
    func logout() {
        socket.disconnect()
        secureStore.clearAll()
        secureStore.clearSavedCredentials()
        logger.info("已退出登录，本地凭证已清空", tag: "Auth")
        DispatchQueue.main.async {
            self.onLoginStateChanged?(false)
        }
    }

    private func sendDeviceLogin(
        loginName: String,
        thirdParty: ThirdPartyAuthResult,
        completion: @escaping (Result<Void, AuthError>) -> Void
    ) {
        var body: [String: JSONValue] = [
            "loginName": .string(loginName),
            "externalSubAccountId": .string(thirdParty.externalSubAccountId),
            "installationId": .string(secureStore.installationId),
            "platform": .int(Int64(AppConfig.platform)),
            "deviceName": .string(device.deviceName),
            "model": .string(device.model),
            "osVersion": .string(device.osVersion),
            "appVersion": .string(AppConfig.appVersion),
            "screen": device.screenJSON,
            "protocolVersion": .int(Int64(AppConfig.protocolVersion))
        ]
        if let mobile = thirdParty.mobile { body["mobile"] = .string(mobile) }
        if let email = thirdParty.email { body["email"] = .string(email) }
        if let ticket = thirdParty.ticket { body["thirdPartyTicket"] = .string(ticket) }
        if let previousDeviceNo = secureStore.previousDeviceNo { body["previousDeviceNo"] = .string(previousDeviceNo) }
        if let wdaVersion = wda.cachedStatus.version { body["wdaVersion"] = .string(wdaVersion) }

        let envelope = Envelope(type: "DEVICE_LOGIN", seq: 1, body: .object(body))
        logger.info("发送 DEVICE_LOGIN（installationId=\(secureStore.installationId)）", tag: "Auth")

        let socket = DeviceLoginSocket(endpoint: loginEndpoint, logger: logger)
        loginSocket = socket
        socket.send(envelope.encodedString) { [weak self] response in
            guard let self = self else { return }
            self.loginSocket = nil
            guard let response = response else {
                completion(.failure(.transport("登录连接失败或超时")))
                return
            }

            if response.type == "ERROR" {
                let code = response.body["code"]?.stringValue ?? "UNKNOWN"
                let message = response.body["message"]?.stringValue ?? ""
                self.logger.error("DEVICE_LOGIN 失败 \(code)：\(message)", tag: "Auth")
                completion(.failure(.server(code: code, message: message)))
                return
            }

            guard response.type == "DEVICE_LOGIN_OK" else {
                completion(.failure(.transport("未预期的响应：\(response.type)")))
                return
            }

            self.applyLoginResponse(response.body)
            completion(.success(()))
        }
    }

    private func applyLoginResponse(_ body: JSONValue) {
        if let value = body["deviceId"]?.stringValue { secureStore.deviceId = value }
        if let value = body["deviceNo"]?.stringValue { secureStore.deviceNo = value }
        if let value = body["sessionToken"]?.stringValue { secureStore.sessionToken = value }
        if let value = body["userId"]?.stringValue { secureStore.userId = value }
        if let value = body["userName"]?.stringValue { secureStore.userName = value }
        if let value = body["userCode"]?.stringValue { secureStore.userNo = value }

        if let secret = body["deviceSecret"]?.stringValue, !secret.isEmpty {
            secureStore.deviceSecret = secret
            logger.registerSecret(secret)
        } else if secureStore.deviceSecret == nil {
            logger.error("DEVICE_LOGIN_OK 未下发 deviceSecret，且本地无密钥", tag: "Auth")
        }

        let isNewDevice = body["isNewDevice"]?.boolValue ?? false
        logger.info(
            "DEVICE_LOGIN_OK：deviceNo=\(secureStore.deviceNo ?? "-")，新建=\(isNewDevice)",
            tag: "Auth"
        )

        DispatchQueue.main.async {
            self.onLoginStateChanged?(true)
        }
    }
}

/// 一次性登录连接：发一帧、收一帧、关闭（方案 §5.4.1「连接关系」）。
private final class DeviceLoginSocket {
    private let endpoint: URL
    private let logger: ClientLogger
    private let session: URLSession
    private let lock = NSLock()
    private var finished = false
    private var task: URLSessionWebSocketTask?

    init(endpoint: URL, logger: ClientLogger, timeout: TimeInterval = 20) {
        self.endpoint = endpoint
        self.logger = logger

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    func send(_ text: String, completion: @escaping (Envelope?) -> Void) {
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 15

        let socketTask = session.webSocketTask(with: request)
        task = socketTask
        socketTask.resume()

        socketTask.send(.string(text)) { [weak self] error in
            guard let self = self else { return }
            if let error = error {
                self.logger.warn("登录帧发送失败：\(error.localizedDescription)", tag: "Auth")
                self.finish(nil, completion: completion)
                return
            }

            socketTask.receive { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .failure(let error):
                    self.logger.warn("登录帧接收失败：\(error.localizedDescription)", tag: "Auth")
                    self.finish(nil, completion: completion)
                case .success(let message):
                    switch message {
                    case .string(let text):
                        self.finish(try? Envelope.decode(text), completion: completion)
                    case .data:
                        self.finish(nil, completion: completion)
                    @unknown default:
                        self.finish(nil, completion: completion)
                    }
                }
            }
        }

        DispatchQueue.global().asyncAfter(deadline: .now() + 20) { [weak self] in
            self?.finish(nil, completion: completion)
        }
    }

    private func finish(_ envelope: Envelope?, completion: @escaping (Envelope?) -> Void) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()

        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session.invalidateAndCancel()
        DispatchQueue.main.async {
            completion(envelope)
        }
    }
}
