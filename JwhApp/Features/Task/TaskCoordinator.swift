import Foundation

/// 任务侧编排（方案 §8.1 TaskQueue / TaskRunner 的最小骨架）。
///
/// 当前只实现「开始任务 / 停止任务 / 下行指令应答」这条主链路；
/// 真正的单元执行（素材拉取、脚本执行、结果上报）依赖 TaskRunner 与二进制通道，
/// 在本骨架里是占位：收到 TASK_ASSIGN 一律回 TASK_REJECT，避免出现「接了不做」的假在线。
final class TaskCoordinator {
    enum TaskError: Error {
        case environmentNotReady(String)
        case notConnected
    }

    private let socket: SocketClient
    private let logger: ClientLogger
    private let wda: WdaClient
    private let state: AppState
    private let secureStore: SecureStore

    /// 注意：本类的读写方法都在主线程调用（NativeBridge / 下行事件回调），
    /// 心跳快照（socket 队列）读取时容忍弱一致，不做加锁。

    private(set) var isRunning = false
    private(set) var currentTaskId: Int64?
    private(set) var currentAttemptId: Int64?
    private(set) var completedRunsToday = 0

    /// 状态变化事件（推给 WebView：`taskStateChanged`）。
    var onTaskStateEvent: ((JSONValue) -> Void)?

    init(
        socket: SocketClient,
        logger: ClientLogger,
        wda: WdaClient,
        state: AppState,
        secureStore: SecureStore
    ) {
        self.socket = socket
        self.logger = logger
        self.wda = wda
        self.state = state
        self.secureStore = secureStore

        socket.taskSnapshotProvider = { [weak self] in
            guard let self = self else { return SocketClient.TaskSnapshot() }
            return SocketClient.TaskSnapshot(
                state: self.isRunning ? "busy" : "idle",
                taskId: self.currentTaskId,
                attemptId: self.currentAttemptId
            )
        }
    }

    // MARK: - 开始 / 停止

    func startTask(completion: @escaping (Result<Void, TaskError>) -> Void) {
        guard socket.state == .online else {
            completion(.failure(.notConnected))
            return
        }

        wda.probeStatus { [weak self] status in
            guard let self = self else { return }
            guard status.ready else {
                self.logger.warn("WDA 未就绪，拒绝领取任务（ENV_NOT_READY）", tag: "Task")
                completion(.failure(.environmentNotReady(status.message ?? "WDA 未就绪")))
                return
            }

            self.isRunning = true
            self.state.taskRunning = true
            self.state.taskSummary = "已开始，等待任务下发"

            // TASK_PULL：服务端目前尚未注册该处理器，未实现前会回 ERROR UNSUPPORTED_COMMAND，
            // 这里按「已开始、等待下发」处理，不阻塞 UI。
            self.socket.request("TASK_PULL", body: .object([:]), timeout: 10) { [weak self] response in
                guard let self = self else { return }
                if let response = response, response.type == "ERROR" {
                    let code = response.body["code"]?.stringValue ?? ""
                    self.logger.warn("TASK_PULL 未受理：\(code)", tag: "Task")
                    self.publishState("服务端暂未实现 TASK_PULL（占位）")
                } else if let response = response {
                    self.logger.info("TASK_PULL 响应：\(response.type)", tag: "Task")
                }
            }

            self.logger.info("开始任务（本地状态）", tag: "Task")
            completion(.success(()))
            self.emitTaskState()
        }
    }

    func stopTask(reason: String = "USER_STOPPED", completion: ((Bool) -> Void)? = nil) {
        guard isRunning else {
            completion?(true)
            return
        }

        isRunning = false
        currentTaskId = nil
        currentAttemptId = nil
        state.taskRunning = false
        publishState("已停止")

        let body = JSONValue.object(["reason": .string(reason), "deviceNo": .optional(secureStore.deviceNo)])
        socket.send("TASK_STOP", body: body) { ok in
            completion?(ok)
        }

        logger.info("停止任务：\(reason)", tag: "Task")
        emitTaskState()
    }

    // MARK: - 下行指令

