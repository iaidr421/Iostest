import Foundation

/// 任务主编排（方案 §6、§7.5、§8.2 的 TaskQueue + TaskRunner）。
///
/// 主线链路：
/// `TASK_PULL` / `TASK_ASSIGN` → 校验（WDA / 脚本缓存 / runs）→ `TASK_ACCEPT`
/// → `TASK_ACCEPT_OK` → 执行脚本 →（失败时采集并上传失败截图 + 控件树 + 日志文本）
/// → `TASK_RESULT` → `RESULT_ACK` → 清理 → 再 `TASK_PULL`。
///
/// 接收侧下载（本轮补齐）：
/// - `SCRIPT_SYNC` → `MEDIA_PUSH(purpose=script)` → 校验落盘 → `SCRIPT_ACK`（按任务类型只留一个版本）；
/// - `MEDIA_PULL` → `MEDIA_PUSH` → 分片 → `MEDIA_END` → `MEDIA_RESULT`（含断点续传与本地缓存命中）；
/// - 证据上传失败 → 转存待补传队列（重连/定时重试），`TASK_RESULT` 不被阻塞。
///
/// 仍为占位的能力见 README「占位」一节（控件定位、抓屏 `SCREEN_SNAPSHOT`、远程日志上传）。
final class TaskCoordinator {
    enum TaskError: Error {
        case environmentNotReady(String)
        case notConnected
    }

    /// 单元被停止的原因：决定是否还要回报 `TASK_RESULT`。
    private enum StopReason: Equatable {
        case none
        /// 服务端 `TASK_CANCEL`：终态由服务端维护，本端只回 `TASK_CANCEL_ACK`。
        case serverCancel
        /// 本端「停止任务」：服务端按 `USER_STOPPED` 处理，本端不重复回报结果。
        case userStop
        /// 宿主判定单元执行超时：强杀脚本并按 `TASK_TIMEOUT` 回报（方案 §7.5）。
        case timeout
    }

    private struct Execution {
        var unit: TaskUnit
        var engine: ScriptEngine
        var timeoutItem: DispatchWorkItem
        var stopReason: StopReason
        var startedAt: Date
    }

    private struct PendingAccept {
        var taskId: Int64
        var attemptId: Int64
        var handler: (Bool, String?) -> Void
    }

    private struct PendingResult {
        var body: JSONValue
        var attempts: Int
    }

    /// `TASK_RESULT` 的一次性确认等待器：`RESULT_ACK` 可能按 `ref` 回来，也可能不带 `ref`。
    private final class AckWaiter {
        let attemptId: Int64
        var completion: ((Bool) -> Void)?

        init(attemptId: Int64) {
            self.attemptId = attemptId
        }

        func resolve(_ value: Bool) {
            let block = completion
            completion = nil
            block?(value)
        }
    }

    private struct RecentUnit {
        var key: String
        var at: Date
    }

    private let socket: SocketClient
    private let logger: ClientLogger
    private let wda: WdaClient
    private let state: AppState
    private let secureStore: SecureStore
    private let device: DeviceSnapshot
    private let uploader: MediaUploader
    private let evidenceCollector: EvidenceCollector
    private let scripts: ScriptPackageStore
    private let media: MediaDownloader
    private let accounts: AccountStateReporter
    private let dailyRun: DailyRunTracker

