import XCTest
@testable import Emm2Core

/// 主链路协议层测试：`TASK_ASSIGN` 解析、`TASK_RESULT` 组装、失败码归一化。
final class TaskFlowTests: XCTestCase {
    /// 附录 B.1 的 `TASK_ASSIGN` body。
    private let assignBodyJSON = """
    {
      "taskDefinitionNo": "01JG8ZQ1M2N3P4Q5R6S7T8V9WX",
      "taskType": 100,
      "taskId": 100238,
      "taskNo": "01JG8ZQ1M2N3P4Q5R6S7T8V9W1",
      "unitIndex": 1,
      "attemptId": 200451,
      "attemptNo": 1,
      "runs": 10,
      "accountId": "3c9d7e1f-2a4b-4c6d-8e0f-1a2b3c4d5e6f",
      "deadline": 1766045450000,
      "timeoutSec": 780,
      "scriptVersionId": 312,
      "scriptCode": "douyin.publish.image_text",
      "packageSha256": "9f2c8e1d7a6b5c4d3e2f1a0b9c8d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a2b1c0d",
      "targetUrl": "https://www.xiaohongshu.com/explore/65f0c1a2000000001e02b3c4",
      "mediaList": [
        { "mediaId": 501, "sha256": "a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6", "sizeBytes": 1834221, "mime": "image/jpeg" }
      ],
      "params": {
        "accountId": "3c9d7e1f-2a4b-4c6d-8e0f-1a2b3c4d5e6f",
        "options": { "visibility": 0, "saveAsDraft": false }
      }
    }
    """

    private func assignBody() -> JSONValue {
        guard let value = JSONValue.parse(assignBodyJSON) else {
            fatalError("附录 B.1 报文解析失败")
        }
        return value
    }

    private func unit() -> TaskUnit {
        switch TaskUnit.parse(assignBody()) {
        case .success(let unit):
            return unit
        case .failure(let error):
            fatalError("解析应成功，实际：\(error)")
        }
    }

    // MARK: - TaskUnit.parse

    func testParseAssignBody() {
        let unit = self.unit()

        XCTAssertEqual(unit.taskId, 100238)
        XCTAssertEqual(unit.attemptId, 200451)
        XCTAssertEqual(unit.attemptNo, 1)
        XCTAssertEqual(unit.taskType, 100)
        XCTAssertEqual(unit.runs, 10)
        XCTAssertEqual(unit.timeoutSec, 780)
        XCTAssertEqual(unit.unitIndex, 1)
        XCTAssertEqual(unit.scriptVersionId, 312)
        XCTAssertEqual(unit.scriptCode, "douyin.publish.image_text")
        XCTAssertEqual(unit.mediaList.count, 1)
        XCTAssertEqual(unit.mediaList.first?.mediaId, 501)
        XCTAssertEqual(unit.targetUrl, "https://www.xiaohongshu.com/explore/65f0c1a2000000001e02b3c4")
        XCTAssertEqual(unit.params["options"]?["visibility"]?.intValue, 0)
        XCTAssertEqual(unit.unitKey, "100238:200451")
        // 发布类（TaskType 100/110/120）成功必须回传作品链接。
        XCTAssertTrue(unit.requiresWorkUrl)
    }

    func testRequiresWorkUrlDependsOnTaskType() {
        var body = assignBody()
        body["taskType"] = .int(200)
        guard case .success(let unit) = TaskUnit.parse(body) else {
            return XCTFail("应解析成功")
        }
        // 指定设备任务（200）不要求作品链接。
        XCTAssertFalse(unit.requiresWorkUrl)

        body["taskType"] = .int(140)
        guard case .success(let reading) = TaskUnit.parse(body) else {
            return XCTFail("应解析成功")
        }
        XCTAssertFalse(reading.requiresWorkUrl)
    }

