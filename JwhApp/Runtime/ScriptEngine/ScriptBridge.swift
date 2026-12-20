import Foundation
import Photos

/// `ctx.params` 快照（方案 §7.4）：任务参数只读快照，脚本不得改写。
struct ScriptParams {
    var taskNo: String = ""
    var taskDefinitionNo: String = ""
    var unitIndex: Int = 0
    var taskType: Int = 0
    var targetUrl: String = ""
    var runs: Int = 1
    var params: JSONValue = .object([:])
    var contentId: String = ""
    var startAt: Int64 = 0
    var extra: JSONValue = .object([:])
    /// `ctx.media.list()` 的素材清单（来自 `TASK_ASSIGN.mediaList`）。
    var mediaList: JSONValue = .array([])
    /// 素材清单的结构化版本（下载时使用 `mediaId` / `sha256`）。
    var mediaItems: [TaskUnit.MediaItem] = []
    /// 成功是否必须回传作品链接（发布类任务，方案 §7.4）。
    var requireWorkUrl: Bool = false
    /// `MEDIA_PULL` 需要的任务标识。
    var taskId: Int64 = 0
    var attemptId: Int64 = 0

    var jsonValue: JSONValue {
        .object([
            "taskNo": .string(taskNo),
            "taskDefinitionNo": .string(taskDefinitionNo),
            "unitIndex": .int(Int64(unitIndex)),
            "taskType": .int(Int64(taskType)),
            "targetUrl": .string(targetUrl),
            "runs": .int(Int64(runs)),
            "params": params,
            "contentId": .string(contentId),
            "startAt": .int(startAt),
            "extra": extra
        ])
    }

    /// 由下发单元构造脚本上下文（`ctx.params` 只读，`targetUrl`/`runs` 不得改写）。
    static func make(from unit: TaskUnit, startAt: Int64 = 0) -> ScriptParams {
        ScriptParams(
            taskNo: unit.taskNo,
            taskDefinitionNo: unit.taskDefinitionNo,
            unitIndex: unit.unitIndex,
            taskType: unit.taskType,
            targetUrl: unit.targetUrl,
            runs: unit.runs,
            params: unit.params,
            contentId: unit.params["contentId"]?.stringValue ?? "",
            startAt: startAt == 0 ? Envelope.nowMilliseconds() : startAt,
            mediaList: .array(unit.mediaList.map { $0.jsonValue }),
            mediaItems: unit.mediaList,
            requireWorkUrl: unit.requiresWorkUrl,
            taskId: unit.taskId,
            attemptId: unit.attemptId
        )
    }
}

/// `ctx` 能力对象的原生侧实现（方案 §7.4 脚本 API）。
///
/// 约定：原生方法统一返回 `{"ok":true,"value":...}` 或 `{"ok":false,"code":...,"message":...}`，
/// JS 侧由 `bootstrapScript` 里的门面函数解析并抛异常。
/// **尚未实现的能力一律显式返回失败码**，不返回假的成功结果。
final class ScriptBridge {
    enum Termination {
        case none
        case success
        case failure(code: String, message: String)
    }

