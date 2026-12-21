import Foundation
import UIKit

/// 失败证据采集、上传与**上传失败降级**（方案 §7.5 第 7/8 步、§5.11、附录 B.3）。
///
/// 失败瞬间由原生层强制采集，脚本无需主动截图：
/// - 失败截图：WDA `/screenshot` → **JPEG q80**（方案 §5.2.2：不保留原始 PNG）；
/// - 控件树：WDA `/source` 的 XML；
/// - 日志文本：本次执行开始前 10 分钟到当前的客户端日志（方案 §7.5 第 7 步）。
///
/// 降级路径（本轮补齐）：
/// 1. 上传失败的证据**不移除**，转入 `Documents/PendingEvidence/<taskId>-<attemptId>/`
///    并写 `manifest.json`（任务、用途、mime、尝试次数）；
/// 2. `TASK_RESULT` **不因证据失败而阻塞**，业务失败码照常上报，只用
///    `metrics.evidenceIssues = [EVIDENCE_UPLOAD_FAILED]` 标记附加状态（不覆盖业务码）；
/// 3. 待补传队列在**重连后立即重试**，并以固定间隔后台重试；补齐或超过 7 天后清理。
final class EvidenceCollector {
    struct LocalEvidence {
        var screenshotURL: URL?
        var sourceURL: URL?
        var logURL: URL?
        var issues: [String]
        var directory: URL?
    }

    /// 一件需要补传的证据。
    struct RetryItem {
        var fileURL: URL
        var purpose: String
        var mime: String
    }

    private struct PendingFile: Codable {
        var name: String
        var purpose: String
        var mime: String
    }

    private struct PendingManifest: Codable {
        var taskId: Int64
        var attemptId: Int64
        var createdAt: Int64
        var attempts: Int
        var lastAttemptAt: Int64?
        var files: [PendingFile]
    }

    private let wda: WdaClient
    private let logger: ClientLogger
    private let uploader: MediaUploader
    private let queue = DispatchQueue(label: "com.jwh.emm2.evidence")
    private let pendingRoot: URL
    private var retryTimer: DispatchSourceTimer?

