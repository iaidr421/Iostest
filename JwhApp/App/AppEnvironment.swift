import Foundation
import UIKit

/// 依赖装配与全局事件接线（方案 §8.2 客户端结构）。
///
/// 这里只做「对象拼装 + 事件转发」，业务逻辑分别在
/// `AuthService`（登录）、`SocketClient`（连接）、`TaskCoordinator`（任务）、`NativeBridge`（页面桥）里。
final class AppEnvironment {
    static let shared = AppEnvironment()

    let state = AppState()
    let logger: ClientLogger
    let secureStore: SecureStore
    let device: DeviceSnapshot
    let wda: WdaClient
    let socket: SocketClient
    let auth: AuthService
    let tasks: TaskCoordinator
    let bridge = NativeBridge()
    let pip = PiPWindowController()
    let keepAlive = SilentAudioKeepAlive()

    /// PiP 宿主视图（由 RootView 里的隐藏容器提供）。
    weak var pipHostView: UIView?

    private var bootstrapped = false

    private init() {
        logger = ClientLogger()
        secureStore = SecureStore()
        device = DeviceSnapshot.capture()
        wda = WdaClient(logger: logger)
        socket = SocketClient(logger: logger, secureStore: secureStore, device: device, wda: wda)
        auth = AuthService(logger: logger, secureStore: secureStore, device: device, socket: socket, wda: wda)
        tasks = TaskCoordinator(socket: socket, logger: logger, wda: wda, state: state, secureStore: secureStore, device: device)

        bridge.environment = self
        wire()
    }

    // MARK: - 启动

    func bootstrap() {
        guard !bootstrapped else { return }
        bootstrapped = true

        logger.startDailyCleanup()
        logger.purgeExpiredLogs()
        logger.registerSecret(secureStore.deviceSecret)
        logger.info("App 启动，版本 \(AppConfig.appVersion)", tag: "App")

        state.isLoggedIn = auth.hasDeviceIdentity
        state.pipEnabled = secureStore.pipEnabled
        refreshSessionDisplay()
        refreshDiagnostics()

        wda.probeStatus { [weak self] status in
            self?.applyWdaStatus(status)
        }

        if auth.hasDeviceIdentity {
            socket.connect()
        } else {
            state.connectionStatus = SocketClient.State.idle.displayName
        }
    }

    func logout() {
        stopPictureInPicture()
        auth.logout()
        tasks.stopTask(reason: "LOGOUT")
        state.isLoggedIn = false
        state.connectionStatus = SocketClient.State.idle.displayName
        bridge.emitSessionChanged()
    }

    // MARK: - 页面载荷

    /// 注入页面的会话信息（方案 §8.1「登录态注入」）：不含 deviceSecret。
    func sessionPayload() -> JSONValue {
        .object([
            "loggedIn": .bool(state.isLoggedIn),
            "userId": .optional(secureStore.userId),
            "userName": .optional(secureStore.userName),
            "userNo": .optional(secureStore.userNo),
            "deviceNo": .optional(secureStore.deviceNo),
            // webToken：方案要求登录后由原生换取、绑定 deviceId + 当前会话、10 分钟有效。
            // 占位：服务端尚未提供换取接口，这里固定返回 null，页面不得据此做权限判断。
            "webToken": .null,
            "webTokenExpireAt": .null,
            "connection": .string(state.connectionStatus),
            "taskRunning": .bool(state.taskRunning)
        ])
    }

    /// 设备状态（页面 `getDeviceStatus`）。
    func deviceStatusPayload() -> JSONValue {
        let wdaStatus = wda.cachedStatus
        return .object([
            "connection": .string(state.connectionStatus),
            "wdaReady": .bool(wdaStatus.ready),
            "wdaDetail": .string(wdaStatus.message ?? ""),
            "wdaVersion": .optional(wdaStatus.version),
            "model": .string(device.model),
            "osVersion": .string(device.osVersion),
            "screen": device.screenJSON,
            "batteryLevel": .int(Int64(device.batteryLevel)),
            "charging": .bool(device.isCharging),
            "freeDiskMB": .int(Int64(device.freeDiskMB)),
            "taskRunning": .bool(state.taskRunning),
            "taskSummary": .string(state.taskSummary),
            "pipEnabled": .bool(state.pipEnabled)
        ])
    }

