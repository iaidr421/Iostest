import Foundation

/// 设备长连接：WebSocket 建连、HELLO 鉴权、心跳、seq 维护与断线重连
/// （方案 §5.1 传输、§5.2 帧格式、§5.4.2 建连鉴权、§5.5 心跳、§5.6 重连）。
///
/// 线程模型：除 `connect` / `send` 等入口外，所有状态只在私有串行队列 `queue` 上读写；
/// 对外回调统一切到主线程，供 SwiftUI 使用。
final class SocketClient {
    enum State: Equatable {
        case idle
        case connecting
        case authenticating
        case online
        case backoff
        case unauthorized
        case stopped

        var displayName: String {
            switch self {
            case .idle: return "未连接"
            case .connecting: return "连接中"
            case .authenticating: return "鉴权中"
            case .online: return "在线"
            case .backoff: return "等待重连"
            case .unauthorized: return "未授权"
            case .stopped: return "已停止"
            }
        }
    }

    /// 心跳上报的运行态（方案 §5.5：body 只含 state/taskId/attemptId/wdaReady）。
    struct TaskSnapshot {
        var state: String = "idle"
        var taskId: Int64?
        var attemptId: Int64?
    }

    // MARK: - 依赖

    private let url: URL
    private let logger: ClientLogger
    private let secureStore: SecureStore
    private let device: DeviceSnapshot
    private let wda: WdaClient
    private let session: URLSession

    // MARK: - 回调（主线程）

    var onStateChanged: ((State) -> Void)?
    var onHelloOk: ((Envelope) -> Void)?
    var onHeartbeatAck: ((Envelope) -> Void)?
    var onEvent: ((Envelope) -> Void)?
    /// 二进制帧（方案 §5.2.2）：截图/控件树/日志/脚本包/素材的分片负载。
    var onBinaryFrame: ((BinaryFrame) -> Void)?
    /// 需要用户重新登录/停止接单的场景：DEVICE_REVOKED、SESSION_TAKEOVER、鉴权连续失败。
    var onFatal: ((String) -> Void)?

    /// 心跳用的运行态快照来源。
    var taskSnapshotProvider: () -> TaskSnapshot = { TaskSnapshot() }

    /// `HELLO.scripts` 上报的已装脚本清单来源（方案 §5.3：HELLO 上报已装版本）。
    var installedScriptsProvider: () -> JSONValue = { .array([]) }

    // MARK: - 私有状态（仅 queue 上访问）

    private let queue = DispatchQueue(label: "com.jwh.emm2.socket")
    private var websocketTask: URLSessionWebSocketTask?
    private var currentState: State = .idle
    private var outboundSeq: Int64 = 0
    private var inboundWindow = SequenceWindow()
    private var reconnectPolicy = ReconnectPolicy()
    private var heartbeatTimer: DispatchSourceTimer?
    private var heartbeatIntervalMs: Int = AppConfig.defaultHeartbeatMs
    private var lastHeartbeatAckAt: Date?
    private var connectedAt: Date?
    private var clockOffsetMs: Int64 = 0
    private var clockSkewRetried = false
    private var pending: [String: (Envelope?) -> Void] = [:]

    var state: State {
        queue.sync { currentState }
    }

