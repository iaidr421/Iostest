import Foundation

/// `TASK_ASSIGN` / `TASK_PULL` 下发的**单执行单元**（方案 §5.3、§7.5 第 1 步、附录 B.1）。
///
/// 报文里没有 `units` 数组，也不含脚本正文：脚本正文按 `scriptVersionId` 从本地缓存取。
public struct TaskUnit: Equatable {
    /// 素材清单项（附录 B.1 的 `mediaList` 元素）。素材正文走 `MEDIA_PULL`，报文只带标识与校验值。
    public struct MediaItem: Equatable {
        public var mediaId: Int64
        public var sha256: String
        public var sizeBytes: Int64
        public var mime: String

        public init(mediaId: Int64, sha256: String, sizeBytes: Int64, mime: String) {
            self.mediaId = mediaId
            self.sha256 = sha256
            self.sizeBytes = sizeBytes
            self.mime = mime
        }

        /// 注入 `ctx.media.list()` 的结构（方案 §7.4：序号、类型、尺寸）。
        public var jsonValue: JSONValue {
            .object([
                "mediaId": .int(mediaId),
                "sha256": .string(sha256),
                "sizeBytes": .int(sizeBytes),
                "mime": .string(mime)
            ])
        }
    }

    public enum ParseError: Error, Equatable {
        /// 缺少 `taskId` / `attemptId`。
        case missingIdentity
        /// `runs` 非法（必须 ≥ 1）。
        case invalidRuns(Int)
        /// `runs` 超过 `limits.maxRuns`（方案 §7.4：≤ 120）。
        case tooManyRuns(Int)
        /// 缺 `scriptVersionId` 或 `scriptCode`（方案 §7.5 第 1 步：回 `SCRIPT_MISSING`）。
        case missingScript
    }

    /// 单元内循环次数上限（方案 §7.4：`PerClientRuns ≤ 120`）。
    public static let maxRunsPerUnit = 120
    /// 发布类任务类型（附录 A `TaskType`：100 抖音图文 / 110 抖音视频 / 120 小红书图文）。
    /// 这些类型成功时必须回传 `workUrl`（方案 §7.4、§7.7）。
    public static let publishTaskTypes: Set<Int> = [100, 110, 120]

    public var taskId: Int64
    public var attemptId: Int64
    public var attemptNo: Int
    public var taskNo: String
    public var taskDefinitionNo: String
    public var unitIndex: Int
    public var taskType: Int
    public var runs: Int
    /// 单元执行超时（秒），服务端按 §6.5 公式下发；缺省按 `runs × 60 + 180` 兜底。
    public var timeoutSec: Int
    public var deadline: Int64?
    public var scriptVersionId: Int64
    public var scriptCode: String
    public var packageSha256: String
    public var targetUrl: String
    public var mediaList: [MediaItem]
    /// 业务参数（对应 `ctx.params.params`，只含 `paramsSchema` 声明字段）。
    public var params: JSONValue
    public var accountId: String?
    /// 成功是否必须回传作品链接。
    public var requiresWorkUrl: Bool

    public init(
        taskId: Int64,
        attemptId: Int64,
        attemptNo: Int,
        taskNo: String,
        taskDefinitionNo: String,
        unitIndex: Int,
        taskType: Int,
        runs: Int,
        timeoutSec: Int,
        deadline: Int64?,
        scriptVersionId: Int64,
        scriptCode: String,
        packageSha256: String,
        targetUrl: String,
        mediaList: [MediaItem],
        params: JSONValue,
        accountId: String?,
        requiresWorkUrl: Bool
    ) {
        self.taskId = taskId
        self.attemptId = attemptId
        self.attemptNo = attemptNo
        self.taskNo = taskNo
        self.taskDefinitionNo = taskDefinitionNo
        self.unitIndex = unitIndex
        self.taskType = taskType
        self.runs = runs
        self.timeoutSec = timeoutSec
        self.deadline = deadline
        self.scriptVersionId = scriptVersionId
        self.scriptCode = scriptCode
        self.packageSha256 = packageSha256
        self.targetUrl = targetUrl
        self.mediaList = mediaList
        self.params = params
        self.accountId = accountId
        self.requiresWorkUrl = requiresWorkUrl
    }

    /// 幂等键：同一单元的重复下发（`TASK_PULL` 应答 + 推送）只处理一次。
    public var unitKey: String {
        "\(taskId):\(attemptId)"
    }

    /// 解析 `TASK_ASSIGN` / `TASK_PULL` 的 `body`。
    public static func parse(_ body: JSONValue) -> Result<TaskUnit, ParseError> {
        guard let taskId = body["taskId"]?.intValue, taskId > 0,
              let attemptId = body["attemptId"]?.intValue, attemptId > 0 else {
            return .failure(.missingIdentity)
        }

        let runs = Int(body["runs"]?.intValue ?? 1)
        guard runs >= 1 else { return .failure(.invalidRuns(runs)) }
        guard runs <= maxRunsPerUnit else { return .failure(.tooManyRuns(runs)) }

        guard let scriptVersionId = body["scriptVersionId"]?.intValue, scriptVersionId > 0,
              let scriptCode = body["scriptCode"]?.stringValue, !scriptCode.isEmpty else {
            return .failure(.missingScript)
        }

        let taskType = Int(body["taskType"]?.intValue ?? 0)
        let mediaList = (body["mediaList"]?.arrayValue ?? []).compactMap { item -> MediaItem? in
            guard let mediaId = item["mediaId"]?.intValue else { return nil }
            return MediaItem(
                mediaId: mediaId,
                sha256: item["sha256"]?.stringValue ?? "",
                sizeBytes: item["sizeBytes"]?.intValue ?? 0,
                mime: item["mime"]?.stringValue ?? ""
            )
        }

        let timeoutSec = Int(body["timeoutSec"]?.intValue ?? Int64(runs * 60 + 180))
        let requiresWorkUrl = body["requireWorkUrl"]?.boolValue
            ?? publishTaskTypes.contains(taskType)

        return .success(TaskUnit(
            taskId: taskId,
            attemptId: attemptId,
            attemptNo: Int(body["attemptNo"]?.intValue ?? 1),
            taskNo: body["taskNo"]?.stringValue ?? "",
            taskDefinitionNo: body["taskDefinitionNo"]?.stringValue ?? "",
            unitIndex: Int(body["unitIndex"]?.intValue ?? 0),
            taskType: taskType,
            runs: runs,
            timeoutSec: max(30, timeoutSec),
            deadline: body["deadline"]?.intValue,
            scriptVersionId: scriptVersionId,
            scriptCode: scriptCode,
            packageSha256: body["packageSha256"]?.stringValue ?? "",
            targetUrl: body["targetUrl"]?.stringValue ?? "",
            mediaList: mediaList,
            params: body["params"] ?? .object([:]),
            accountId: body["accountId"]?.stringValue,
            requiresWorkUrl: requiresWorkUrl
        ))
    }
}