    /// JS 门面（与 §7.4 方法签名一一对应）。
    static let bootstrapScript = """
    (function (global) {
      var call = function (ns, method, args) {
        var raw = __emm2Native(ns, method, JSON.stringify(args || {}));
        var res;
        try { res = JSON.parse(raw); } catch (e) { throw new Error('SCRIPT_ERROR: 桥接返回值无法解析'); }
        if (res && res.ok) { return res.value === undefined ? null : res.value; }
        var error = new Error((res && res.code ? res.code : 'SCRIPT_ERROR') + ': ' + (res && res.message ? res.message : ''));
        error.code = (res && res.code) || 'SCRIPT_ERROR';
        error.terminate = (res && res.terminate) || null;
        throw error;
      };

      var deepFreeze = function (value) {
        if (value && typeof value === 'object') {
          Object.keys(value).forEach(function (key) { deepFreeze(value[key]); });
          Object.freeze(value);
        }
        return value;
      };

      var ctx = {};
      ctx.params = deepFreeze(JSON.parse(__emm2ParamsJson));

      ctx.log = {
        debug: function (msg) { call('log', 'debug', { msg: String(msg) }); },
        info: function (msg) { call('log', 'info', { msg: String(msg) }); },
        warn: function (msg) { call('log', 'warn', { msg: String(msg) }); },
        error: function (msg) { call('log', 'error', { msg: String(msg) }); }
      };

      ctx.sleep = function (ms) { call('sleep', 'sleep', { ms: Number(ms) || 0 }); };
      ctx.random = function (min, max) { return call('random', 'random', { min: Number(min), max: Number(max) }); };
      ctx.assert = function (cond, code, msg) {
        call('assert', 'assert', { cond: !!cond, code: String(code || 'SCRIPT_ERROR'), msg: String(msg || '') });
      };
      ctx.fail = function (code, msg) {
        call('fail', 'fail', { code: String(code || 'SCRIPT_ERROR'), msg: String(msg || '') });
      };
      ctx.checkCanceled = function () { call('checkCanceled', 'checkCanceled', {}); };

      ctx.device = {
        info: function () { return call('device', 'info', {}); }
      };

      ctx.app = {
        launch: function (bundleId) { call('app', 'launch', { bundleId: String(bundleId) }); },
        openUrl: function (url) { call('app', 'openUrl', { url: String(url) }); },
        activate: function (bundleId) { call('app', 'activate', { bundleId: String(bundleId) }); }
      };

      ctx.ui = {
        isReady: function () { return call('ui', 'isReady', {}); },
        source: function () { return call('ui', 'source', {}); },
        find: function (selector) { return call('ui', 'find', { selector: selector }); },
        exists: function (selector) { return call('ui', 'exists', { selector: selector }); },
        waitFor: function (selector, timeoutMs) { return call('ui', 'waitFor', { selector: selector, timeoutMs: timeoutMs }); },
        tap: function (selector) { call('ui', 'tap', { selector: selector }); },
        tapAt: function (point) { call('ui', 'tapAt', { point: point }); },
        swipe: function (options) { call('ui', 'swipe', { options: options }); },
        swipeUp: function (options) { call('ui', 'swipeUp', { options: options }); },
        swipeDown: function (options) { call('ui', 'swipeDown', { options: options }); },
        swipeLeft: function (options) { call('ui', 'swipeLeft', { options: options }); },
        swipeRight: function (options) { call('ui', 'swipeRight', { options: options }); },
        type: function (selector, text) { call('ui', 'type', { selector: selector, text: String(text) }); },
        pressHome: function () { call('ui', 'pressHome', {}); },
        screenshot: function (name) { return call('ui', 'screenshot', { name: String(name || '') }); },
        getClipboard: function () { return call('ui', 'getClipboard', {}); },
        pickFromAlbum: function (count) { call('ui', 'pickFromAlbum', { count: Number(count) || 1 }); }
      };

      ctx.media = {
        list: function () { return call('media', 'list', {}); },
        fetch: function (url, localPath) {
          var args = { url: String(url) };
          if (localPath !== undefined && localPath !== null && String(localPath) !== '') {
            args.localPath = String(localPath);
          }
          return call('media', 'fetch', args);
        },
        release: function () { call('media', 'release', {}); },
        ensureLocal: function () { call('media', 'ensureLocal', {}); },
        importToPhotos: function () { call('media', 'importToPhotos', {}); }
      };

      ctx.photos = {
        permission: function () { return call('photos', 'permission', {}); }
      };

      ctx.result = {
        completeRun: function () { call('result', 'completeRun', {}); },
        markSubmitted: function () { call('result', 'markSubmitted', {}); },
        setWorkUrl: function (url) { call('result', 'setWorkUrl', { url: String(url) }); },
        addEvidence: function (name) { call('result', 'addEvidence', { name: String(name) }); },
        success: function () { call('result', 'success', {}); },
        fail: function (code, msg) { call('result', 'fail', { code: String(code || 'SCRIPT_ERROR'), msg: String(msg || '') }); }
      };

      // 兼容别名（方案 §7.4：ctx.wda / ctx.task 仅保留到下一个大版本）
      ctx.wda = {
        launch: ctx.app.launch,
        activate: ctx.app.activate,
        source: ctx.ui.source,
        find: ctx.ui.find,
        waitFor: ctx.ui.waitFor,
        tapElement: ctx.ui.tap,
        tap: function (point) { ctx.ui.tapAt(point); },
        swipe: ctx.ui.swipe,
        typeText: function (text) { ctx.ui.type({}, text); },
        pressHome: ctx.ui.pressHome,
        screenshot: ctx.ui.screenshot,
        getClipboard: ctx.ui.getClipboard
      };
      ctx.task = ctx.params;

      global.ctx = ctx;
    })(this);
    """

