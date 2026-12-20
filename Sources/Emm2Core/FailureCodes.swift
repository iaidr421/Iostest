import Foundation

/// 失败码枚举（方案 §7.7、§7.7.1、§5.10）。
///
/// 两类码严格分开：
/// - 脚本可主动上报的码（`ctx.fail` / `ctx.assert`）只有 §7.7.1 第一组；
/// - 平台/宿主专用码（`TASK_TIMEOUT`、`SCRIPT_MISSING` 等）脚本不得上报，
///   脚本误用时按 `SCRIPT_ERROR` 记录（方案 §7.7：枚举外的码一律按 `SCRIPT_ERROR`）。
public enum FailureCodes {
    public static let envNotReady = "ENV_NOT_READY"
    public static let wdaNotReady = "WDA_NOT_READY"
    public static let wdaTimeout = "WDA_TIMEOUT"
    public static let sessionCreateFailed = "SESSION_CREATE_FAILED"
    public static let appNotInstalled = "APP_NOT_INSTALLED"
    public static let appLaunchFailed = "APP_LAUNCH_FAILED"
    public static let uiElementNotFound = "UI_ELEMENT_NOT_FOUND"
    public static let uiStateUnexpected = "UI_STATE_UNEXPECTED"
    public static let inputFailed = "INPUT_FAILED"
    public static let mediaNotReady = "MEDIA_NOT_READY"
    public static let mediaImportFailed = "MEDIA_IMPORT_FAILED"
    public static let photoPermissionDenied = "PHOTO_PERMISSION_DENIED"
    public static let publishButtonNotFound = "PUBLISH_BUTTON_NOT_FOUND"
    public static let publishResultUnknown = "PUBLISH_RESULT_UNKNOWN"
    public static let contentRejected = "CONTENT_REJECTED"
    public static let accountNotLoggedIn = "ACCOUNT_NOT_LOGGED_IN"
    public static let accountRiskControl = "ACCOUNT_RISK_CONTROL"
    public static let networkError = "NETWORK_ERROR"
    public static let scriptError = "SCRIPT_ERROR"
    public static let scriptTimeout = "SCRIPT_TIMEOUT"
    public static let assertionFailed = "ASSERTION_FAILED"
    public static let taskCanceled = "TASK_CANCELED"

    // 平台/宿主专用（脚本只读）
    public static let taskTimeout = "TASK_TIMEOUT"
    public static let resultInvalid = "RESULT_INVALID"
    public static let evidenceMissing = "EVIDENCE_MISSING"
    public static let sourceCaptureFailed = "SOURCE_CAPTURE_FAILED"
    public static let evidenceUploadFailed = "EVIDENCE_UPLOAD_FAILED"
    public static let busy = "BUSY"
    public static let scriptMissing = "SCRIPT_MISSING"
    public static let scriptHashMismatch = "SCRIPT_HASH_MISMATCH"

    /// 脚本可主动上报的码（方案 §7.7.1 第一组）。
    public static let scriptReportable: Set<String> = [
        envNotReady, wdaNotReady, wdaTimeout, sessionCreateFailed, appNotInstalled,
        appLaunchFailed, uiElementNotFound, uiStateUnexpected, inputFailed, mediaNotReady,
        mediaImportFailed, photoPermissionDenied, publishButtonNotFound, publishResultUnknown,
        contentRejected, accountNotLoggedIn, accountRiskControl, networkError,
        scriptError, scriptTimeout, assertionFailed, taskCanceled
    ]

    /// 平台/宿主专用码（方案 §7.7.1 第二组）。
    public static let hostOnly: Set<String> = [
        taskTimeout, resultInvalid, evidenceMissing, sourceCaptureFailed, evidenceUploadFailed,
        busy, scriptMissing, scriptHashMismatch
    ]

    /// 全量枚举。
    public static let all: Set<String> = scriptReportable.union(hostOnly)

    /// 把脚本传入的码归一化：非 §7.7.1 第一组的码一律降级为 `SCRIPT_ERROR`。
    public static func normalizeScriptCode(_ code: String) -> String {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return scriptReportable.contains(normalized) ? normalized : scriptError
    }

    /// 是否为已知失败码（宿主侧自检用）。
    public static func isKnown(_ code: String) -> Bool {
        all.contains(code)
    }
}