    // MARK: - 画中画（方案 §8.12）

    func startPictureInPicture() {
        guard state.pipEnabled else {
            state.pipFallbackVisible = true
            return
        }
        guard let host = pipHostView else {
            state.pipFallbackVisible = true
            return
        }

        let started = pip.start(in: host, title: "任务进行中", subtitle: "九尾狐 · 执行中")
        state.pipFallbackVisible = !started
        if started {
            keepAlive.start()
        }
    }

    func stopPictureInPicture() {
        pip.stop()
        keepAlive.stop()
        state.pipFallbackVisible = false
    }

    // MARK: - 内部

    private func wire() {
        socket.onStateChanged = { [weak self] newState in
            guard let self = self else { return }
            self.state.connectionStatus = newState.displayName
            if newState == .unauthorized {
                self.state.isLoggedIn = false
            }
        }

        socket.onHelloOk = { [weak self] _ in
            self?.handleHelloOk()
        }

        socket.onHeartbeatAck = { [weak self] envelope in
            guard let self = self else { return }
            if envelope.body["hasPending"]?.boolValue == true {
                self.bridge.emitNoticeUpdated()
                self.bridge.emitBalanceUpdated()
            }
        }

        socket.onEvent = { [weak self] envelope in
            self?.tasks.handleDownlink(envelope)
        }

        socket.onFatal = { [weak self] reason in
            self?.handleFatal(reason)
        }

        auth.onLoginStateChanged = { [weak self] loggedIn in
            guard let self = self else { return }
            self.state.isLoggedIn = loggedIn
            self.refreshSessionDisplay()
            self.bridge.emitSessionChanged()
        }

        tasks.onTaskStateEvent = { [weak self] payload in
            self?.bridge.emitTaskStateChanged(payload)
        }

        pip.onUserClosed = { [weak self] in
            guard let self = self else { return }
            self.state.lastMessage = "浮窗已关闭，任务照常继续"
        }
    }

    private func handleHelloOk() {
        state.isLoggedIn = true
        refreshSessionDisplay()
        refreshDiagnostics()
        bridge.emitSessionChanged()

        // 重连后补发未确认的 TASK_RESULT 并重新拉取（方案 §5.6.2）。
        tasks.handleReconnected()

        // WDA 探测随建连刷新一次（方案 §8.6：建连后 / 每次心跳轻量探测）。
        wda.probeStatus { [weak self] status in
            self?.applyWdaStatus(status)
        }
    }

    private func handleFatal(_ reason: String) {
        logger.error("连接终止：\(reason)", tag: "App")
        switch reason {
        case "DEVICE_REVOKED":
            state.lastMessage = "设备已被吊销，请重新登录"
            state.isLoggedIn = false
            stopPictureInPicture()
        case "SESSION_TAKEOVER":
            state.lastMessage = "该设备已在别处登录，本机停止接单"
            state.isLoggedIn = false
            stopPictureInPicture()
        case "AUTH_FAILED":
            state.lastMessage = "设备未授权，请重新登录或联系管理员"
            state.isLoggedIn = false
        case "DEVICE_NOT_REGISTERED":
            state.lastMessage = "本地缺少设备密钥，请重新登录"
            state.isLoggedIn = false
        default:
            state.lastMessage = reason
        }
        bridge.emitSessionChanged()
    }

    private func applyWdaStatus(_ status: WdaClient.Status) {
        state.wdaReady = status.ready
        state.wdaDetail = status.message ?? ""
        refreshDiagnostics()
    }

    private func refreshSessionDisplay() {
        state.userName = secureStore.userName ?? ""
        state.userNo = secureStore.userNo ?? ""
        state.deviceNo = secureStore.deviceNo ?? ""
    }

    private func refreshDiagnostics() {
        state.diagnosticsSummary = device.diagnosticsSummary(wdaReady: state.wdaReady)
    }
}