    func handleDownlink(_ envelope: Envelope) {
        switch envelope.type {
        case "TASK_ASSIGN":
            handleTaskAssign(envelope)
        case "TASK_CANCEL":
            handleTaskCancel(envelope)
        case "TASK_ACCEPT_OK":
            logger.info("收到 TASK_ACCEPT_OK（执行链路未接通，忽略）", tag: "Task")
        case "SCRIPT_SYNC":
            handleScriptSync(envelope)
        case "CLIENT_LOG_FETCH":
            handleClientLogFetch(envelope)
        case "SCREEN_SNAPSHOT":
            logger.warn("收到 SCREEN_SNAPSHOT，抓屏上报未实现（占位）", tag: "Task")
        case "DEVICE_CONFIG":
            logger.info("收到 DEVICE_CONFIG（占位，未应用）", tag: "Task")
        case "DEVICE_MAINT":
            logger.info("收到 DEVICE_MAINT，停止接单", tag: "Task")
            stopTask(reason: "MAINTENANCE")
        default:
            logger.debug("下行指令 \(envelope.type) 未处理", tag: "Task")
        }
    }

    private func handleTaskAssign(_ envelope: Envelope) {
        let taskId = envelope.body["taskId"]?.intValue
        let attemptId = envelope.body["attemptId"]?.intValue
        let scriptVersionId = envelope.body["scriptVersionId"]?.intValue
        logger.warn(
            "收到 TASK_ASSIGN（taskId=\(taskId ?? 0)，attemptId=\(attemptId ?? 0)，scriptVersionId=\(scriptVersionId ?? 0)），"
                + "执行链路未实现，回 TASK_REJECT",
            tag: "Task"
        )

        // 骨架阶段不接单：宁可回拒绝，也不假装执行（服务端会把单元退回待分发）。
        let body = JSONValue.object([
            "taskId": .optional(taskId),
            "attemptId": .optional(attemptId),
            "reason": .string(wda.isReady ? "BUSY" : "ENV_NOT_READY"),
            "message": .string("客户端骨架未实现执行链路")
        ])
        socket.send("TASK_REJECT", body: body)
        publishState("收到任务但执行链路未实现")
    }

    private func handleTaskCancel(_ envelope: Envelope) {
        let taskId = envelope.body["taskId"]?.intValue
        logger.info("收到 TASK_CANCEL（taskId=\(taskId ?? 0)）", tag: "Task")

        let stopped = currentTaskId == nil || currentTaskId == taskId
        if stopped {
            stopTask(reason: "TASK_CANCEL")
        }

        let body = JSONValue.object([
            "taskId": .optional(taskId),
            "stopped": .bool(stopped)
        ])
        socket.send("TASK_CANCEL_ACK", body: body)
    }

    private func handleScriptSync(_ envelope: Envelope) {
        // 脚本包走二进制通道（MEDIA_BEGIN purpose=script），二进制通道未接通前只回失败回执。
        let scriptVersionId = envelope.body["scriptVersionId"]?.intValue
        logger.warn("收到 SCRIPT_SYNC（scriptVersionId=\(scriptVersionId ?? 0)），脚本通道未实现", tag: "Task")

        let body = JSONValue.object([
            "scriptVersionId": .optional(scriptVersionId),
            "ok": .bool(false),
            "message": .string("脚本同步通道未实现（骨架）")
        ])
        socket.send("SCRIPT_ACK", body: body)
    }

    private func handleClientLogFetch(_ envelope: Envelope) {
        let fetchId = envelope.body["fetchId"]?.stringValue ?? UUID().uuidString
        let minutes = Int(envelope.body["minutes"]?.intValue ?? 60)
        let exportURL = logger.exportRecentLog(minutes: max(1, minutes))
        let lines = exportURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?
            .split(separator: "\n").count ?? 0

        logger.info("CLIENT_LOG_FETCH：命中 \(lines) 行，已落本地文件 \(exportURL?.lastPathComponent ?? "-")", tag: "Task")

        let body = JSONValue.object([
            "fetchId": .string(fetchId),
            "hit": .bool(exportURL != nil),
            "lineCount": .int(Int64(lines)),
            "message": .string("日志已落盘；上传需二进制通道，暂未实现")
        ])
        socket.send("CLIENT_LOG_RESULT", body: body)
    }

    // MARK: - 状态广播

    private func publishState(_ summary: String) {
        DispatchQueue.main.async {
            self.state.taskSummary = summary
        }
    }

    private func emitTaskState() {
        let payload = JSONValue.object([
            "running": .bool(isRunning),
            "taskId": .optional(currentTaskId),
            "attemptId": .optional(currentAttemptId),
            "summary": .string(state.taskSummary),
            "completedRunsToday": .int(Int64(completedRunsToday))
        ])
        onTaskStateEvent?(payload)
    }
}