    private var execution: Execution?
    private var pendingAccept: PendingAccept?
    private var pendingResults: [PendingResult] = []
    private var ackWaiter: AckWaiter?
    private var recentUnits: [RecentUnit] = []
    /// 服务端未实现 `TASK_PULL` 时置 false，避免空转重试。
    private var pullSupported = true
    /// 「已开始且空闲」时的兜底轮询定时器（空轮按指数退避，拿到单元或停止任务即停）。
    private var idlePollTimer: DispatchSourceTimer?
    /// 兜底轮询的当前间隔：连续空轮逐次翻倍，上限 `AppConfig.idlePullMaxInterval`；
    /// 拿到单元或重新开始任务时回到基准 `AppConfig.idlePullInterval`。
    private var idlePollInterval = AppConfig.idlePullInterval
    /// 是否有 `TASK_PULL` 在途：避免兜底轮询与「结果后拉取」重叠成两次拉取。
    private var isPulling = false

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
        secureStore: SecureStore,
        device: DeviceSnapshot,
        accounts: AccountStateReporter,
        dailyRun: DailyRunTracker
    ) {
        self.socket = socket
        self.logger = logger
        self.wda = wda
        self.state = state
        self.secureStore = secureStore
        self.device = device
        self.accounts = accounts
        self.dailyRun = dailyRun
        self.uploader = MediaUploader(socket: socket, logger: logger)
        self.evidenceCollector = EvidenceCollector(wda: wda, logger: logger, uploader: uploader)
        self.scripts = ScriptPackageStore(logger: logger)
        self.media = MediaDownloader(socket: socket, logger: logger)

        socket.taskSnapshotProvider = { [weak self] in
            guard let self = self else { return SocketClient.TaskSnapshot() }
            return SocketClient.TaskSnapshot(
                state: self.isRunning ? "busy" : "idle",
                taskId: self.currentTaskId,
                attemptId: self.currentAttemptId
            )
        }

        // HELLO 上报已装脚本清单（方案 §5.3）。
        socket.installedScriptsProvider = { [weak self] in
            self?.scripts.installedJson() ?? .array([])
        }

        // 素材 / 脚本包下载的二进制分片统一交给 MediaDownloader。
        socket.onBinaryFrame = { [weak self] frame in
            self?.media.handleFrame(frame)
        }
    }

    // MARK: - 开始 / 停止

    func startTask(completion: @escaping (Result<Void, TaskError>) -> Void) {
        guard socket.state == .online else {
            completion(.failure(.notConnected))
            return
        }
        if isRunning {
            completion(.success(()))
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
            self.pullSupported = true
            self.idlePollInterval = AppConfig.idlePullInterval
            self.state.taskRunning = true
            self.dailyRun.start()
            self.publishState("已开始，正在拉取任务")
            self.emitTaskState()
            self.logger.info("开始任务：TASK_PULL + 清空 Device.TaskPaused", tag: "Task")
            completion(.success(()))
            self.pullUnit()
            self.startIdlePoll()
        }
    }

    func stopTask(reason: String = "USER_STOPPED", completion: ((Bool) -> Void)? = nil) {
        let hadUnit = execution != nil
        isRunning = false
        state.taskRunning = false
        dailyRun.stop()
        stopIdlePoll()

        if let exec = execution {
            // 本端停止：服务端按 USER_STOPPED 取消执行中单元，本端不再回报 TASK_RESULT。
            exec.timeoutItem.cancel()
            execution?.stopReason = .userStop
            exec.engine.cancel()
            logger.info("停止执行中单元 \(exec.unit.unitKey)（\(reason)）", tag: "Task")
        }
        if pendingAccept != nil {
            resolveAccept(ok: false, code: "USER_STOPPED")
        }

        currentTaskId = nil
        currentAttemptId = nil
        publishState(hadUnit ? "已停止（执行中单元已中断）" : "已停止")
        emitTaskState()

        guard socket.state == .online else {
            completion?(false)
            return
        }
        let body = JSONValue.object([
            "reason": .string(reason),
            "deviceNo": .optional(secureStore.deviceNo)
        ])
        socket.send("TASK_STOP", body: body) { ok in
            completion?(ok)
        }
        logger.info("停止任务：\(reason)", tag: "Task")
    }

    /// 连接重建后调用：补发未确认结果并重新拉取（方案 §5.6.2 状态对齐的本地部分）。
    func handleReconnected() {
        // 本次连接上的下载等待已失效：保留已落盘分片，等待下次续传。
        media.onReconnect()
        // 证据补传队列在重连后立即重试一次（失败保持排队，按间隔继续）。
        evidenceCollector.retryPending()

        if !pendingResults.isEmpty {
            let queued = pendingResults
            pendingResults.removeAll()
            logger.info("连接重建，补发 \(queued.count) 条未确认的 TASK_RESULT", tag: "Task")
            for item in queued {
                let waiter = AckWaiter(attemptId: item.body["attemptId"]?.intValue ?? 0)
                waiter.completion = { _ in }
                sendResult(item.body, attempts: item.attempts, waiter: waiter)
            }
        }
        if isRunning && execution == nil {
            idlePollInterval = AppConfig.idlePullInterval
            schedulePull(after: 1)
        }
        if isRunning {
            startIdlePoll()
        }
    }

    // MARK: - 下行指令

    func handleDownlink(_ envelope: Envelope) {
        switch envelope.type {
        case "TASK_ASSIGN":
            handleTaskAssignBody(envelope.body, fromPull: false)
        case "TASK_ACCEPT_OK":
            // 正常路径由 `TASK_ACCEPT` 的 request 应答消费；这里兜住「无 ref 的推送」。
            if let pending = pendingAccept,
               pending.taskId == (envelope.body["taskId"]?.intValue ?? pending.taskId) {
                resolveAccept(ok: true, code: nil)
            }
        case "TASK_CANCEL":
            handleTaskCancel(envelope)
        case "RESULT_ACK":
            // 正常路径由 request 的 ref 匹配消费；不带 ref 的 ACK 在这里兜底。
            if let waiter = ackWaiter {
                logger.debug("RESULT_ACK 未带 ref，按 attemptId=\(waiter.attemptId) 兜底确认", tag: "Task")
                waiter.resolve(true)
            }
        case "SCRIPT_SYNC":
            handleScriptSync(envelope)
        case "MEDIA_PUSH":
            media.handlePush(envelope)
        case "MEDIA_BEGIN":
            media.handleBegin(envelope)
        case "MEDIA_READY":
            media.handleReady(envelope)
        case "MEDIA_END":
            media.handleEnd(envelope)
        case "MEDIA_RESULT":
            media.handleResult(envelope)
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

    private func handleTaskCancel(_ envelope: Envelope) {
        let taskId = envelope.body["taskId"]?.intValue
        logger.info("收到 TASK_CANCEL（taskId=\(taskId.map(String.init) ?? "-")）", tag: "Task")

        var stopped = execution == nil && currentTaskId == nil
        if let exec = execution, taskId == nil || taskId == exec.unit.taskId {
            exec.timeoutItem.cancel()
            execution?.stopReason = .serverCancel
            exec.engine.cancel()
            stopped = true
            logger.warn("中断执行中单元 \(exec.unit.unitKey)（服务端取消）", tag: "Task")
        }

        socket.send("TASK_CANCEL_ACK", body: .object([
            "taskId": .optional(taskId),
            "stopped": .bool(stopped)
        ]))
    }

    // MARK: - 拉取与校验

    private func pullUnit() {
        guard isRunning, execution == nil, pendingAccept == nil, pullSupported, !isPulling else { return }
        isPulling = true

        socket.request("TASK_PULL", body: .object([:]), timeout: 15) { [weak self] response in
            guard let self = self else { return }
            self.isPulling = false
            guard let response = response else {
                self.logger.warn("TASK_PULL 无应答，稍后重试", tag: "Task")
                self.schedulePull(after: AppConfig.pullRetryDelay * 2)
                return
            }

            switch response.type {
            case "TASK_ASSIGN":
                self.handleTaskAssignBody(response.body, fromPull: true)
            case "ACK":
                // 服务端无任务时回 `ACK{hasTask=false}`：按退避间隔续拉，不在空队列上固定节奏猛打。
                let reason = response.body["reason"]?.stringValue ?? "-"
                self.logger.debug("TASK_PULL 无任务（\(reason)），退避后再拉", tag: "Task")
                self.backOffIdlePull()
            case "ERROR":
                let code = response.body["code"]?.stringValue ?? ""
                if code == "UNSUPPORTED_COMMAND" {
                    self.pullSupported = false
                    self.stopIdlePoll()
                    self.logger.warn("服务端未实现 TASK_PULL，改为等待推送", tag: "Task")
                    self.publishState("已开始，等待任务推送（服务端未实现 TASK_PULL）")
                } else if code == "BUSY" || code == "RATE_LIMITED" || code == "INTERNAL_ERROR"
                    || code == "SERVICE_UNAVAILABLE" {
                    // 真故障（5xx/超时等）由服务端映射为 SERVICE_UNAVAILABLE：本端留痕并退避重试。
                    self.logger.warn("TASK_PULL 失败：\(code)，退避后再拉", tag: "Task")
                    self.backOffIdlePull()
                } else {
                    self.logger.warn("TASK_PULL 被拒：\(code)", tag: "Task")
                }
            default:
                self.logger.debug("TASK_PULL 应答 \(response.type)", tag: "Task")
            }
        }
    }

    private func handleTaskAssignBody(_ body: JSONValue, fromPull: Bool) {
        switch TaskUnit.parse(body) {
        case .failure(let error):
            if fromPull && error == .missingIdentity {
                self.logger.debug("TASK_PULL 暂无可执行单元", tag: "Task")
                self.schedulePull(after: 10)
                return
            }
            let taskId = body["taskId"]?.intValue ?? 0
            let attemptId = body["attemptId"]?.intValue ?? 0
            self.reject(taskId: taskId, attemptId: attemptId, code: TaskCoordinator.rejectCode(for: error), message: "单元报文不合法：\(error)")
        case .success(let unit):
            self.handleUnit(unit)
        }
    }

    private func handleUnit(_ unit: TaskUnit) {
        guard !isRecentlyHandled(unit.unitKey) else {
            logger.info("忽略重复下发的单元 \(unit.unitKey)", tag: "Task")
            return
        }

        guard isRunning else {
            reject(unit: unit, code: FailureCodes.busy, message: "本地未开始任务")
            return
        }
        guard execution == nil, pendingAccept == nil else {
            reject(unit: unit, code: FailureCodes.busy, message: "已有单元在执行")
            return
        }
        guard wda.isReady else {
            reject(unit: unit, code: FailureCodes.envNotReady, message: "WDA 未就绪（127.0.0.1:8100）")
            return
        }

        // 方案 §7.5 第 1 步：先校验脚本版本与哈希，缺脚本回 SCRIPT_MISSING。
        switch scripts.lookup(versionId: unit.scriptVersionId, expectedSha256: unit.packageSha256) {
        case .failure(.missing):
            reject(unit: unit, code: FailureCodes.scriptMissing, message: "本地缺少脚本 \(unit.scriptVersionId)")
            noteScriptNeeded(unit)
        case .failure(.hashMismatch(let expected)):
            reject(unit: unit, code: FailureCodes.scriptHashMismatch, message: "脚本包哈希不符：\(expected)")
            noteScriptNeeded(unit)
        case .failure(.unreadable):
            reject(unit: unit, code: FailureCodes.scriptMissing, message: "脚本不可读")
        case .success(let bundle):
            logger.info(
                "接受单元 \(unit.unitKey)：scriptVersionId=\(unit.scriptVersionId) runs=\(unit.runs) timeout=\(unit.timeoutSec)s",
                tag: "Task"
            )
            publishState("已接受 taskId=\(unit.taskId)，等待服务端确认")
            remember(unit.unitKey)
            accept(unit: unit, script: bundle, attempt: 0)
        }
    }

    /// `TASK_ACCEPT` 握手（方案 §5.3）：只有收到 `TASK_ACCEPT_OK` 才执行；
    /// 未收到时用同一 `attemptId` 重发，仍失败则放弃并等租约（120 秒）回收。
    private func accept(unit: TaskUnit, script: ScriptPackageStore.ScriptBundle, attempt: Int) {
        if pendingAccept == nil {
            pendingAccept = PendingAccept(taskId: unit.taskId, attemptId: unit.attemptId) { [weak self] ok, code in
                guard let self = self else { return }
                guard ok else {
                    self.logger.warn("TASK_ACCEPT 未通过（\(code ?? "-")），放弃本单元", tag: "Task")
                    self.publishState("接单未通过：\(code ?? "-")")
                    // 单元未被接受：去掉去重记录，服务端重派同一 attemptId 时仍可接。
                    self.forget(unit.unitKey)
                    self.schedulePull(after: AppConfig.pullRetryDelay)
                    return
                }
                self.beginExecution(unit: unit, script: script)
            }
        }

        let body = JSONValue.object([
            "taskId": .int(unit.taskId),
            "attemptId": .int(unit.attemptId),
            "missingMedia": .array([])
        ])

        socket.request("TASK_ACCEPT", body: body, timeout: AppConfig.acceptOkTimeout) { [weak self] response in
            guard let self = self, self.pendingAccept != nil else { return }

            if let response = response {
                if response.type == "TASK_ACCEPT_OK" {
                    self.resolveAccept(ok: true, code: nil)
                    return
                }
                if response.type == "ERROR" {
                    self.resolveAccept(ok: false, code: response.body["code"]?.stringValue ?? "TASK_STATE_CONFLICT")
                    return
                }
            }

            if attempt < AppConfig.acceptRetryCount {
                self.logger.warn("未收到 TASK_ACCEPT_OK，用同一 attemptId 重发（第 \(attempt + 1) 次）", tag: "Task")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    guard self.pendingAccept != nil else { return }
                    self.accept(unit: unit, script: script, attempt: attempt + 1)
                }
            } else {
                self.resolveAccept(ok: false, code: "ACCEPT_TIMEOUT")
            }
        }
    }

    private func resolveAccept(ok: Bool, code: String?) {
        guard let pending = pendingAccept else { return }
        pendingAccept = nil
        pending.handler(ok, code)
    }

    // MARK: - 执行

    private func beginExecution(unit: TaskUnit, script: ScriptPackageStore.ScriptBundle) {
        // 拿到单元：停掉空闲兜底轮询并把退避归零，执行结束后由 afterUnitFinished 重新拉起。
        stopIdlePoll()
        idlePollInterval = AppConfig.idlePullInterval
        currentTaskId = unit.taskId
        currentAttemptId = unit.attemptId

        let engine = ScriptEngine(
            logger: logger,
            wda: wda,
            device: device,
            media: media,
            accountReporter: { [weak self] report in
                self?.accounts.report(report)
            }
        )
        let timeoutItem = DispatchWorkItem { [weak self] in
            guard let self = self, let exec = self.execution, exec.unit.unitKey == unit.unitKey else { return }
            self.execution?.stopReason = .timeout
            self.logger.error("单元执行超时（\(unit.timeoutSec)s），强杀脚本并按 TASK_TIMEOUT 回报", tag: "Task")
            self.execution?.engine.cancel()
        }

        execution = Execution(unit: unit, engine: engine, timeoutItem: timeoutItem, stopReason: .none, startedAt: Date())
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(unit.timeoutSec), execute: timeoutItem)

        // 方案 §7.5 第 2 步：素材全部落盘并校验 SHA256 后才启动脚本。
        guard !unit.mediaList.isEmpty else {
            runScript(unit: unit, script: script, engine: engine)
            return
        }

        publishState("准备素材（\(unit.mediaList.count) 件）taskId=\(unit.taskId)")
        emitTaskState()

        media.ensureLocal(media: unit.mediaList, taskId: unit.taskId, attemptId: unit.attemptId) { [weak self] result in
            guard let self = self, let exec = self.execution, exec.unit.unitKey == unit.unitKey else { return }

            // 素材准备期间被停止/取消/超时：不再启动脚本，按原因收尾（避免 execution 卡住）。
            if exec.stopReason != .none {
                switch exec.stopReason {
                case .timeout:
                    let outcome = ScriptEngine.Outcome(
                        completedRuns: 0,
                        workUrl: nil,
                        failureCode: FailureCodes.taskTimeout,
                        failureMessage: "素材准备超时",
                        canceled: false,
                        submitted: false,
                        evidenceNames: [],
                        elapsedMs: 0,
                        wdaCalls: 0
                    )
                    self.finishExecution(unit: unit, outcome: outcome)
                case .serverCancel, .userStop:
                    exec.timeoutItem.cancel()
                    self.execution = nil
                    self.logger.info("素材准备期间单元已停止，不启动脚本", tag: "Task")
                    self.afterUnitFinished(pull: exec.stopReason == .serverCancel)
                case .none:
                    break
                }
                return
            }

            switch result {
            case .success(_):
                self.runScript(unit: unit, script: script, engine: engine)
            case .failure(let error):
                let message = "素材准备失败：\(MediaDownloader.describe(error))"
                self.logger.error(message, tag: "Task")
                let outcome = ScriptEngine.Outcome(
                    completedRuns: 0,
                    workUrl: nil,
                    failureCode: FailureCodes.mediaNotReady,
                    failureMessage: message,
                    canceled: false,
                    submitted: false,
                    evidenceNames: [],
                    elapsedMs: 0,
                    wdaCalls: 0
                )
                self.finishExecution(unit: unit, outcome: outcome)
            }
        }
    }

    private func runScript(unit: TaskUnit, script: ScriptPackageStore.ScriptBundle, engine: ScriptEngine) {
        publishState("执行中 taskId=\(unit.taskId)（runs=\(unit.runs)）")
        emitTaskState()
        engine.run(scripts: script.scripts, params: ScriptParams.make(from: unit)) { [weak self] outcome in
            self?.finishExecution(unit: unit, outcome: outcome)
        }
    }

    private func finishExecution(unit: TaskUnit, outcome: ScriptEngine.Outcome) {
        guard let exec = execution, exec.unit.unitKey == unit.unitKey else { return }
        exec.timeoutItem.cancel()
        execution = nil

        completedRunsToday += outcome.completedRuns
        // 素材准备失败等「脚本未启动」的场景用宿主计时兜底（outcome.elapsedMs 为 0）。
        let elapsedMs = outcome.elapsedMs > 0
            ? outcome.elapsedMs
            : Int(Date().timeIntervalSince(exec.startedAt) * 1000)
        let metrics = TaskResultMetrics(
            durationSec: max(0, elapsedMs / 1000),
            wdaCalls: outcome.wdaCalls,
            retries: 0
        )

        switch exec.stopReason {
        case .serverCancel, .userStop:
            // 终态由服务端（TASK_CANCEL / TASK_STOP）维护，本端不重复回报结果。
            logger.info("单元 \(unit.unitKey) 已按本地停止结束，不回报 TASK_RESULT", tag: "Task")
            afterUnitFinished(pull: exec.stopReason == .serverCancel)

        case .timeout:
            completeWithFailure(
                unit: unit,
                outcome: outcome,
                failCode: FailureCodes.taskTimeout,
                reason: "单元执行超时（\(unit.timeoutSec)s）",
                metrics: metrics,
                phase: TaskResultBuilder.phase(success: false, submitted: outcome.submitted)
            )

        case .none:
            if let code = outcome.failureCode {
                completeWithFailure(
                    unit: unit,
                    outcome: outcome,
                    failCode: code,
                    reason: outcome.failureMessage,
                    metrics: metrics,
                    phase: TaskResultBuilder.phase(success: false, submitted: outcome.submitted)
                )
            } else {
                let body = TaskResultBuilder.successBody(
                    unit: unit,
                    completedRuns: outcome.completedRuns,
                    workUrl: outcome.workUrl,
                    metrics: metrics,
                    clientFinishedAt: Envelope.nowMilliseconds()
                )
                logger.info(
                    "单元成功 \(unit.unitKey)：completedRuns=\(outcome.completedRuns)/\(unit.runs) workUrl=\(outcome.workUrl ?? "-")",
                    tag: "Task"
                )
                publishState("执行成功，上报结果")
                report(body, pullNext: true)
            }
        }
    }

    /// 失败路径（方案 §7.5 第 7 步）：先采集失败截图 + 控件树 + 日志文本并上传，再报 `TASK_RESULT`。
    private func completeWithFailure(
        unit: TaskUnit,
        outcome: ScriptEngine.Outcome,
        failCode: String,
        reason: String?,
        metrics: TaskResultMetrics,
        phase: String
    ) {
        let code = FailureCodes.isKnown(failCode) ? failCode : FailureCodes.scriptError
        logger.warn("单元失败 \(unit.unitKey)：\(code) \(reason ?? "")", tag: "Task")
        publishState("执行失败（\(code)），采集并上传证据")

        evidenceCollector.capture(unit: unit) { [weak self] local in
            guard let self = self else { return }
            self.evidenceCollector.upload(local, unit: unit) { [weak self] evidence, issues, retryItems in
                guard let self = self else { return }

                // 降级：上传失败的文件转存待补传队列并后台重试；不因此阻塞 TASK_RESULT。
                self.evidenceCollector.persistForRetry(retryItems, unit: unit)
                self.evidenceCollector.cleanUp(local)

                var mergedMetrics = metrics
                mergedMetrics.evidenceIssues = issues
                if evidence.isEmpty {
                    self.logger.warn("失败证据为空，仍按业务失败码上报（服务端不因缺证据判失败）", tag: "Task")
                }
                if !retryItems.isEmpty {
                    self.logger.warn(
                        "\(retryItems.count) 件证据上传失败，已入待补传队列；本次按业务失败码 \(code) 上报",
                        tag: "Task"
                    )
                }

                let body = TaskResultBuilder.failureBody(
                    unit: unit,
                    completedRuns: outcome.completedRuns,
                    failCode: code,
                    failReason: reason,
                    phase: phase,
                    metrics: mergedMetrics,
                    evidence: evidence,
                    clientFinishedAt: Envelope.nowMilliseconds()
                )
                self.report(body, pullNext: true)
            }
        }
    }

    // MARK: - 结果上报

    private func report(_ body: JSONValue, pullNext: Bool) {
        let waiter = AckWaiter(attemptId: body["attemptId"]?.intValue ?? 0)
        ackWaiter = waiter
        waiter.completion = { [weak self] acknowledged in
            guard let self = self else { return }
            if self.ackWaiter === waiter {
                self.ackWaiter = nil
            }
            if !acknowledged {
                self.logger.warn("TASK_RESULT 未确认，已排队等待重连补发", tag: "Task")
            }
            self.afterUnitFinished(pull: pullNext)
        }
        sendResult(body, attempts: 0, waiter: waiter)
    }

    private func sendResult(_ body: JSONValue, attempts: Int, waiter: AckWaiter) {
        guard waiter.completion != nil else { return }

        socket.request("TASK_RESULT", body: body, timeout: AppConfig.resultAckTimeout) { [weak self] response in
            guard let self = self else { return }

            if response?.type == "RESULT_ACK" {
                self.logger.info("收到 RESULT_ACK（attemptId=\(waiter.attemptId)，重试 \(attempts) 次）", tag: "Task")
                waiter.resolve(true)
                return
            }

            guard waiter.completion != nil else { return }

            let failure = response?.body["code"]?.stringValue ?? "TIMEOUT"
            if attempts < AppConfig.maxResultRetries {
                let delay = min(30, pow(2, Double(attempts)) * 2)
                self.logger.warn("TASK_RESULT 未确认（\(failure)），\(Int(delay))s 后重发", tag: "Task")
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    self.sendResult(body, attempts: attempts + 1, waiter: waiter)
                }
            } else {
                self.pendingResults.append(PendingResult(body: body, attempts: attempts))
                waiter.resolve(false)
            }
        }
    }

    private func afterUnitFinished(pull: Bool) {
        currentTaskId = nil
        currentAttemptId = nil
        state.taskRunning = isRunning
        publishState(isRunning ? "待命中，等待下一个单元" : "已停止")
        emitTaskState()
        if isRunning {
            startIdlePoll()
        }
        if pull {
            schedulePull(after: AppConfig.pullRetryDelay)
        }
    }

    private func schedulePull(after delay: TimeInterval) {
        guard isRunning else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.isRunning, self.execution == nil else { return }
            self.pullUnit()
        }
    }

    /// 已开始且空闲时的兜底轮询：按当前退避间隔主动 `TASK_PULL`。
    ///
    /// 仅作推送的补充——开始任务、结果回传后、重连各拉一次仍然保留；
    /// 无任务空回执、拉取无应答或被拒后由本定时器按 `idlePollInterval` 续拉，
    /// 空轮逐次翻倍退避到 `AppConfig.idlePullMaxInterval`，拿到单元（`beginExecution`）
    /// 或停止任务（`stopTask`）时停表。`isPulling` + `pullUnit` 的前置条件保证与服务端推送、
    /// 结果后拉取重叠时不会并发发两次 `TASK_PULL`。
    private func startIdlePoll() {
        guard idlePollTimer == nil, isRunning, pullSupported else { return }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + idlePollInterval,
            repeating: idlePollInterval
        )
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            guard self.isRunning, self.pullSupported else {
                self.stopIdlePoll()
                return
            }
            self.pullUnit()
        }
        idlePollTimer = timer
        timer.resume()
        logger.debug("空闲兜底轮询已启动（\(Int(idlePollInterval))s）", tag: "Task")
    }

    /// 空转退避：连续空轮把兜底轮询间隔翻倍（上限 `AppConfig.idlePullMaxInterval`），
    /// 避免空队列上按固定间隔无限猛打；拿到单元或重新开始任务时回到基准间隔。
    private func backOffIdlePull() {
        guard isRunning, pullSupported else { return }

        idlePollInterval = min(idlePollInterval * 2, AppConfig.idlePullMaxInterval)
        guard idlePollTimer != nil else {
            // 兜底轮询不在跑（例如刚被停掉）：按退避间隔补一次拉取，拉取应答会继续驱动退避。
            schedulePull(after: idlePollInterval)
            return
        }
        stopIdlePoll()
        startIdlePoll()
    }

    private func stopIdlePoll() {
        guard let timer = idlePollTimer else { return }
        idlePollTimer = nil
        timer.cancel()
        logger.debug("空闲兜底轮询已停止", tag: "Task")
    }

    // MARK: - 拒接与脚本

    private func reject(unit: TaskUnit, code: String, message: String) {
        reject(taskId: unit.taskId, attemptId: unit.attemptId, code: code, message: message)
    }

    /// `TASK_REJECT`：字段按服务端 `TaskRejectRequest` 口径（`failCode` / `failReason`）。
    private func reject(taskId: Int64, attemptId: Int64, code: String, message: String) {
        logger.warn("回 TASK_REJECT taskId=\(taskId) attemptId=\(attemptId) failCode=\(code)：\(message)", tag: "Task")
        socket.send("TASK_REJECT", body: .object([
            "taskId": .int(taskId),
            "attemptId": .int(attemptId),
            "failCode": .string(code),
            "failReason": .string(message)
        ]))
        publishState("拒接任务：\(code)")
    }

    private static func rejectCode(for error: TaskUnit.ParseError) -> String {
        switch error {
        case .missingScript:
            return FailureCodes.scriptMissing
        case .tooManyRuns, .invalidRuns, .missingIdentity:
            return FailureCodes.busy
        }
    }

    /// 缺脚本（`SCRIPT_MISSING` / `SCRIPT_HASH_MISMATCH`）：发 `SCRIPT_SYNC`（C→S）按需拉取并登记等待，
    /// 服务端回 `SCRIPT_SYNC`（S→C，带 transferId/chunkSize）后用 `MEDIA_PUSH(purpose=script)` 推脚本包。
    ///
    /// 口径（§5.3、附录 B.11）：`SCRIPT_SYNC` 为双向指令——C→S 是按需拉取请求，S→C 是版本信息与推送声明；
    /// 不再用 `SCRIPT_ACK{needSync=true}` 当作拉取信号。
    private func noteScriptNeeded(_ unit: TaskUnit) {
        logger.warn(
            "需要脚本版本 \(unit.scriptVersionId)（\(unit.scriptCode)），本地缓存不可用，请求同步",
            tag: "Task"
        )
        publishState("缺少脚本 \(unit.scriptVersionId)，请求同步")
        beginScriptDownload(
            versionId: unit.scriptVersionId,
            scriptCode: unit.scriptCode,
            taskType: unit.taskType,
            expectedSha256: unit.packageSha256,
            reason: "TASK_ASSIGN 缺脚本"
        )
    }

    /// `SCRIPT_SYNC`（S→C）：服务端回按需拉取请求或主动预热，声明版本信息与 transferId；
    /// 本地已有该版本直接回执，否则登记等待并等服务端 `MEDIA_PUSH(purpose=script)` 推包，
    /// 校验落盘后再回最终 `SCRIPT_ACK`（安装结果，不再承担拉取信号）。
    private func handleScriptSync(_ envelope: Envelope) {
        let body = envelope.body
        let versionId = body["scriptVersionId"]?.intValue ?? 0
        // 方案原文写 `PackageSha256`，服务端实现多用 camelCase，两种都接受。
        let expected = (body["packageSha256"] ?? body["PackageSha256"])?.stringValue
        let scriptCode = body["scriptCode"]?.stringValue ?? ""
        let taskType = Int(body["taskType"]?.intValue ?? 0)
        let hasSignature = !(body["signature"]?.stringValue ?? "").isEmpty

        guard versionId > 0 else {
            logger.warn("SCRIPT_SYNC 缺少 scriptVersionId，忽略", tag: "Task")
            sendScriptAck(
                versionId: 0,
                scriptCode: scriptCode,
                ok: false,
                verified: false,
                code: "INTERNAL_ERROR",
                message: "SCRIPT_SYNC 缺少 scriptVersionId"
            )
            return
        }

        if case .success = scripts.cached(versionId: versionId, expectedSha256: expected) {
            logger.info("SCRIPT_SYNC scriptVersionId=\(versionId) 本地已安装，回执 ok", tag: "Task")
            publishState("脚本 \(versionId) 已就绪")
            sendScriptAck(
                versionId: versionId,
                scriptCode: scriptCode,
                ok: true,
                verified: true,
                code: nil,
                message: "本地已有该版本脚本"
            )
            return
        }

        if !hasSignature {
            logger.warn("SCRIPT_SYNC 未带签名，仅做 SHA256 校验（签名校验待服务端字段确定）", tag: "Task")
        }

        // 服务端未给 transferId 表示不安排本次推送（例如本地缓存哈希已一致），无需登记等待。
        let transferId = body["transferId"]?.stringValue ?? ""
        if transferId.isEmpty {
            logger.warn("SCRIPT_SYNC scriptVersionId=\(versionId) 未带 transferId，跳过等待推送", tag: "Task")
            return
        }

        registerScriptWait(
            versionId: versionId,
            scriptCode: scriptCode,
            taskType: taskType,
            expectedSha256: expected,
            reason: "SCRIPT_SYNC"
        )
    }

    /// 客户端按需拉取（§5.3、附录 B.11）：发 `SCRIPT_SYNC`（C→S）请求，并登记等待脚本包推送。
    private func beginScriptDownload(
        versionId: Int64,
        scriptCode: String,
        taskType: Int,
        expectedSha256: String?,
        reason: String
    ) {
        guard versionId > 0 else { return }

        registerScriptWait(
            versionId: versionId,
            scriptCode: scriptCode,
            taskType: taskType,
            expectedSha256: expectedSha256,
            reason: reason
        )

        var body: [String: JSONValue] = [
            "scriptVersionId": .int(versionId),
            "scriptCode": .string(scriptCode),
            "taskType": .int(Int64(taskType))
        ]
        if let sha = expectedSha256, !sha.isEmpty {
            body["packageSha256"] = .string(sha)
        }
        socket.send("SCRIPT_SYNC", body: .object(body))
        logger.info("SCRIPT_SYNC 按需拉取 versionId=\(versionId)（\(reason)）", tag: "Task")
        publishState("正在同步脚本 \(versionId)")
    }

    /// 登记脚本包等待；服务端推送分片后校验、落盘、回最终 `SCRIPT_ACK`。
    private func registerScriptWait(
        versionId: Int64,
        scriptCode: String,
        taskType: Int,
        expectedSha256: String?,
        reason: String
    ) {
        guard versionId > 0 else { return }

        let request = MediaDownloader.ScriptRequest(
            versionId: versionId,
            sha256: expectedSha256 ?? "",
            scriptCode: scriptCode,
            taskType: taskType
        )
        media.expectScript(request) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let url):
                let payload = (try? Data(contentsOf: url)) ?? Data()
                // 脚本包临时文件与续传 sidecar 一并清理（安装结果已落 Documents/Scripts）。
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("json"))

                switch self.scripts.install(
                    payload: payload,
                    versionId: versionId,
                    scriptCode: scriptCode,
                    taskType: taskType,
                    expectedSha256: expectedSha256
                ) {
                case .success(let script):
                    self.logger.info(
                        "脚本同步完成 scriptVersionId=\(script.versionId) sha256=\(script.sha256.prefix(12))",
                        tag: "Task"
                    )
                    self.publishState("脚本 \(versionId) 已安装")
                    self.sendScriptAck(
                        versionId: versionId,
                        scriptCode: scriptCode,
                        ok: true,
                        verified: true,
                        code: nil,
                        message: "脚本安装并校验通过"
                    )
                case .failure(let error):
                    self.logger.error("脚本安装失败：\(error)", tag: "Task")
                    let code = ScriptPackageStore.isHashMismatch(error)
                        ? FailureCodes.scriptHashMismatch
                        : FailureCodes.scriptMissing
                    self.sendScriptAck(
                        versionId: versionId,
                        scriptCode: scriptCode,
                        ok: false,
                        verified: false,
                        code: code,
                        message: "脚本安装失败：\(error)"
                    )
                }

            case .failure(let error):
                self.logger.error("脚本包下载失败（\(reason)）：\(MediaDownloader.describe(error))", tag: "Task")
                self.sendScriptAck(
                    versionId: versionId,
                    scriptCode: scriptCode,
                    ok: false,
                    verified: false,
                    code: FailureCodes.scriptMissing,
                    message: "脚本包下载失败：\(MediaDownloader.describe(error))"
                )
            }
        }
    }

    private func sendScriptAck(
        versionId: Int64,
        scriptCode: String,
        ok: Bool,
        verified: Bool,
        code: String?,
        message: String
    ) {
        socket.send("SCRIPT_ACK", body: .object([
            "scriptVersionId": .int(versionId),
            "scriptCode": .string(scriptCode),
            "ok": .bool(ok),
            "verified": .bool(verified),
            "errorCode": .optional(code),
            "localScripts": scripts.installedJson(),
            "message": .string(message)
        ]))
    }

    private func handleClientLogFetch(_ envelope: Envelope) {
        let fetchId = envelope.body["fetchId"]?.stringValue ?? UUID().uuidString
        let minutes = Int(envelope.body["minutes"]?.intValue ?? 60)
        let exportURL = logger.exportRecentLog(minutes: max(1, minutes))
        let lines = exportURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?
            .split(separator: "\n").count ?? 0

        logger.info("CLIENT_LOG_FETCH：命中 \(lines) 行，已落本地文件 \(exportURL?.lastPathComponent ?? "-")", tag: "Task")

        socket.send("CLIENT_LOG_RESULT", body: .object([
            "fetchId": .string(fetchId),
            "hit": .bool(exportURL != nil),
            "lineCount": .int(Int64(lines)),
            "message": .string("日志已落盘；上传需二进制通道（占位）")
        ]))
    }

    // MARK: - 去重

    private func isRecentlyHandled(_ key: String) -> Bool {
        pruneRecentUnits()
        return recentUnits.contains { $0.key == key }
    }

    private func remember(_ key: String) {
        recentUnits.append(RecentUnit(key: key, at: Date()))
        pruneRecentUnits()
    }

    private func forget(_ key: String) {
        recentUnits.removeAll { $0.key == key }
    }

    private func pruneRecentUnits() {
        let cutoff = Date().addingTimeInterval(-600)
        recentUnits.removeAll { $0.at < cutoff }
        if recentUnits.count > 64 {
            recentUnits.removeFirst(recentUnits.count - 64)
        }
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
            "completedRunsToday": .int(Int64(completedRunsToday)),
            "todayRunSeconds": .int(Int64(dailyRun.todaySeconds))
        ])
        onTaskStateEvent?(payload)
    }
}