    private let params: ScriptParams
    private let wda: WdaClient
    private let logger: ClientLogger
    private let device: DeviceSnapshot
    /// 素材下载通道；为 nil 时 `ctx.media.fetch/ensureLocal` 仍回 `MEDIA_NOT_READY`。
    private let media: MediaDownloader?
    private let maxSteps: Int
    private let logRingLimit = 500

    private var stepCount = 0
    private var wdaCallCount = 0
    private var logRing: [String] = []
    private let lock = NSLock()
    private var canceled = false

    /// 本次执行的 WDA 调用次数（进 `TASK_RESULT.metrics.wdaCalls`）。
    var wdaCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return wdaCallCount
    }

    private(set) var termination: Termination = .none
    private(set) var completedRuns = 0
    private(set) var workUrl: String?
    private(set) var submitted = false
    private(set) var evidenceNames: [String] = []

    init(params: ScriptParams, wda: WdaClient, logger: ClientLogger, device: DeviceSnapshot, media: MediaDownloader?, maxSteps: Int = 3000) {
        self.params = params
        self.wda = wda
        self.logger = logger
        self.device = device
        self.media = media
        self.maxSteps = maxSteps
    }

    var isCanceled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return canceled
    }

    func cancel() {
        lock.lock()
        canceled = true
        lock.unlock()
    }

    // MARK: - 分发

    /// 由 JS 门面调用的同步入口，返回 JSON 字符串。
    func dispatch(namespace: String, method: String, argumentsJSON: String) -> String {
        if isCanceled {
            return ScriptBridge.failure(code: "TASK_CANCELED", message: "任务已取消")
        }

        stepCount += 1
        if stepCount > maxSteps {
            return ScriptBridge.failure(code: "SCRIPT_ERROR", message: "超过步数上限 \(maxSteps)")
        }

        let arguments = JSONValue.parse(argumentsJSON) ?? .object([:])

        switch "\(namespace).\(method)" {
        // MARK: log
        case "log.debug", "log.info", "log.warn", "log.error":
            let message = arguments["msg"]?.stringValue ?? ""
            appendLog(method: method, message: message)
            return ScriptBridge.success(.null)

        // MARK: 基础
        case "sleep.sleep":
            let ms = Int(arguments["ms"]?.intValue ?? 0)
            sleepInterruptible(milliseconds: max(0, min(ms, 30_000)))
            return isCanceled
                ? ScriptBridge.failure(code: "TASK_CANCELED", message: "任务已取消")
                : ScriptBridge.success(.null)

        case "random.random":
            let minValue = arguments["min"]?.intValue ?? 0
            let maxValue = arguments["max"]?.intValue ?? minValue
            let lower = Swift.min(minValue, maxValue)
            let upper = Swift.max(minValue, maxValue)
            return ScriptBridge.success(.int(Int64.random(in: lower...upper)))

        case "assert.assert":
            let condition = arguments["cond"]?.boolValue ?? false
            if condition {
                return ScriptBridge.success(.null)
            }
            let code = FailureCodes.normalizeScriptCode(arguments["code"]?.stringValue ?? "ASSERTION_FAILED")
            let message = arguments["msg"]?.stringValue ?? "断言失败"
            return ScriptBridge.failure(code: code, message: message)

        case "fail.fail":
            let code = FailureCodes.normalizeScriptCode(arguments["code"]?.stringValue ?? "SCRIPT_ERROR")
            let message = arguments["msg"]?.stringValue ?? "脚本主动失败"
            termination = .failure(code: code, message: message)
            return ScriptBridge.failure(code: code, message: message)

        case "checkCanceled.checkCanceled":
            return isCanceled
                ? ScriptBridge.failure(code: "TASK_CANCELED", message: "任务已取消")
                : ScriptBridge.success(.null)

        // MARK: device
        case "device.info":
            return ScriptBridge.success(.object([
                "platform": .int(Int64(AppConfig.platform)),
                "model": .string(device.model),
                "osVersion": .string(device.osVersion),
                "screen": device.screenJSON,
                "wdaReady": .bool(wda.isReady),
                "batteryLevel": .int(Int64(device.batteryLevel)),
                "charging": .bool(device.isCharging)
            ]))

        // MARK: app
        case "app.launch", "app.activate":
            let bundleId = arguments["bundleId"]?.stringValue ?? ""
            guard !bundleId.isEmpty else {
                return ScriptBridge.failure(code: "APP_LAUNCH_FAILED", message: "bundleId 为空")
            }
            return runWdaSync { completion in
                if method == "launch" {
                    self.wda.launch(bundleId: bundleId, completion: completion)
                } else {
                    self.wda.activate(bundleId: bundleId, completion: completion)
                }
            }

        case "app.openUrl":
            // 占位：WDA 没有「按 URL 打开」的稳定接口，需在真机上用 deep link 方案验证（方案 §7.6）。
            return ScriptBridge.failure(code: "APP_LAUNCH_FAILED", message: "openUrl 尚未实现（占位）")

        // MARK: ui
        case "ui.isReady":
            noteWdaCall()
            return ScriptBridge.success(.bool(wda.probeStatusSync().ready))

        case "ui.source":
            noteWdaCall()
            let result = wda.sourceSync()
            switch result {
            case .success(let xml):
                return ScriptBridge.success(.string(xml))
            case .failure(let error):
                return ScriptBridge.failure(code: WdaClient.failureCode(for: error), message: WdaClient.describe(error))
            }

        case "ui.find", "ui.exists", "ui.waitFor", "ui.tap", "ui.type":
            // 元素定位需要在原生侧解析控件树（方案 §7.4.1），本骨架尚未实现。
            if method == "exists" {
                return ScriptBridge.success(.bool(false))
            }
            return ScriptBridge.failure(code: "UI_ELEMENT_NOT_FOUND", message: "控件定位未实现（占位）")

        case "ui.tapAt":
            let point = arguments["point"]
            let x = point?["x"]?.doubleValue ?? 0.5
            let y = point?["y"]?.doubleValue ?? 0.5
            return runWdaSync { completion in
                self.wda.tap(x: x, y: y, completion: completion)
            }

        case "ui.swipe", "ui.swipeUp", "ui.swipeDown", "ui.swipeLeft", "ui.swipeRight":
            let options = arguments["options"]
            let direction = String(method.dropFirst("swipe".count)).lowercased()
            let geometry = ScriptBridge.swipeGeometry(direction: direction, options: options)
            return runWdaSync { completion in
                self.wda.swipe(
                    fromX: geometry.from.x,
                    fromY: geometry.from.y,
                    toX: geometry.to.x,
                    toY: geometry.to.y,
                    durationMs: geometry.durationMs,
                    completion: completion
                )
            }

        case "ui.pressHome":
            return runWdaSync { completion in
                self.wda.pressHome(completion: completion)
            }

        case "ui.screenshot":
            noteWdaCall()
            let result = wda.requestSync(path: "/screenshot", method: "GET", body: nil, timeout: 30)
            switch result {
            case .failure(let error):
                return ScriptBridge.failure(code: WdaClient.failureCode(for: error), message: WdaClient.describe(error))
            case .success(let value):
                guard let base64 = value["value"]?.stringValue, let data = Data(base64Encoded: base64) else {
                    return ScriptBridge.failure(code: "SCRIPT_ERROR", message: "截图解码失败")
                }
                let name = arguments["name"]?.stringValue ?? "shot"
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(name)-\(Int(Date().timeIntervalSince1970)).png")
                do {
                    try data.write(to: url)
                    return ScriptBridge.success(.string(url.path))
                } catch {
                    return ScriptBridge.failure(code: "SCRIPT_ERROR", message: "截图落盘失败：\(error)")
                }
            }

        case "ui.getClipboard":
            noteWdaCall()
            let result = wda.requestSync(path: "/wda/getPasteboard", method: "GET", body: nil, timeout: 10)
            switch result {
            case .success(let value):
                return ScriptBridge.success(.string(value["value"]?.stringValue ?? ""))
            case .failure(let error):
                return ScriptBridge.failure(code: WdaClient.failureCode(for: error), message: WdaClient.describe(error))
            }

        case "ui.pickFromAlbum":
            // 占位：需要在相册里按顺序勾选前 N 张，依赖具体系统界面，待真机回归（方案 §7.4）。
            return ScriptBridge.failure(code: "UI_STATE_UNEXPECTED", message: "相册勾选未实现（占位）")

        // MARK: media / photos
        case "media.list":
            return ScriptBridge.success(params.mediaList)

        case "media.ensureLocal":
            guard let downloader = media else {
                return ScriptBridge.failure(code: FailureCodes.mediaNotReady, message: "素材下载通道未接入（MEDIA_NOT_READY）")
            }
            guard !params.mediaItems.isEmpty else {
                return ScriptBridge.success(.array([]))
            }
            switch downloader.ensureLocalSync(media: params.mediaItems, taskId: params.taskId, attemptId: params.attemptId) {
            case .success(_):
                // 方案 §7.4：`ensureLocal()` 返回 void，失败抛 `MEDIA_NOT_READY`。
                return ScriptBridge.success(.null)
            case .failure(let error):
                return ScriptBridge.failure(code: ScriptBridge.failureCode(for: error), message: MediaDownloader.describe(error))
            }

        case "media.fetch":
            guard let downloader = media else {
                return ScriptBridge.failure(code: FailureCodes.mediaNotReady, message: "素材下载通道未接入（MEDIA_NOT_READY）")
            }
            let target = arguments["url"]?.stringValue ?? ""
            guard let item = params.mediaItems.first(where: { ScriptBridge.matches(media: $0, target: target) }) else {
                return ScriptBridge.failure(code: FailureCodes.mediaNotReady, message: "url 不对应任何下发素材：\(target)")
            }
            switch downloader.downloadSync(media: item, taskId: params.taskId, attemptId: params.attemptId) {
            case .failure(let error):
                return ScriptBridge.failure(code: ScriptBridge.failureCode(for: error), message: MediaDownloader.describe(error))
            case .success(let cachedURL):
                let localPath = arguments["localPath"]?.stringValue ?? ""
                guard !localPath.isEmpty else {
                    return ScriptBridge.success(.string(cachedURL.path))
                }
                let destination = URL(fileURLWithPath: localPath)
                do {
                    try FileManager.default.createDirectory(
                        at: destination.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    if FileManager.default.fileExists(atPath: destination.path) {
                        try FileManager.default.removeItem(at: destination)
                    }
                    try FileManager.default.copyItem(at: cachedURL, to: destination)
                    return ScriptBridge.success(.string(destination.path))
                } catch {
                    return ScriptBridge.failure(code: FailureCodes.mediaNotReady, message: "素材落盘失败：\(error.localizedDescription)")
                }
            }

        case "media.release":
            // 缓存由 MediaDownloader 统一治理（TTL 7 天 / 2 GB），脚本无需显式释放。
            return ScriptBridge.success(.null)
        case "media.importToPhotos":
            return ScriptBridge.failure(code: "MEDIA_IMPORT_FAILED", message: "写入相册未实现（占位）")

        case "photos.permission":
            return ScriptBridge.success(.string(ScriptBridge.photoPermissionText()))

        // MARK: result
        case "result.completeRun":
            // 宿主计数原语（方案 §7.4）：幂等封顶 plannedRuns，脚本无法伪造次数。
            if completedRuns < params.runs {
                completedRuns += 1
            }
            return ScriptBridge.success(.int(Int64(completedRuns)))

        case "result.markSubmitted":
            submitted = true
            return ScriptBridge.success(.null)

        case "result.setWorkUrl":
            let url = arguments["url"]?.stringValue ?? ""
            guard ScriptBridge.isValidWorkUrl(url) else {
                return ScriptBridge.failure(code: FailureCodes.scriptError, message: "作品链接必须是 http(s) URL，收到：\(url)")
            }
            workUrl = url
            return ScriptBridge.success(.null)

        case "result.addEvidence":
            if let name = arguments["name"]?.stringValue, !name.isEmpty {
                evidenceNames.append(name)
            }
            return ScriptBridge.success(.null)

        case "result.success":
            termination = .success
            return ScriptBridge.failure(code: "TASK_FINISHED", message: "脚本结束（success）")

        case "result.fail":
            let code = FailureCodes.normalizeScriptCode(arguments["code"]?.stringValue ?? "SCRIPT_ERROR")
            let message = arguments["msg"]?.stringValue ?? "脚本主动失败"
            termination = .failure(code: code, message: message)
            return ScriptBridge.failure(code: code, message: message)

        default:
            return ScriptBridge.failure(code: FailureCodes.scriptError, message: "未支持的 API：\(namespace).\(method)")
        }
    }

    // MARK: - 工具

    private func appendLog(method: String, message: String) {
        let line = "[\(method)] \(message)"
        if logRing.count >= logRingLimit {
            logRing.removeFirst()
        }
        logRing.append(line)

        switch method {
        case "debug":
            logger.debug(message, tag: "Script")
        case "warn":
            logger.warn(message, tag: "Script")
        case "error":
            logger.error(message, tag: "Script")
        default:
            logger.info(message, tag: "Script")
        }
    }

    private func sleepInterruptible(milliseconds: Int) {
        var remaining = milliseconds
        while remaining > 0 && !isCanceled {
            let slice = Swift.min(remaining, 100)
            Thread.sleep(forTimeInterval: Double(slice) / 1000.0)
            remaining -= slice
        }
    }

    private func runWdaSync(_ operation: (@escaping (Result<Void, WdaClient.WdaError>) -> Void) -> Void) -> String {
        noteWdaCall()
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<Void, WdaClient.WdaError> = .failure(.timeout)
        operation { result in
            outcome = result
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + AppConfig.wdaRequestTimeout) == .timedOut {
            return ScriptBridge.failure(code: "WDA_TIMEOUT", message: "WDA 操作超时")
        }
        switch outcome {
        case .success:
            return ScriptBridge.success(.null)
        case .failure(let error):
            return ScriptBridge.failure(code: WdaClient.failureCode(for: error), message: WdaClient.describe(error))
        }
    }

    private static func swipeGeometry(direction: String, options: JSONValue?) -> (from: (x: Double, y: Double), to: (x: Double, y: Double), durationMs: Int) {
        // 归一化坐标（0–1），默认随机化在 300–600ms 内取时长（方案 §7.4 交互随机化）。
        let randomize = options?["randomize"]?.boolValue ?? true
        let duration: Int
        if let explicit = options?["durationMs"]?.intValue {
            duration = Int(explicit)
        } else {
            duration = randomize ? Int.random(in: 300...600) : 400
        }

        let from = options?["from"]
        let to = options?["to"]
        if let fromX = from?["rx"]?.doubleValue, let fromY = from?["ry"]?.doubleValue,
           let toX = to?["rx"]?.doubleValue, let toY = to?["ry"]?.doubleValue {
            return ((fromX, fromY), (toX, toY), duration)
        }

        switch direction {
        case "left":
            return ((0.8, 0.5), (0.2, 0.5), duration)
        case "right":
            return ((0.2, 0.5), (0.8, 0.5), duration)
        case "down":
            return ((0.5, 0.3), (0.5, 0.8), duration)
        default:
            return ((0.5, 0.8), (0.5, 0.3), duration)
        }
    }

    private func noteWdaCall() {
        lock.lock()
        wdaCallCount += 1
        lock.unlock()
    }

    /// 作品链接只接受 http(s)（`workUrl` 会被服务端直接落库并展示）。
    static func isValidWorkUrl(_ value: String) -> Bool {
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "http" || scheme == "https") && (url.host?.isEmpty == false)
    }

    /// `ctx.media.fetch(url)` 的匹配口径：支持 sha256、`mediaId` 文本，或 URL 路径尾部为 `mediaId`。
    static func matches(media item: TaskUnit.MediaItem, target: String) -> Bool {
        guard !target.isEmpty else { return false }
        if !item.sha256.isEmpty && target.lowercased() == item.sha256.lowercased() {
            return true
        }
        let mediaIdText = String(item.mediaId)
        return target == mediaIdText || target.hasSuffix("/\(mediaIdText)") || target.hasSuffix(mediaIdText)
    }

    /// 下载失败 → 脚本可见失败码：网络/传输类用 `NETWORK_ERROR`，素材本身问题用 `MEDIA_NOT_READY`。
    static func failureCode(for error: MediaDownloader.DownloadError) -> String {
        switch error {
        case .timeout, .notConnected, .rejected:
            return FailureCodes.networkError
        case .hashMismatch, .writeFailed, .tooLarge:
            return FailureCodes.mediaNotReady
        }
    }

    private static func photoPermissionText() -> String {
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited:
            return "authorized"
        case .denied, .restricted:
            return "denied"
        case .notDetermined:
            return "notDetermined"
        @unknown default:
            return "notDetermined"
        }
    }

    static func success(_ value: JSONValue) -> String {
        JSONValue.object(["ok": .bool(true), "value": value]).canonicalJSONString
    }

    static func failure(code: String, message: String) -> String {
        JSONValue.object([
            "ok": .bool(false),
            "code": .string(code),
            "message": .string(message)
        ]).canonicalJSONString
    }
}