    init(
        url: URL = AppConfig.gatewayURL,
        logger: ClientLogger,
        secureStore: SecureStore,
        device: DeviceSnapshot,
        wda: WdaClient
    ) {
        self.url = url
        self.logger = logger
        self.secureStore = secureStore
        self.device = device
        self.wda = wda

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    // MARK: - 连接生命周期

    /// 建连并发送 HELLO。已有连接会先关闭。
    func connect() {
        queue.async {
            // 允许从 unauthorized（吊销/顶号/鉴权连败）状态重新发起，登录成功后调用。
            self.currentState = .idle
            self.reconnectPolicy.reset()
            self.startLocked()
        }
    }

    /// 主动断开（用户停止任务 / 退出登录）。
    func disconnect() {
        queue.async {
            self.shutdownLocked(newState: .stopped)
        }
    }

    private func startLocked() {
        guard currentState != .unauthorized else { return }

        shutdownTransportLocked()
        outboundSeq = 0
        inboundWindow = SequenceWindow()
        clockSkewRetried = false
        heartbeatIntervalMs = AppConfig.defaultHeartbeatMs
        lastHeartbeatAckAt = nil

        setState(.connecting)
        logger.info("开始连接 \(url.absoluteString)", tag: "Socket")

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let task = session.webSocketTask(with: request)
        websocketTask = task
        task.resume()

        setState(.authenticating)
        receiveLoopLocked(on: task)
        sendHelloLocked()
    }

    private func shutdownTransportLocked() {
        stopHeartbeatLocked()

        let waiting = pending
        pending.removeAll()
        for (_, completion) in waiting {
            DispatchQueue.main.async { completion(nil) }
        }

        websocketTask?.cancel(with: .goingAway, reason: nil)
        websocketTask = nil
        connectedAt = nil
    }

    private func shutdownLocked(newState: State) {
        shutdownTransportLocked()
        setState(newState)
    }

    private func setState(_ newState: State) {
        currentState = newState
        let handler = onStateChanged
        DispatchQueue.main.async {
            handler?(newState)
        }
    }

    // MARK: - HELLO

    private func sendHelloLocked() {
        guard let deviceId = secureStore.deviceId, !deviceId.isEmpty,
              let secret = secureStore.deviceSecret, !secret.isEmpty else {
            logger.warn("本地缺少设备密钥，无法 HELLO", tag: "Socket")
            shutdownLocked(newState: .unauthorized)
            notifyFatalLocked("DEVICE_NOT_REGISTERED")
            return
        }

        let installationId = secureStore.installationId
        let seq = nextSeqLocked()
        let ts = Envelope.nowMilliseconds() + clockOffsetMs
        let nonce = HelloSigner.newNonce()

        var body: [String: JSONValue] = [
            "deviceId": .string(deviceId),
            "installationId": .string(installationId),
            "protocolVersion": .int(Int64(AppConfig.protocolVersion)),
            "appVersion": .string(AppConfig.appVersion),
            "platform": .int(Int64(AppConfig.platform)),
            "model": .string(device.model),
            "osVersion": .string(device.osVersion),
            "wdaReady": .bool(wda.isReady),
            "screen": device.screenJSON,
            "scripts": installedScriptsProvider()
        ]

        let snapshot = taskSnapshotProvider()
        if snapshot.state == "busy" {
            var running: [String: JSONValue] = ["state": .string(snapshot.state)]
            if let taskId = snapshot.taskId { running["taskId"] = .int(taskId) }
            if let attemptId = snapshot.attemptId { running["attemptId"] = .int(attemptId) }
            body["runningTask"] = .object(running)
        }

        do {
            let signed = try HelloSigner.signHelloBody(
                body: .object(body),
                deviceId: deviceId,
                installationId: installationId,
                protocolVersion: AppConfig.protocolVersion,
                ts: ts,
                seq: seq,
                nonce: nonce,
                secretBase64: secret
            )
            let envelope = Envelope(type: "HELLO", seq: seq, body: signed, ts: ts)
            logger.info("发送 HELLO（seq=\(seq)，wdaReady=\(wda.isReady)）", tag: "Socket")
            sendLocked(envelope)
        } catch {
            logger.error("HELLO 签名失败：\(error)", tag: "Socket")
            handleDisconnectLocked(reason: "HELLO 签名失败", isAuthFailure: true)
        }
    }

    private func handleHelloOkLocked(_ envelope: Envelope) {
        let body = envelope.body
        if let token = body["sessionToken"]?.stringValue {
            secureStore.sessionToken = token
        }
        if let expireAt = body["sessionTokenExpireAt"]?.intValue {
            secureStore.sessionExpireAt = expireAt
        }
        if let serverTime = body["serverTime"]?.intValue {
            clockOffsetMs = serverTime - Envelope.nowMilliseconds()
        }
        if let heartbeatMs = body["heartbeatMs"]?.intValue, heartbeatMs > 0 {
            heartbeatIntervalMs = Int(heartbeatMs)
        }

        connectedAt = Date()
        lastHeartbeatAckAt = Date()
        clockSkewRetried = false
        setState(.online)
        startHeartbeatLocked()

        logger.info("HELLO_OK：sessionToken 已更新，心跳 \(heartbeatIntervalMs)ms", tag: "Socket")

        let handler = onHelloOk
        DispatchQueue.main.async {
            handler?(envelope)
        }
    }

    // MARK: - 心跳

    private func startHeartbeatLocked() {
        stopHeartbeatLocked()

        let interval = DispatchTimeInterval.milliseconds(heartbeatIntervalMs)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.heartbeatTickLocked()
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func stopHeartbeatLocked() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    private func heartbeatTickLocked() {
        guard currentState == .online else { return }

        // 连续 30 秒没有 HEARTBEAT_ACK 视为断线（服务端 30 秒判离线，方案 §5.5）。
        if let lastAck = lastHeartbeatAckAt,
           Date().timeIntervalSince(lastAck) > TimeInterval(ProtocolConstants.heartbeatTimeoutSeconds) {
            logger.warn("心跳超时，主动重连", tag: "Socket")
            handleDisconnectLocked(reason: "心跳超时", isAuthFailure: false)
            return
        }

        let snapshot = taskSnapshotProvider()
        var body: [String: JSONValue] = [
            "state": .string(snapshot.state),
            "wdaReady": .bool(wda.isReady)
        ]
        if let taskId = snapshot.taskId { body["taskId"] = .int(taskId) }
        if let attemptId = snapshot.attemptId { body["attemptId"] = .int(attemptId) }

        let envelope = makeEnvelopeLocked(type: "HEARTBEAT", body: .object(body))
        sendLocked(envelope)
    }

    // MARK: - 发送

    /// 发送一条指令（不等待应答）。
    func send(_ type: String, body: JSONValue = .object([:]), completion: ((Bool) -> Void)? = nil) {
        queue.async {
            guard self.currentState == .online || self.currentState == .authenticating else {
                self.logger.warn("连接未就绪，丢弃 \(type)", tag: "Socket")
                if let completion = completion {
                    DispatchQueue.main.async { completion(false) }
                }
                return
            }
            let envelope = self.makeEnvelopeLocked(type: type, body: body)
            self.sendLocked(envelope)
            if let completion = completion {
                DispatchQueue.main.async { completion(true) }
            }
        }
    }

    /// 发送并等待同 `ref` 的应答；超时或断线回 nil。
    func request(_ type: String, body: JSONValue, timeout: TimeInterval = 15, completion: @escaping (Envelope?) -> Void) {
        queue.async {
            guard self.currentState == .online else {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            let envelope = self.makeEnvelopeLocked(type: type, body: body)
            self.pending[envelope.id] = completion
            self.sendLocked(envelope)

            self.queue.asyncAfter(deadline: .now() + timeout) {
                if let pending = self.pending.removeValue(forKey: envelope.id) {
                    DispatchQueue.main.async { pending(nil) }
                }
            }
        }
    }

    /// 发送一帧二进制负载（方案 §5.2.2）。二进制帧没有信封 seq，只有 32 字节头。
    func sendBinary(_ frame: Data, completion: ((Bool) -> Void)? = nil) {
        queue.async { [self] in
            guard self.currentState == .online, let task = self.websocketTask else {
                self.logger.warn("连接未就绪，丢弃二进制帧 \(frame.count) 字节", tag: "Socket")
                if let completion = completion {
                    DispatchQueue.main.async { completion(false) }
                }
                return
            }
            guard frame.count >= BinaryFrame.headerLength, frame.count <= BinaryFrame.maxChunkSize + BinaryFrame.headerLength else {
                self.logger.error("二进制帧长度非法：\(frame.count) 字节", tag: "Socket")
                if let completion = completion {
                    DispatchQueue.main.async { completion(false) }
                }
                return
            }

            task.send(.data(frame)) { [weak self] error in
                guard let self = self else { return }
                self.queue.async {
                    if let error = error {
                        self.logger.warn("二进制帧发送失败：\(error.localizedDescription)", tag: "Socket")
                        if let completion = completion {
                            DispatchQueue.main.async { completion(false) }
                        }
                        self.handleDisconnectLocked(reason: "二进制发送失败", isAuthFailure: false)
                        return
                    }
                    if let completion = completion {
                        DispatchQueue.main.async { completion(true) }
                    }
                }
            }
        }
    }

    private func handleBinaryLocked(_ data: Data) {
        do {
            let frame = try BinaryFrame.decode(data)
            let handler = onBinaryFrame
            DispatchQueue.main.async { handler?(frame) }
        } catch {
            logger.warn("二进制帧解析失败：\(error)", tag: "Socket")
        }
    }

    private func makeEnvelopeLocked(type: String, body: JSONValue) -> Envelope {
        Envelope(
            type: type,
            seq: nextSeqLocked(),
            body: body,
            ts: Envelope.nowMilliseconds() + clockOffsetMs
        )
    }

    private func nextSeqLocked() -> Int64 {
        outboundSeq += 1
        return outboundSeq
    }

    private func sendLocked(_ envelope: Envelope) {
        guard let task = websocketTask else { return }

        let text = envelope.encodedString
        guard let data = text.data(using: .utf8), data.count <= AppConfig.maxTextFrameBytes else {
            logger.error("文本帧超过 64 KB，拒绝发送：\(envelope.type)", tag: "Socket")
            return
        }

        task.send(.string(text)) { [weak self] error in
            guard let self = self, let error = error else { return }
            self.queue.async {
                self.logger.warn("发送失败：\(envelope.type) \(error.localizedDescription)", tag: "Socket")
                self.handleDisconnectLocked(reason: "发送失败", isAuthFailure: false)
            }
        }
    }

    private func sendErrorLocked(ref: String?, code: String, message: String) {
        let body = JSONValue.object([
            "code": .string(code),
            "message": .string(message)
        ])
        var envelope = makeEnvelopeLocked(type: "ERROR", body: body)
        envelope.ref = ref
        sendLocked(envelope)
    }

    // MARK: - 接收

    private func receiveLoopLocked(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            self.queue.async {
                guard self.websocketTask === task else { return }

                switch result {
                case .failure(let error):
                    self.logger.warn("接收失败：\(error.localizedDescription)", tag: "Socket")
                    self.handleDisconnectLocked(reason: "接收失败", isAuthFailure: false)
                case .success(let message):
                    switch message {
                    case .string(let text):
                        self.handleTextLocked(text)
                    case .data(let data):
                        self.handleBinaryLocked(data)
                    @unknown default:
                        break
                    }
                    self.receiveLoopLocked(on: task)
                }
            }
        }
    }

    private func handleTextLocked(_ text: String) {
        let envelope: Envelope
        do {
            envelope = try Envelope.decode(text)
        } catch {
            logger.warn("帧解析失败：\(error)", tag: "Socket")
            return
        }

        let sequenceResult = inboundWindow.accept(envelope.seq)
        guard sequenceResult == .accepted else {
            logger.warn("seq 校验不通过：seq=\(envelope.seq) 结论=\(sequenceResult)", tag: "Socket")
            sendErrorLocked(ref: envelope.id, code: "SEQ_OUT_OF_ORDER", message: "seq 不在期望窗口内")
            return
        }

        if let ref = envelope.ref, let completion = pending.removeValue(forKey: ref) {
            DispatchQueue.main.async { completion(envelope) }
        }

        switch envelope.type {
        case "HELLO_OK":
            handleHelloOkLocked(envelope)
        case "HEARTBEAT_ACK":
            lastHeartbeatAckAt = Date()
            if let serverTime = envelope.body["serverTime"]?.intValue {
                clockOffsetMs = serverTime - Envelope.nowMilliseconds()
            }
            let handler = onHeartbeatAck
            DispatchQueue.main.async { handler?(envelope) }
        case "ERROR":
            handleErrorLocked(envelope)
        case "SESSION_TAKEOVER":
            logger.warn("会话被接管，停止接单", tag: "Socket")
            shutdownLocked(newState: .unauthorized)
            notifyFatalLocked("SESSION_TAKEOVER")
        case "DEVICE_REVOKE":
            logger.warn("收到 DEVICE_REVOKE，清理本地凭证", tag: "Socket")
            secureStore.clearDeviceSession()
            shutdownLocked(newState: .unauthorized)
            notifyFatalLocked("DEVICE_REVOKED")
        case "KEY_ROTATE":
            handleKeyRotateLocked(envelope)
        default:
            deliverOrRejectLocked(envelope)
        }
    }

    private func handleErrorLocked(_ envelope: Envelope) {
        let code = envelope.body["code"]?.stringValue ?? ""
        let message = envelope.body["message"]?.stringValue ?? ""

        switch code {
        case "CLOCK_SKEW":
            // 方案 §5.4.2 第 3 步：用 serverTime 校正后重试一次。
            if let serverTime = envelope.body["serverTime"]?.intValue {
                clockOffsetMs = serverTime - Envelope.nowMilliseconds()
            }
            logger.warn("时钟超窗，已校正偏差 \(clockOffsetMs)ms", tag: "Socket")
            if !clockSkewRetried {
                clockSkewRetried = true
                sendHelloLocked()
            } else {
                handleDisconnectLocked(reason: "连续时钟超窗", isAuthFailure: true)
            }
        case "AUTH_FAILED":
            logger.error("HELLO 鉴权失败：\(message)", tag: "Socket")
            handleDisconnectLocked(reason: "鉴权失败", isAuthFailure: true)
        case "SESSION_EXPIRED", "AUTH_REQUIRED":
            logger.warn("会话失效，重新 HELLO", tag: "Socket")
            handleDisconnectLocked(reason: code, isAuthFailure: false)
        case "DEVICE_REVOKED":
            secureStore.clearDeviceSession()
            shutdownLocked(newState: .unauthorized)
            notifyFatalLocked("DEVICE_REVOKED")
        default:
            logger.warn("服务端返回错误 \(code)：\(message)", tag: "Socket")
            if let ref = envelope.ref, let completion = pending.removeValue(forKey: ref) {
                DispatchQueue.main.async { completion(envelope) }
            }
        }
    }

    /// KEY_ROTATE（方案 §5.4.2.1）：落新密钥 → 用新密钥签名回执。
    private func handleKeyRotateLocked(_ envelope: Envelope) {
        guard let secret = envelope.body["secret"]?.stringValue, !secret.isEmpty else {
            logger.warn("KEY_ROTATE 缺少 secret", tag: "Socket")
            return
        }

        secureStore.deviceSecret = secret
        logger.registerSecret(secret)

        let deviceId = secureStore.deviceId ?? ""
        let installationId = secureStore.installationId
        let seq = nextSeqLocked()
        let ts = Envelope.nowMilliseconds() + clockOffsetMs
        let nonce = HelloSigner.newNonce()

        var body: [String: JSONValue] = [
            "deviceId": .string(deviceId),
            "installationId": .string(installationId),
            "protocolVersion": .int(Int64(AppConfig.protocolVersion))
        ]

        do {
            let signed = try HelloSigner.signHelloBody(
                body: .object(body),
                deviceId: deviceId,
                installationId: installationId,
                protocolVersion: AppConfig.protocolVersion,
                ts: ts,
                seq: seq,
                nonce: nonce,
                secretBase64: secret
            )
            body = signed.objectValue ?? body
            sendLocked(Envelope(type: "KEY_ROTATE_ACK", seq: seq, body: .object(body), ts: ts))
            logger.info("已用新密钥回执 KEY_ROTATE_ACK", tag: "Socket")
        } catch {
            logger.error("KEY_ROTATE_ACK 签名失败：\(error)", tag: "Socket")
        }
    }

    /// 已知指令交给上层；未知指令回 ERROR UNSUPPORTED_COMMAND（方案 §5.2.1）。
    private func deliverOrRejectLocked(_ envelope: Envelope) {
        if SocketClient.knownCommands.contains(envelope.type) {
            let handler = onEvent
            DispatchQueue.main.async { handler?(envelope) }
        } else {
            logger.warn("未支持的指令：\(envelope.type)", tag: "Socket")
            sendErrorLocked(ref: envelope.id, code: "UNSUPPORTED_COMMAND", message: "未支持的指令：\(envelope.type)")
        }
    }

    /// 本条连接上已知的下行指令（方案 §5.3）。
    static let knownCommands: Set<String> = [
        "TASK_ASSIGN", "TASK_ACCEPT_OK", "TASK_CANCEL", "RESULT_ACK", "SCREEN_SNAPSHOT",
        "SCRIPT_SYNC", "MEDIA_BEGIN", "MEDIA_READY", "MEDIA_END", "MEDIA_RESULT", "MEDIA_PUSH",
        "CLIENT_LOG_FETCH", "DEVICE_CONFIG", "DEVICE_MAINT", "USER_BIND_OK", "ACK", "ACCOUNT_STATE_OK"
    ]

    // MARK: - 断线与重连

    private func handleDisconnectLocked(reason: String, isAuthFailure: Bool) {
        guard currentState != .stopped, currentState != .unauthorized else { return }

        if let start = connectedAt {
            _ = reconnectPolicy.resetIfStable(elapsed: Date().timeIntervalSince(start))
        }

        shutdownTransportLocked()

        guard let delay = reconnectPolicy.recordFailure(isAuthFailure: isAuthFailure) else {
            logger.error("连续鉴权失败，停止重连：\(reason)", tag: "Socket")
            setState(.unauthorized)
            notifyFatalLocked("AUTH_FAILED")
            return
        }

        setState(.backoff)
        logger.warn(String(format: "断线（%@），%.1f 秒后重连", reason, delay), tag: "Socket")

        queue.asyncAfter(deadline: .now() + delay) {
            guard self.currentState == .backoff else { return }
            self.startLocked()
        }
    }

    private func notifyFatalLocked(_ reason: String) {
        let handler = onFatal
        DispatchQueue.main.async { handler?(reason) }
    }
}