    func testRequiresWorkUrlCanBeOverriddenByServerField() {
        var body = assignBody()
        body["taskType"] = .int(100)
        body["requireWorkUrl"] = .bool(false)
        guard case .success(let unit) = TaskUnit.parse(body) else {
            return XCTFail("应解析成功")
        }
        XCTAssertFalse(unit.requiresWorkUrl)
    }

    func testParseRejectsMissingIdentity() {
        var body = assignBody()
        body["taskId"] = .null
        XCTAssertEqual(TaskUnit.parse(body), .failure(.missingIdentity))
    }

    func testParseRejectsTooManyRuns() {
        var body = assignBody()
        body["runs"] = .int(121)
        XCTAssertEqual(TaskUnit.parse(body), .failure(.tooManyRuns(121)))
    }

    func testParseRejectsInvalidRuns() {
        var body = assignBody()
        body["runs"] = .int(0)
        XCTAssertEqual(TaskUnit.parse(body), .failure(.invalidRuns(0)))
    }

    func testParseRequiresScriptIdentity() {
        var body = assignBody()
        body["scriptVersionId"] = .null
        XCTAssertEqual(TaskUnit.parse(body), .failure(.missingScript))

        body = assignBody()
        body["scriptCode"] = .string("")
        XCTAssertEqual(TaskUnit.parse(body), .failure(.missingScript))
    }

    func testParseFallsBackToDefaultTimeout() {
        var body = assignBody()
        body["timeoutSec"] = .null
        body["runs"] = .int(2)
        guard case .success(let unit) = TaskUnit.parse(body) else {
            return XCTFail("应解析成功")
        }
        // runs × 60 + 180
        XCTAssertEqual(unit.timeoutSec, 300)
    }

    // MARK: - TaskResultBuilder

    func testSuccessBody() {
        let unit = self.unit()
        let metrics = TaskResultMetrics(durationSec: 86, wdaCalls: 142, retries: 0)
        let body = TaskResultBuilder.successBody(
            unit: unit,
            completedRuns: 10,
            workUrl: "https://v.douyin.com/xxxxxx/",
            metrics: metrics,
            clientFinishedAt: 1766045687000
        )

        XCTAssertEqual(body["taskId"]?.intValue, 100238)
        XCTAssertEqual(body["attemptId"]?.intValue, 200451)
        XCTAssertEqual(body["plannedRuns"]?.intValue, 10)
        XCTAssertEqual(body["completedRuns"]?.intValue, 10)
        XCTAssertEqual(body["success"]?.boolValue, true)
        XCTAssertEqual(body["workUrl"]?.stringValue, "https://v.douyin.com/xxxxxx/")
        XCTAssertEqual(body["failCode"], JSONValue.null)
        XCTAssertEqual(body["failReason"], JSONValue.null)
        XCTAssertEqual(body["phase"]?.stringValue, "finished")
        XCTAssertEqual(body["metrics"]?["wdaCalls"]?.intValue, 142)
        XCTAssertNil(body["evidence"], "成功路径不带证据")
        XCTAssertEqual(body["clientFinishedAt"]?.intValue, 1766045687000)
    }

    func testFailureBodyWithEvidence() {
        let unit = self.unit()
        let evidence = TaskResultEvidence(
            screenshotTransferIds: ["3c9d7e1f-2a4b-4c6d-8e0f-1a2b3c4d5e6f"],
            sourceTransferId: "7e1f2a4b-4c6d-8e0f-1a2b3c4d5e6f7a8b",
            logTransferId: "8b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d",
            screenshotMediaId: 90231,
            sourceMediaId: 90232,
            logMediaId: 90233
        )
        let body = TaskResultBuilder.failureBody(
            unit: unit,
            completedRuns: 4,
            failCode: "PUBLISH_RESULT_UNKNOWN",
            failReason: "点击发布后 60 秒内未捕获成功提示",
            phase: TaskResultBuilder.phase(success: false, submitted: true),
            metrics: TaskResultMetrics(durationSec: 112, wdaCalls: 168),
            evidence: evidence,
            clientFinishedAt: 1766045899000
        )

        XCTAssertEqual(body["success"]?.boolValue, false)
        XCTAssertEqual(body["workUrl"], JSONValue.null)
        XCTAssertEqual(body["failCode"]?.stringValue, "PUBLISH_RESULT_UNKNOWN")
        XCTAssertEqual(body["phase"]?.stringValue, "submitted")
        XCTAssertEqual(body["evidence"]?["screenshotTransferIds"]?.arrayValue?.count, 1)
        XCTAssertEqual(body["evidenceMediaIds"]?["source"]?.intValue, 90232)
        XCTAssertEqual(body["completedRuns"]?.intValue, 4)
    }

