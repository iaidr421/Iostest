import Foundation

/// `TASK_RESULT` 的 `metrics`（附录 B.2/B.3）。
///
/// `evidenceIssues` 是本客户端追加的附加状态位：证据采集/上传失败时只记录
/// `SOURCE_CAPTURE_FAILED` / `EVIDENCE_UPLOAD_FAILED`，**不覆盖脚本上报的业务失败码**
/// （方案 §7.4、§7.7）。
public struct TaskResultMetrics: Equatable {
    public var durationSec: Int
    public var wdaCalls: Int
    public var retries: Int
    public var evidenceIssues: [String]

    public init(durationSec: Int, wdaCalls: Int, retries: Int = 0, evidenceIssues: [String] = []) {
        self.durationSec = durationSec
        self.wdaCalls = wdaCalls
        self.retries = retries
        self.evidenceIssues = evidenceIssues
    }

    public var jsonValue: JSONValue {
        var pairs: [String: JSONValue] = [
            "durationSec": .int(Int64(durationSec)),
            "wdaCalls": .int(Int64(wdaCalls)),
            "retries": .int(Int64(retries))
        ]
        if !evidenceIssues.isEmpty {
            pairs["evidenceIssues"] = .array(evidenceIssues.map { .string($0) })
        }
        return .object(pairs)
    }
}

/// 失败证据的引用（方案 §5.11、附录 B.3）：客户端只上报 `transferId`，
/// 服务端转存 OBS 后回填 `MediaAsset.MediaId`；本端把服务端回的 `mediaId` 一并带上。
public struct TaskResultEvidence: Equatable {
    public var screenshotTransferIds: [String]
    public var sourceTransferId: String?
    public var logTransferId: String?
    public var screenshotMediaId: Int64?
    public var sourceMediaId: Int64?
    public var logMediaId: Int64?

    public init(
        screenshotTransferIds: [String] = [],
        sourceTransferId: String? = nil,
        logTransferId: String? = nil,
        screenshotMediaId: Int64? = nil,
        sourceMediaId: Int64? = nil,
        logMediaId: Int64? = nil
    ) {
        self.screenshotTransferIds = screenshotTransferIds
        self.sourceTransferId = sourceTransferId
        self.logTransferId = logTransferId
        self.screenshotMediaId = screenshotMediaId
        self.sourceMediaId = sourceMediaId
        self.logMediaId = logMediaId
    }

    /// 是否至少有一件证据成功上传。
    public var isEmpty: Bool {
        screenshotTransferIds.isEmpty && sourceTransferId == nil && logTransferId == nil
    }

    public var jsonValue: JSONValue {
        .object([
            "screenshotTransferIds": .array(screenshotTransferIds.map { .string($0) }),
            "sourceTransferId": .optional(sourceTransferId),
            "logTransferId": .optional(logTransferId)
        ])
    }

    public var mediaIdsJsonValue: JSONValue {
        .object([
            "screenshot": .optional(screenshotMediaId),
            "source": .optional(sourceMediaId),
            "log": .optional(logMediaId)
        ])
    }
}

/// 组装 `TASK_RESULT` 的 `body`（附录 B.2 成功 / B.3 失败）。
///
/// 字段名与顺序无关（服务端按名解析），但字段集合必须与附录一致：
/// `taskId`、`attemptId`、`plannedRuns`、`completedRuns`、`success`、`workUrl`、
/// `failCode`、`failReason`、`phase`、`metrics`、`clientFinishedAt`，
/// 失败另带 `evidence` 与 `evidenceMediaIds`。
public enum TaskResultBuilder {
    /// 成功：只报完成状态，不带证据（方案 §7.4）。
    public static func successBody(
        unit: TaskUnit,
        completedRuns: Int,
        workUrl: String?,
        metrics: TaskResultMetrics,
        clientFinishedAt: Int64
    ) -> JSONValue {
        .object([
            "taskId": .int(unit.taskId),
            "attemptId": .int(unit.attemptId),
            "plannedRuns": .int(Int64(unit.runs)),
            "completedRuns": .int(Int64(clamp(completedRuns: completedRuns, plannedRuns: unit.runs))),
            "success": .bool(true),
            "workUrl": .optional(workUrl),
            "failCode": .null,
            "failReason": .null,
            "phase": .string(phase(success: true, submitted: true)),
            "metrics": metrics.jsonValue,
            "clientFinishedAt": .int(clientFinishedAt)
        ])
    }

    /// 失败：带失败码、阶段与证据引用；证据为空时省略 `evidence`/`evidenceMediaIds`。
    public static func failureBody(
        unit: TaskUnit,
        completedRuns: Int,
        failCode: String,
        failReason: String?,
        phase phaseText: String,
        metrics: TaskResultMetrics,
        evidence: TaskResultEvidence?,
        clientFinishedAt: Int64
    ) -> JSONValue {
        var pairs: [String: JSONValue] = [
            "taskId": .int(unit.taskId),
            "attemptId": .int(unit.attemptId),
            "plannedRuns": .int(Int64(unit.runs)),
            "completedRuns": .int(Int64(clamp(completedRuns: completedRuns, plannedRuns: unit.runs))),
            "success": .bool(false),
            "workUrl": .null,
            "failCode": .string(failCode),
            "failReason": .optional(failReason),
            "phase": .string(phaseText),
            "metrics": metrics.jsonValue,
            "clientFinishedAt": .int(clientFinishedAt)
        ]

        if let evidence = evidence, !evidence.isEmpty {
            pairs["evidence"] = evidence.jsonValue
            pairs["evidenceMediaIds"] = evidence.mediaIdsJsonValue
        }

        return .object(pairs)
    }

    /// `phase` 取值：成功固定 `finished`；失败按是否已点击发布区分
    /// `submitted`（结果未知）/ `running`（附录 B.3、`TaskAttempt.Phase`）。
    public static func phase(success: Bool, submitted: Bool) -> String {
        if success { return "finished" }
        return submitted ? "submitted" : "running"
    }

    /// `completedRuns` 不得超过 `plannedRuns`（方案 §5.10 `RESULT_INVALID`）。
    public static func clamp(completedRuns: Int, plannedRuns: Int) -> Int {
        min(max(0, completedRuns), max(0, plannedRuns))
    }
}
