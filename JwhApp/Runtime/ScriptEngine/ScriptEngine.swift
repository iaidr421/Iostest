import Foundation
import JavaScriptCore

/// JavaScriptCore 脚本执行器（方案 §7.1、§7.4、§7.5）。
///
/// 线程模型：独立串行队列 + 专用 `JSContext`，`ctx` 的每次原生调用都在该队列上同步完成。
/// 取消：每次原生调用前检查取消标志（方案 §7.5「纯 JS 死循环」的有损兜底也在此说明：
/// JavaScriptCore 没有可中断接口，真出现死循环只能放弃上下文并判超时）。
final class ScriptEngine {
    struct Outcome {
        var completedRuns: Int
        var workUrl: String?
        var failureCode: String?
        var failureMessage: String?
        var canceled: Bool
        var submitted: Bool
        var evidenceNames: [String]
        var elapsedMs: Int
        /// WDA 调用次数（进 `TASK_RESULT.metrics.wdaCalls`）。
        var wdaCalls: Int
    }

    private let queue = DispatchQueue(label: "com.jwh.emm2.script")
    private let logger: ClientLogger
    private let wda: WdaClient
    private let device: DeviceSnapshot
    private let media: MediaDownloader?
    /// `ctx.account.report` 落地回调（方案 §5.3 `ACCOUNT_STATE`）。
    private let accountReporter: ((AccountStateReport) -> Void)?

    private var bridge: ScriptBridge?
    private var context: JSContext?
    /// 取消请求可能在脚本上下文建立之前到达（例如接单后立刻被服务端取消），先记账再下传。
    private let cancelLock = NSLock()
    private var cancelRequested = false

    init(
        logger: ClientLogger,
        wda: WdaClient,
        device: DeviceSnapshot,
        media: MediaDownloader? = nil,
        accountReporter: ((AccountStateReport) -> Void)? = nil
    ) {
        self.logger = logger
        self.wda = wda
        self.device = device
        self.media = media
        self.accountReporter = accountReporter
    }

    /// 执行一个单元的脚本。
    ///
    /// `scripts` 按求值顺序排列：zip 包里的库文件在前、入口文件最后（同一 JSContext 共享全局）。
    /// 若入口按方案 §7.2 导出了 `run(ctx)`，宿主在求值后调用一次；历史单文件脚本
    /// （直接调用 `ctx.result.success/fail`）不受影响。
    func run(scripts: [String], params: ScriptParams, maxSteps: Int = 3000, completion: @escaping (Outcome) -> Void) {
        queue.async {
            let startedAt = Date()
            let bridge = ScriptBridge(
                params: params,
                wda: self.wda,
                logger: self.logger,
                device: self.device,
                media: self.media,
                accountReporter: self.accountReporter,
                maxSteps: maxSteps
            )
            self.bridge = bridge
            if self.isCancelRequested {
                bridge.cancel()
            }

            let context = JSContext()
            self.context = context

            var exceptionText: String?
            context?.exceptionHandler = { _, exception in
                exceptionText = exception?.toString() ?? "unknown"
            }

            guard let context = context else {
                self.finish(bridge: bridge, startedAt: startedAt, failureCode: "SCRIPT_ERROR", failureMessage: "JSContext 创建失败", completion: completion)
                return
            }

            let nativeCall: @convention(block) (String, String, String) -> String = { namespace, method, argumentsJSON in
                bridge.dispatch(namespace: namespace, method: method, argumentsJSON: argumentsJSON)
            }
            context.setObject(nativeCall, forKeyedSubscript: "__emm2Native" as NSString)
            context.setObject(params.jsonValue.canonicalJSONString, forKeyedSubscript: "__emm2ParamsJson" as NSString)
            context.evaluateScript(ScriptBridge.bootstrapScript)

            if context.objectForKeyedSubscript("ctx")?.isUndefined ?? true {
                self.finish(bridge: bridge, startedAt: startedAt, failureCode: "SCRIPT_ERROR", failureMessage: "ctx 注入失败", completion: completion)
                return
            }

            var result: JSValue?
            for script in scripts {
                result = context.evaluateScript(script)
                if bridge.hasTermination || exceptionText != nil {
                    break
                }
            }

            // 方案 §7.2：入口统一导出 `run(ctx)`，宿主只调用一次；历史脚本自己调 result.* 时不会走到这里。
            if !bridge.hasTermination, exceptionText == nil,
               let entry = context.objectForKeyedSubscript("run"), !entry.isUndefined,
               JSObjectIsFunction(context.jsGlobalContextRef, entry.jsValueRef),
               let ctxValue = context.objectForKeyedSubscript("ctx") {
                result = entry.call(withArguments: [ctxValue])
            }

            switch bridge.termination {
            case .success:
                // 成功：宿主计数 ≥ 1；发布类任务（RequireWorkUrl = 1）必须回传作品链接（方案 §7.4）。
                if bridge.completedRuns < 1 {
                    self.finish(bridge: bridge, startedAt: startedAt, failureCode: FailureCodes.resultInvalid, failureMessage: "success() 前未调用 completeRun()", completion: completion)
                    return
                }
                if params.requireWorkUrl && bridge.workUrl == nil {
                    self.finish(bridge: bridge, startedAt: startedAt, failureCode: FailureCodes.resultInvalid, failureMessage: "发布类任务成功必须通过 setWorkUrl() 回传作品链接", completion: completion)
                    return
                }
                self.finish(bridge: bridge, startedAt: startedAt, failureCode: nil, failureMessage: nil, completion: completion)

            case .failure(let code, let message):
                self.finish(bridge: bridge, startedAt: startedAt, failureCode: code, failureMessage: message, completion: completion)

            case .none:
                if bridge.isCanceled {
                    self.finish(bridge: bridge, startedAt: startedAt, failureCode: "TASK_CANCELED", failureMessage: "任务已取消", completion: completion)
                    return
                }
                if result == nil || exceptionText != nil {
                    let detail = exceptionText ?? "脚本执行异常"
                    self.finish(bridge: bridge, startedAt: startedAt, failureCode: "SCRIPT_ERROR", failureMessage: detail, completion: completion)
                    return
                }
                // 脚本自然结束但没调用 success()/fail()：按未显式声明结果处理。
                self.finish(bridge: bridge, startedAt: startedAt, failureCode: "SCRIPT_ERROR", failureMessage: "脚本结束时未调用 result.success() 或 result.fail()", completion: completion)
            }

            self.context = nil
        }
    }

    /// 取消：只置标志，正在执行的 JS 会在下一次原生调用时抛出 TASK_CANCELED。
    func cancel() {
        cancelLock.lock()
        cancelRequested = true
        cancelLock.unlock()
        bridge?.cancel()
    }

    private var isCancelRequested: Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return cancelRequested
    }

    private func finish(
        bridge: ScriptBridge,
        startedAt: Date,
        failureCode: String?,
        failureMessage: String?,
        completion: @escaping (Outcome) -> Void
    ) {
        let outcome = Outcome(
            completedRuns: bridge.completedRuns,
            workUrl: bridge.workUrl,
            failureCode: failureCode,
            failureMessage: failureMessage,
            canceled: bridge.isCanceled,
            submitted: bridge.submitted,
            evidenceNames: bridge.evidenceNames,
            elapsedMs: Int(Date().timeIntervalSince(startedAt) * 1000),
            wdaCalls: bridge.wdaCalls
        )
        DispatchQueue.main.async {
            completion(outcome)
        }
    }
}