    init(wda: WdaClient, logger: ClientLogger, uploader: MediaUploader, pendingRoot: URL? = nil) {
        self.wda = wda
        self.logger = logger
        self.uploader = uploader

        if let pendingRoot = pendingRoot {
            self.pendingRoot = pendingRoot
        } else {
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.pendingRoot = documents.appendingPathComponent("PendingEvidence", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.pendingRoot, withIntermediateDirectories: true)
    }

    var pendingPath: String {
        pendingRoot.path
    }

    // MARK: - 采集

    /// 失败瞬间采集三件材料，结果在主线程回调。
    func capture(unit: TaskUnit, completion: @escaping (LocalEvidence) -> Void) {
        queue.async {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("Evidence", isDirectory: true)
                .appendingPathComponent("\(unit.taskId)-\(unit.attemptId)", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            var evidence = LocalEvidence(screenshotURL: nil, sourceURL: nil, logURL: nil, issues: [], directory: directory)

            if let png = self.captureScreenshot() {
                if let jpeg = EvidenceCollector.jpegData(from: png, quality: AppConfig.evidenceJPEGQuality) {
                    let url = directory.appendingPathComponent("failure.jpg")
                    if (try? jpeg.write(to: url)) != nil {
                        evidence.screenshotURL = url
                    } else {
                        evidence.issues.append(FailureCodes.evidenceUploadFailed)
                        self.logger.error("失败截图落盘失败", tag: "Evidence")
                    }
                } else {
                    evidence.issues.append(FailureCodes.sourceCaptureFailed)
                    self.logger.error("失败截图转 JPEG 失败", tag: "Evidence")
                }
            } else {
                evidence.issues.append(FailureCodes.sourceCaptureFailed)
                self.logger.error("失败截图采集失败（WDA 不可用）", tag: "Evidence")
            }

            switch self.wda.sourceSync() {
            case .success(let xml):
                let url = directory.appendingPathComponent("failure-source.xml")
                if (try? xml.data(using: .utf8)?.write(to: url)) != nil {
                    evidence.sourceURL = url
                } else {
                    evidence.issues.append(FailureCodes.evidenceUploadFailed)
                    self.logger.error("控件树落盘失败", tag: "Evidence")
                }
            case .failure(let error):
                evidence.issues.append(FailureCodes.sourceCaptureFailed)
                self.logger.error("控件树采集失败：\(WdaClient.describe(error))", tag: "Evidence")
            }

            if let exported = self.logger.exportRecentLog(minutes: AppConfig.evidenceLogWindowMinutes) {
                let url = directory.appendingPathComponent("client-log.log")
                if (try? FileManager.default.copyItem(at: exported, to: url)) != nil {
                    evidence.logURL = url
                }
            }

            DispatchQueue.main.async {
                completion(evidence)
            }
        }
    }

    // MARK: - 上传

    /// 上传三件材料（顺序执行，避免并发抢连接）。结果在主线程回调。
    ///
    /// `retryItems` 是上传失败的条目，由调用方交给 `persistForRetry` 入队补传。
    func upload(
        _ local: LocalEvidence,
        unit: TaskUnit,
        completion: @escaping (TaskResultEvidence, [String], [RetryItem]) -> Void
    ) {
        queue.async {
            var evidence = TaskResultEvidence()
            var issues = local.issues
            var retryItems: [RetryItem] = []

            func noteFailure(_ error: MediaUploader.UploadError, url: URL, purpose: String, mime: String, label: String) {
                issues.append(FailureCodes.evidenceUploadFailed)
                self.logger.error("\(label)上传失败：\(EvidenceCollector.describe(error))", tag: "Evidence")
                retryItems.append(RetryItem(fileURL: url, purpose: purpose, mime: mime))
            }

            if let url = local.screenshotURL {
                switch self.uploadSync(url, purpose: "evidence", mime: "image/jpeg", taskId: unit.taskId, attemptId: unit.attemptId) {
                case .success(let receipt):
                    evidence.screenshotTransferIds = [receipt.transferId]
                    evidence.screenshotMediaId = receipt.mediaId
                case .failure(let error):
                    noteFailure(error, url: url, purpose: "evidence", mime: "image/jpeg", label: "失败截图")
                }
            }

            if let url = local.sourceURL {
                switch self.uploadSync(url, purpose: "source", mime: "application/xml", taskId: unit.taskId, attemptId: unit.attemptId) {
                case .success(let receipt):
                    evidence.sourceTransferId = receipt.transferId
                    evidence.sourceMediaId = receipt.mediaId
                case .failure(let error):
                    noteFailure(error, url: url, purpose: "source", mime: "application/xml", label: "控件树")
                }
            }

            if let url = local.logURL {
                switch self.uploadSync(url, purpose: "log", mime: "text/plain", taskId: unit.taskId, attemptId: unit.attemptId) {
                case .success(let receipt):
                    evidence.logTransferId = receipt.transferId
                    evidence.logMediaId = receipt.mediaId
                case .failure(let error):
                    noteFailure(error, url: url, purpose: "log", mime: "text/plain", label: "日志文本")
                }
            }

            let uniqueIssues = EvidenceCollector.deduplicate(issues)
            DispatchQueue.main.async {
                completion(evidence, uniqueIssues, retryItems)
            }
        }
    }

    // MARK: - 降级：待补传队列

    /// 把上传失败的文件移入待补传目录并写 manifest；随后按间隔后台重试。
    func persistForRetry(_ items: [RetryItem], unit: TaskUnit) {
        queue.async {
            if !items.isEmpty {
                self.prunePendingLocked()
                let directory = self.pendingRoot.appendingPathComponent("\(unit.taskId)-\(unit.attemptId)", isDirectory: true)
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

                var manifest = self.loadManifest(directory)
                    ?? PendingManifest(
                        taskId: unit.taskId,
                        attemptId: unit.attemptId,
                        createdAt: Envelope.nowMilliseconds(),
                        attempts: 0,
                        lastAttemptAt: nil,
                        files: []
                    )

                for item in items {
                    let name = "\(item.purpose)-\(item.fileURL.lastPathComponent)"
                    let destination = directory.appendingPathComponent(name)
                    if !FileManager.default.fileExists(atPath: destination.path) {
                        do {
                            try FileManager.default.moveItem(at: item.fileURL, to: destination)
                        } catch {
                            do {
                                try FileManager.default.copyItem(at: item.fileURL, to: destination)
                            } catch {
                                self.logger.error("证据转存待补传目录失败：\(name)", tag: "Evidence")
                                continue
                            }
                        }
                    }
                    if !manifest.files.contains(where: { $0.name == name }) {
                        manifest.files.append(PendingFile(name: name, purpose: item.purpose, mime: item.mime))
                    }
                }

                manifest.lastAttemptAt = Envelope.nowMilliseconds()
                self.saveManifest(manifest, directory: directory)
                self.logger.warn(
                    "证据上传失败已转入待补传队列（\(manifest.files.count) 件）：\(directory.lastPathComponent)",
                    tag: "Evidence"
                )
            }

            if !self.pendingDirectories().isEmpty {
                self.scheduleRetryLocked()
            }
        }
    }

    /// 重连或定时触发的补传。
    func retryPending() {
        queue.async {
            self.prunePendingLocked()
            self.retryPendingLocked()
        }
    }

    // MARK: - 清理

    /// 清理本次证据临时文件（仅上传成功/已转存待补传之后调用）。
    func cleanUp(_ local: LocalEvidence) {
        guard let directory = local.directory else { return }
        queue.async {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: - 内部：补传

    private func retryPendingLocked() {
        let directories = pendingDirectories()
        guard !directories.isEmpty else {
            stopRetryTimerLocked()
            return
        }

        logger.info("开始补传 \(directories.count) 组待传证据", tag: "Evidence")

        for directory in directories {
            guard var manifest = loadManifest(directory) else {
                try? FileManager.default.removeItem(at: directory)
                continue
            }

            var remaining: [PendingFile] = []
            for file in manifest.files {
                let url = directory.appendingPathComponent(file.name)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                switch uploadSync(url, purpose: file.purpose, mime: file.mime, taskId: manifest.taskId, attemptId: manifest.attemptId) {
                case .success:
                    logger.info("补传成功：\(file.name)", tag: "Evidence")
                case .failure(let error):
                    logger.warn("补传仍失败：\(file.name)（\(EvidenceCollector.describe(error))）", tag: "Evidence")
                    remaining.append(file)
                }
            }

            manifest.attempts += 1
            manifest.lastAttemptAt = Envelope.nowMilliseconds()

            if remaining.isEmpty {
                try? FileManager.default.removeItem(at: directory)
                logger.info("待补传证据已全部补齐：\(directory.lastPathComponent)", tag: "Evidence")
            } else {
                manifest.files = remaining
                saveManifest(manifest, directory: directory)
            }
        }

        if pendingDirectories().isEmpty {
            stopRetryTimerLocked()
        } else {
            scheduleRetryLocked()
        }
    }

    private func scheduleRetryLocked() {
        guard retryTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = AppConfig.evidenceRetryInterval
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            if self.pendingDirectories().isEmpty {
                self.stopRetryTimerLocked()
                return
            }
            self.retryPendingLocked()
        }
        timer.resume()
        retryTimer = timer
    }

    private func stopRetryTimerLocked() {
        retryTimer?.cancel()
        retryTimer = nil
    }

    /// 按 TTL 与数量上限清理待补传目录（方案 §8：证据包长期保留，但本地只留 7 天）。
    private func prunePendingLocked() {
        let fileManager = FileManager.default
        let cutoff = Envelope.nowMilliseconds() - Int64(AppConfig.evidencePendingTTLDays) * 86400 * 1000

        for directory in pendingDirectories() {
            guard let manifest = loadManifest(directory) else {
                try? fileManager.removeItem(at: directory)
                continue
            }
            if manifest.createdAt < cutoff {
                try? fileManager.removeItem(at: directory)
                logger.info("清理过期待补传证据：\(directory.lastPathComponent)", tag: "Evidence")
            }
        }

        let remaining = pendingDirectories()
        guard remaining.count > 32 else { return }
        let sorted = remaining.sorted { lhs, rhs in
            (loadManifest(lhs)?.createdAt ?? 0) < (loadManifest(rhs)?.createdAt ?? 0)
        }
        for directory in sorted.prefix(remaining.count - 32) {
            try? fileManager.removeItem(at: directory)
            logger.warn("待补传证据超过 32 组，丢弃最旧的一组：\(directory.lastPathComponent)", tag: "Evidence")
        }
    }

    private func pendingDirectories() -> [URL] {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: pendingRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.filter { url in
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            return values?.isDirectory == true
        }
    }

    private func loadManifest(_ directory: URL) -> PendingManifest? {
        let url = directory.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PendingManifest.self, from: data)
    }

    private func saveManifest(_ manifest: PendingManifest, directory: URL) {
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
    }

    // MARK: - 内部：采集与上传工具

    private func captureScreenshot() -> Data? {
        var output: Data?
        let semaphore = DispatchSemaphore(value: 0)
        wda.screenshot { result in
            if case .success(let data) = result {
                output = data
            }
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + AppConfig.wdaRequestTimeout) == .timedOut {
            return nil
        }
        return output
    }

    private func uploadSync(
        _ url: URL,
        purpose: String,
        mime: String,
        taskId: Int64,
        attemptId: Int64
    ) -> Result<MediaUploader.Receipt, MediaUploader.UploadError> {
        var outcome: Result<MediaUploader.Receipt, MediaUploader.UploadError> = .failure(.timeout(stage: "UPLOAD"))
        let semaphore = DispatchSemaphore(value: 0)
        uploader.upload(fileURL: url, purpose: purpose, mime: mime, taskId: taskId, attemptId: attemptId) { result in
            outcome = result
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + AppConfig.evidenceUploadTimeout) == .timedOut {
            return .failure(.timeout(stage: "UPLOAD"))
        }
        return outcome
    }

    private static func jpegData(from data: Data, quality: CGFloat) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        return image.jpegData(compressionQuality: quality)
    }

    private static func deduplicate(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func describe(_ error: MediaUploader.UploadError) -> String {
        switch error {
        case .fileUnreadable:
            return "文件不可读"
        case .tooLarge(let purpose, let size):
            return "\(purpose) 超限（\(size) 字节）"
        case .rejected(let code):
            return "服务端拒绝：\(code)"
        case .timeout(let stage):
            return "\(stage) 超时"
        case .sendFailed:
            return "分片发送失败"
        }
    }
}