    func testFailureBodyWithoutEvidenceOmitsEvidenceKeys() {
        let body = TaskResultBuilder.failureBody(
            unit: self.unit(),
            completedRuns: 0,
            failCode: "ENV_NOT_READY",
            failReason: nil,
            phase: TaskResultBuilder.phase(success: false, submitted: false),
            metrics: TaskResultMetrics(durationSec: 1, wdaCalls: 0),
            evidence: TaskResultEvidence(),
            clientFinishedAt: 1
        )

        XCTAssertEqual(body["phase"]?.stringValue, "running")
        XCTAssertNil(body["evidence"])
        XCTAssertNil(body["evidenceMediaIds"])
        XCTAssertEqual(body["failReason"], JSONValue.null)
    }

    func testClampCompletedRuns() {
        XCTAssertEqual(TaskResultBuilder.clamp(completedRuns: 12, plannedRuns: 10), 10)
        XCTAssertEqual(TaskResultBuilder.clamp(completedRuns: -1, plannedRuns: 10), 0)
        XCTAssertEqual(TaskResultBuilder.clamp(completedRuns: 3, plannedRuns: 10), 3)
    }

    func testMetricsCarryEvidenceIssues() {
        let metrics = TaskResultMetrics(
            durationSec: 3,
            wdaCalls: 5,
            retries: 1,
            evidenceIssues: ["SOURCE_CAPTURE_FAILED", "EVIDENCE_UPLOAD_FAILED"]
        )
        XCTAssertEqual(metrics.jsonValue["evidenceIssues"]?.arrayValue?.count, 2)
        XCTAssertEqual(metrics.jsonValue["retries"]?.intValue, 1)
    }

    // MARK: - 失败码

    func testScriptFailureCodeNormalization() {
        // 枚举内、大小写与空白容错
        XCTAssertEqual(FailureCodes.normalizeScriptCode("ui_element_not_found"), "UI_ELEMENT_NOT_FOUND")
        XCTAssertEqual(FailureCodes.normalizeScriptCode("  SCRIPT_TIMEOUT "), "SCRIPT_TIMEOUT")
        // 宿主专用码不得由脚本上报，一律降级为 SCRIPT_ERROR（方案 §7.7）
        XCTAssertEqual(FailureCodes.normalizeScriptCode("TASK_TIMEOUT"), "SCRIPT_ERROR")
        XCTAssertEqual(FailureCodes.normalizeScriptCode("SCRIPT_MISSING"), "SCRIPT_ERROR")
        // 自由文本同样降级
        XCTAssertEqual(FailureCodes.normalizeScriptCode("TARGET_URL_UNREACHABLE"), "SCRIPT_ERROR")
    }

    func testFailureCodeSetsAreDisjoint() {
        XCTAssertTrue(FailureCodes.scriptReportable.isDisjoint(with: FailureCodes.hostOnly))
        XCTAssertTrue(FailureCodes.isKnown("TASK_CANCELED"))
        XCTAssertTrue(FailureCodes.isKnown("EVIDENCE_UPLOAD_FAILED"))
        XCTAssertFalse(FailureCodes.isKnown("NOT_A_CODE"))
    }
}
