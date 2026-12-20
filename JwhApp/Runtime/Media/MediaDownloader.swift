import Foundation

/// 设备侧的**文件下载**通道（方案 §5.2.2、§5.3、§5.11、附录 B.4/B.5）。
///
/// 素材时序：
/// `MEDIA_PULL`（C→S，`taskId` + `items[{mediaId, sha256, offset}]`）
/// → 服务端 `MEDIA_PUSH`（S→C，`transferId`/`mediaId`/`sizeBytes`/`chunkSize`）
/// → 本端 `MEDIA_READY`（回 `offset` 续传）
/// → 二进制分片（32 字节头 + payload）
/// → 服务端 `MEDIA_END`（触发 SHA256 校验）
/// → 本端 `MEDIA_RESULT`（回校验结果）。
///
/// 脚本包：`SCRIPT_SYNC` 后由服务端以 `MEDIA_PUSH(purpose=script)` 推同一个分片通道，
/// 校验通过后把本地文件交给 `TaskCoordinator` 安装到 `Documents/Scripts/<versionId>/`。
///
/// 断点续传：分片先落 `Media/partial/<key>.part`，重试/重连时按已落盘大小对 `chunkSize` 取整
/// 作为 offset 回给服务端；仅当 `chunkSize` 与 `sha256` 都与上次一致时才复用（sidecar 旁证）。
///
/// 本地缓存命中按 §5.3「客户端按 SHA256 命中本地缓存时可回 `CACHED` 跳过传输」处理：
/// 只回 `MEDIA_READY{accept=false, code=CACHED, offset=sizeBytes}`，**不再回 `MEDIA_RESULT`**；
/// 服务端收到后停止发送，本次传输即结束。超限/未知传输同样只回 `MEDIA_READY{accept=false, code=…}`。
/// 报文口径见附录 B.10。
///
/// 线程模型：状态只在 `queue` 上读写；`*Sync` 入口在调用方线程用信号量等待，
/// 网络回调统一切主线程后再投递到 `queue`，不存在反向等待，因此不会死锁。
final class MediaDownloader {
    enum DownloadError: Error, Equatable {
        case notConnected
        case rejected(String)
        case timeout(stage: String)
        case hashMismatch(expected: String, actual: String)
        case writeFailed
        case tooLarge(Int64)
    }

    /// `SCRIPT_SYNC` 触发的脚本包拉取请求。
    struct ScriptRequest {
        var versionId: Int64
        var sha256: String
        var scriptCode: String
        var taskType: Int
    }

    private enum Target: Equatable {
        /// 任务素材：等待者按 `mediaId` 索引。
        case media(Int64)
        /// 脚本包：等待者按 `scriptVersionId` 索引。
        case script(Int64)
        /// 无等待者的预热推送（服务端主动下发素材）。
        case prewarm(String)
    }

    private struct ActiveTransfer {
        var transferId: UUID
        var target: Target
        var purpose: String
        var mediaId: Int64
        var sha256: String
        var cacheKey: String
        var chunkSize: Int
        var sizeBytes: Int64
        var partialURL: URL
        var sidecarURL: URL
        var handle: FileHandle
        var received: Set<UInt32>
        var timeoutItem: DispatchWorkItem
    }

    private struct PendingMedia {
        var item: TaskUnit.MediaItem
        var completion: (Result<URL, DownloadError>) -> Void
        var timeoutItem: DispatchWorkItem?
    }

    private struct PendingScript {
        var request: ScriptRequest
        var completion: (Result<URL, DownloadError>) -> Void
        var timeoutItem: DispatchWorkItem?
    }

    /// 续传旁证：只有分片大小与哈希都对得上才复用已落盘的分片。
    private struct PartialSidecar: Codable {
        var chunkSize: Int
        var sha256: String
        var sizeBytes: Int64
    }

    private let socket: SocketClient
    private let logger: ClientLogger
    private let queue = DispatchQueue(label: "com.jwh.emm2.media.download")
    private let cacheDirectory: URL
    private let partialDirectory: URL

    private var active: [UUID: ActiveTransfer] = [:]
    private var pendingMedia: [Int64: PendingMedia] = [:]
    private var pendingScripts: [Int64: PendingScript] = [:]

    init(socket: SocketClient, logger: ClientLogger, root: URL? = nil) {
        self.socket = socket
        self.logger = logger

        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let base = root ?? documents.appendingPathComponent("Media", isDirectory: true)
        self.cacheDirectory = base.appendingPathComponent("cache", isDirectory: true)
        self.partialDirectory = base.appendingPathComponent("partial", isDirectory: true)

        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: partialDirectory, withIntermediateDirectories: true)
        trimCache()
    }

    var cachePath: String {
        cacheDirectory.path
    }

    // MARK: - 对外：素材下载

    /// 命中本地缓存返回缓存文件，否则发起 `MEDIA_PULL` 并等待分片推送。`completion` 在主线程回调。
    func download(
        media: TaskUnit.MediaItem,
        taskId: Int64,
        attemptId: Int64,
        completion: @escaping (Result<URL, DownloadError>) -> Void
    ) {
        queue.async {
            self.downloadLocked(media: media, taskId: taskId, attemptId: attemptId, completion: completion)
        }
    }

    /// 顺序下载一个单元的素材清单。`completion` 在主线程回调。
    func ensureLocal(
        media items: [TaskUnit.MediaItem],
        taskId: Int64,
        attemptId: Int64,
        completion: @escaping (Result<[URL], DownloadError>) -> Void
    ) {
        guard !items.isEmpty else {
            DispatchQueue.main.async { completion(.success([])) }
            return
        }

        var urls: [URL] = []
        var firstError: DownloadError?
        var index = 0

        func step() {
            guard index < items.count else {
                if let error = firstError {
                    completion(.failure(error))
                } else {
                    completion(.success(urls))
                }
                return
            }
            let item = items[index]
            index += 1
            download(media: item, taskId: taskId, attemptId: attemptId) { result in
                switch result {
                case .success(let url):
                    urls.append(url)
                case .failure(let error):
                    firstError = firstError ?? error
                    self.logger.warn(
                        "素材 \(item.mediaId) 下载失败：\(MediaDownloader.describe(error))",
                        tag: "Media"
                    )
                }
                step()
            }
        }

        step()
    }

    /// 同步版（供脚本 `ctx.media.*` 使用，调用方不得是主线程）。
    func ensureLocalSync(
        media items: [TaskUnit.MediaItem],
        taskId: Int64,
        attemptId: Int64
    ) -> Result<[URL], DownloadError> {
        var outcome: Result<[URL], DownloadError> = .failure(.timeout(stage: "MEDIA_PULL"))
        let semaphore = DispatchSemaphore(value: 0)
        ensureLocal(media: items, taskId: taskId, attemptId: attemptId) { result in
            outcome = result
            semaphore.signal()
        }
        let timeout = Double(max(1, items.count)) * AppConfig.mediaTransferTimeout + 30
        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            return .failure(.timeout(stage: "MEDIA_DOWNLOAD"))
        }
        return outcome
    }

    /// 同步下载单个素材（供脚本 `ctx.media.fetch` 使用）。
    func downloadSync(
        media: TaskUnit.MediaItem,
        taskId: Int64,
        attemptId: Int64
    ) -> Result<URL, DownloadError> {
        var outcome: Result<URL, DownloadError> = .failure(.timeout(stage: "MEDIA_PULL"))
        let semaphore = DispatchSemaphore(value: 0)
        download(media: media, taskId: taskId, attemptId: attemptId) { result in
            outcome = result
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + AppConfig.mediaTransferTimeout + 15) == .timedOut {
            return .failure(.timeout(stage: "MEDIA_DOWNLOAD"))
        }
        return outcome
    }

    /// 本地缓存文件（不存在返回 nil）。命中时刷新 mtime，供 LRU 淘汰。
    func cachedFile(sha256: String) -> URL? {
        let normalized = sha256.lowercased()
        guard !normalized.isEmpty else { return nil }
        let url = cacheDirectory.appendingPathComponent(normalized)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return url
    }

    // MARK: - 对外：脚本包

    /// 登记一次脚本包等待：服务端随后用 `MEDIA_PUSH(purpose=script)` 推送分片。
    ///
    /// 方案 §5.3 只定义了 S→C 的 `SCRIPT_SYNC`，客户端侧「按需拉取」的请求指令文档未定，
    /// 因此这里不发明请求帧，只等待推送（见 README「待确认」）。
    func expectScript(_ request: ScriptRequest, completion: @escaping (Result<URL, DownloadError>) -> Void) {
        queue.async { [self] in
            // 同一版本重复登记（多次拒接同一单元）静默替换，避免重复回执。
            if let existing = self.pendingScripts.removeValue(forKey: request.versionId) {
                existing.timeoutItem?.cancel()
            }

            let timeoutItem = DispatchWorkItem { [weak self] in
                self?.failPendingScript(request.versionId, .timeout(stage: "SCRIPT_PUSH"))
            }
            self.pendingScripts[request.versionId] = PendingScript(
                request: request,
                completion: completion,
                timeoutItem: timeoutItem
            )
            self.queue.asyncAfter(deadline: .now() + AppConfig.scriptSyncTimeout, execute: timeoutItem)
            self.logger.info("等待脚本包推送 scriptVersionId=\(request.versionId)", tag: "Script")
        }
    }

    // MARK: - 下行指令入口

    func handlePush(_ envelope: Envelope) {
        let body = envelope.body
        queue.async { self.startTransferLocked(body: body, origin: "MEDIA_PUSH") }
    }

    func handleBegin(_ envelope: Envelope) {
        let body = envelope.body
        queue.async { self.startTransferLocked(body: body, origin: "MEDIA_BEGIN") }
    }

    func handleReady(_ envelope: Envelope) {
        // 下载方向由本端回 READY；服务端回 READY 只出现在本端上传时，MediaUploader 走 ref 消费。
        let transferId = envelope.body["transferId"]?.stringValue ?? "-"
        logger.debug("收到 MEDIA_READY（transferId=\(transferId)）", tag: "Media")
    }

    func handleEnd(_ envelope: Envelope) {
        let transferId = envelope.body["transferId"]?.stringValue ?? ""
        let declaredSha = envelope.body["sha256"]?.stringValue ?? ""
        queue.async { self.finishTransferLocked(transferId: transferId, declaredSha: declaredSha) }
    }

    func handleResult(_ envelope: Envelope) {
        let transferId = envelope.body["transferId"]?.stringValue ?? "-"
        let ok = envelope.body["ok"]?.boolValue ?? false
        logger.debug("收到 MEDIA_RESULT（transferId=\(transferId), ok=\(ok)）", tag: "Media")
    }

    /// 二进制分片（主线程回调）→ 下载队列落盘。
    func handleFrame(_ frame: BinaryFrame) {
        queue.async { self.writeFrameLocked(frame) }
    }

    /// 连接重建：放弃本次等待与未完成传输（已落盘分片保留，供下次续传）。
    func onReconnect() {
        queue.async {
            for (mediaId, pending) in self.pendingMedia {
                pending.timeoutItem?.cancel()
                self.deliver(.failure(.notConnected), pending.completion)
                self.pendingMedia.removeValue(forKey: mediaId)
            }
            for (versionId, pending) in self.pendingScripts {
                pending.timeoutItem?.cancel()
                self.deliver(.failure(.notConnected), pending.completion)
                self.pendingScripts.removeValue(forKey: versionId)
            }
            for transfer in self.active.values {
                transfer.timeoutItem.cancel()
                try? transfer.handle.close()
            }
            self.active.removeAll()
        }
    }

    // MARK: - 素材下载实现

    private func downloadLocked(
        media: TaskUnit.MediaItem,
        taskId: Int64,
        attemptId: Int64,
        completion: @escaping (Result<URL, DownloadError>) -> Void
    ) {
        if let cached = cachedFile(sha256: media.sha256) {
            logger.info("素材 \(media.mediaId) 命中本地缓存：\(cached.lastPathComponent)", tag: "Media")
            deliver(.success(cached), completion)
            return
        }
        guard socket.state == .online else {
            deliver(.failure(.notConnected), completion)
            return
        }
        guard pendingMedia[media.mediaId] == nil else {
            logger.warn("素材 \(media.mediaId) 已在下载中，拒绝重复请求", tag: "Media")
            deliver(.failure(.rejected("BUSY")), completion)
            return
        }

        let offset = resumeOffset(
            sha256: media.sha256,
            key: storageKey(sha256: media.sha256, fallback: "media-\(media.mediaId)")
        )
        let timeoutItem = DispatchWorkItem { [weak self] in
            self?.failPendingMedia(media.mediaId, .timeout(stage: "MEDIA_TRANSFER"))
        }
        pendingMedia[media.mediaId] = PendingMedia(item: media, completion: completion, timeoutItem: timeoutItem)
        queue.asyncAfter(deadline: .now() + AppConfig.mediaTransferTimeout, execute: timeoutItem)

        let body = JSONValue.object([
            "taskId": .int(taskId),
            "attemptId": .int(attemptId),
            "items": .array([
                .object([
                    "mediaId": .int(media.mediaId),
                    "sha256": .string(media.sha256),
                    "offset": .int(Int64(offset))
                ])
            ])
        ])

        logger.info("MEDIA_PULL 请求素材 \(media.mediaId)（offset=\(offset)）", tag: "Media")

        socket.request("MEDIA_PULL", body: body, timeout: AppConfig.mediaPullAckTimeout) { [weak self] response in
            guard let self = self else { return }
            self.queue.async {
                // 请求可能已被推送/MEDIA_END 消费并移除等待者。
                guard self.pendingMedia[media.mediaId]?.timeoutItem === timeoutItem else { return }

                guard let response = response else {
                    self.failPendingMedia(media.mediaId, .timeout(stage: "MEDIA_PULL"))
                    return
                }
                switch response.type {
                case "ERROR":
                    self.failPendingMedia(
                        media.mediaId,
                        .rejected(response.body["code"]?.stringValue ?? "INTERNAL_ERROR")
                    )
                case "MEDIA_PUSH":
                    // 应答本身就是推送：已由 onEvent 交给 handlePush，这里不重复处理。
                    self.logger.debug("MEDIA_PULL 应答为 MEDIA_PUSH，等待分片", tag: "Media")
                default:
                    // ACK：等待服务端随后的 MEDIA_PUSH。
                    self.logger.debug("MEDIA_PULL 已受理（\(response.type)），等待推送", tag: "Media")
                }
            }
        }
    }

    // MARK: - 传输建立

    private func startTransferLocked(body: JSONValue, origin: String) {
        guard let idText = body["transferId"]?.stringValue, let transferId = UUID(uuidString: idText) else {
            logger.warn("\(origin) 缺少合法 transferId，忽略", tag: "Media")
            return
        }
        guard active[transferId] == nil else {
            logger.debug("传输 \(idText) 已在进行中，忽略重复的 \(origin)", tag: "Media")
            return
        }

        let purpose = body["purpose"]?.stringValue ?? "media"
        let mediaId = body["mediaId"]?.intValue ?? 0
        let scriptVersionId = body["scriptVersionId"]?.intValue ?? 0
        let bodySha = (body["sha256"]?.stringValue ?? "").lowercased()
        let sizeBytes = body["sizeBytes"]?.intValue ?? 0
        let chunkSize = max(1, min(Int(body["chunkSize"]?.intValue ?? Int64(BinaryFrame.recommendedChunkSize)), BinaryFrame.maxChunkSize))

        let target: Target
        switch purpose {
        case "script":
            guard let pending = resolveScriptPending(versionId: scriptVersionId, sha256: bodySha) else {
                logger.warn("收到脚本推送但没有等待中的 SCRIPT_SYNC（transferId=\(idText)）", tag: "Media")
                sendReady(transferId: idText, accept: false, offset: 0, code: "BAD_REQUEST")
                return
            }
            target = .script(pending.request.versionId)
        default:
            if scriptVersionId > 0, let pending = resolveScriptPending(versionId: scriptVersionId, sha256: bodySha) {
                target = .script(pending.request.versionId)
            } else if pendingMedia[mediaId] != nil {
                target = .media(mediaId)
            } else if mediaId == 0, pendingMedia.count == 1, let only = pendingMedia.keys.first {
                // 服务端未回显 mediaId 时，若只有一个等待中的素材，按它处理。
                target = .media(only)
            } else {
                target = .prewarm(bodySha.isEmpty ? "media-\(mediaId)" : bodySha)
                logger.info("收到无等待者的素材推送（mediaId=\(mediaId)），按预热落缓存", tag: "Media")
            }
        }

        let expectedSha: String
        switch target {
        case .media(let mediaId):
            expectedSha = bodySha.isEmpty ? (pendingMedia[mediaId]?.item.sha256.lowercased() ?? "") : bodySha
        case .script(let versionId):
            expectedSha = bodySha.isEmpty ? (pendingScripts[versionId]?.request.sha256.lowercased() ?? "") : bodySha
        case .prewarm(let key):
            expectedSha = bodySha.isEmpty ? key : bodySha
        }

        let effectivePurpose: String
        if case .script(_) = target {
            effectivePurpose = "script"
        } else {
            effectivePurpose = purpose
        }

        let limit = Int64(MediaUploader.sizeLimit(purpose: effectivePurpose))
        if sizeBytes > limit {
            logger.error("\(effectivePurpose) 声明大小 \(sizeBytes) 超过上限 \(limit)，拒绝传输", tag: "Media")
            sendReady(transferId: idText, accept: false, offset: 0, code: "MEDIA_TOO_LARGE")
            failTarget(target, .tooLarge(sizeBytes))
            return
        }

        // 本地缓存命中：按 §5.3 只回 MEDIA_READY{accept=false, code=CACHED}，不再回 MEDIA_RESULT。
        if expectedSha.count == 64, let cached = cachedFile(sha256: expectedSha), isComplete(cached, expectedSize: sizeBytes) {
            sendReady(transferId: idText, accept: false, offset: fileSize(cached), code: "CACHED")
            logger.info("素材 \(mediaId) 命中缓存，跳过传输（transferId=\(idText)）", tag: "Media")
            resolveTarget(target, url: cached)
            return
        }

        let cacheKey = storageKey(sha256: expectedSha, fallback: mediaId > 0 ? "media-\(mediaId)" : "script-\(scriptVersionId)")
        let partialURL = partialDirectory.appendingPathComponent("\(cacheKey).part")
        let sidecarURL = partialDirectory.appendingPathComponent("\(cacheKey).json")

        // 同一目标已有旧传输（服务端重试换了 transferId）：关掉旧的，复用同一条续传文件。
        if let previous = active.values.first(where: { $0.cacheKey == cacheKey }) {
            previous.timeoutItem.cancel()
            try? previous.handle.close()
            active.removeValue(forKey: previous.transferId)
            logger.warn("同一素材存在旧传输 \(previous.transferId.uuidString)，已切换到新 transferId", tag: "Media")
        }

        var offset = 0
        if let sidecar = readSidecar(sidecarURL),
           sidecar.chunkSize == chunkSize,
           expectedSha.isEmpty || sidecar.sha256.isEmpty || sidecar.sha256 == expectedSha {
            offset = (fileSize(partialURL) / chunkSize) * chunkSize
            if sizeBytes > 0 {
                offset = min(offset, Int(sizeBytes))
            }
        } else {
            if FileManager.default.fileExists(atPath: partialURL.path) {
                logger.info("续传旁证不匹配，丢弃旧分片：\(cacheKey)", tag: "Media")
            }
            try? FileManager.default.removeItem(at: partialURL)
        }

        if !FileManager.default.fileExists(atPath: partialURL.path) {
            FileManager.default.createFile(atPath: partialURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forUpdating: partialURL) else {
            logger.error("分片暂存文件不可写：\(partialURL.lastPathComponent)", tag: "Media")
            sendReady(transferId: idText, accept: false, offset: 0, code: "INTERNAL_ERROR")
            failTarget(target, .writeFailed)
            return
        }
        handle.truncateFile(atOffset: UInt64(offset))

        writeSidecar(sidecarURL, PartialSidecar(chunkSize: chunkSize, sha256: expectedSha, sizeBytes: sizeBytes))

        let timeoutItem = DispatchWorkItem { [weak self] in
            self?.expireTransfer(transferId)
        }
        active[transferId] = ActiveTransfer(
            transferId: transferId,
            target: target,
            purpose: effectivePurpose,
            mediaId: mediaId,
            sha256: expectedSha,
            cacheKey: cacheKey,
            chunkSize: chunkSize,
            sizeBytes: sizeBytes,
            partialURL: partialURL,
            sidecarURL: sidecarURL,
            handle: handle,
            received: [],
            timeoutItem: timeoutItem
        )
        queue.asyncAfter(deadline: .now() + AppConfig.mediaTransferTimeout, execute: timeoutItem)

        sendReady(transferId: idText, accept: true, offset: offset, code: nil)
        logger.info(
            "\(origin) 开始接收 \(effectivePurpose)：transferId=\(idText) size=\(sizeBytes) chunk=\(chunkSize) offset=\(offset)",
            tag: "Media"
        )
    }

    private func writeFrameLocked(_ frame: BinaryFrame) {
        guard let transfer = active[frame.transferId] else {
            logger.debug("分片 \(frame.chunkIndex) 对应的传输不存在，丢弃", tag: "Media")
            return
        }
        guard frame.payload.count <= BinaryFrame.maxChunkSize else {
            logger.error("分片过大：\(frame.payload.count) 字节", tag: "Media")
            return
        }

        let offset = Int(frame.chunkIndex) * transfer.chunkSize
        let end = offset + frame.payload.count
        if transfer.sizeBytes > 0 && Int64(end) > transfer.sizeBytes {
            logger.warn("分片 \(frame.chunkIndex) 越界（end=\(end) > size=\(transfer.sizeBytes)），丢弃", tag: "Media")
            return
        }

        transfer.handle.seek(toFileOffset: UInt64(offset))
        transfer.handle.write(Data(frame.payload))
        active[frame.transferId]?.received.insert(frame.chunkIndex)
    }

    private func finishTransferLocked(transferId: String, declaredSha: String) {
        guard let uuid = UUID(uuidString: transferId), let transfer = active.removeValue(forKey: uuid) else {
            logger.debug("MEDIA_END 对应的传输不存在（可能已结束）：\(transferId)", tag: "Media")
            return
        }
        transfer.timeoutItem.cancel()
        try? transfer.handle.close()

        let actual = sha256File(transfer.partialURL) ?? ""
        let expected = transfer.sha256.isEmpty ? declaredSha.lowercased() : transfer.sha256
        let actualSize = fileSize(transfer.partialURL)

        if expected.isEmpty && transfer.sizeBytes > 0 && Int64(actualSize) != transfer.sizeBytes {
            failTransfer(
                transfer,
                error: .hashMismatch(expected: "\(transfer.sizeBytes) 字节", actual: "\(actualSize) 字节")
            )
            return
        }
        if !expected.isEmpty && actual != expected {
            failTransfer(transfer, error: .hashMismatch(expected: expected, actual: actual))
            return
        }

        switch transfer.target {
        case .script(let versionId):
            // 脚本包正文交给上层安装（TaskCoordinator 安装后自行删除临时文件）。
            sendMediaResult(
                transferId: transferId,
                mediaId: transfer.mediaId,
                ok: true,
                code: nil,
                sizeBytes: actualSize
            )
            logger.info("脚本包接收完成 scriptVersionId=\(versionId)（\(actualSize) 字节）", tag: "Script")
            if let pending = pendingScripts.removeValue(forKey: versionId) {
                pending.timeoutItem?.cancel()
                deliver(.success(transfer.partialURL), pending.completion)
            }

        case .media(let mediaId):
            guard let destination = installToCache(transfer) else {
                sendMediaResult(
                    transferId: transferId,
                    mediaId: mediaId,
                    ok: false,
                    code: "INTERNAL_ERROR",
                    sizeBytes: 0
                )
                failPendingMedia(mediaId, .writeFailed)
                return
            }
            sendMediaResult(
                transferId: transferId,
                mediaId: mediaId,
                ok: true,
                code: nil,
                sizeBytes: actualSize
            )
            logger.info("素材接收完成 mediaId=\(mediaId)（\(actualSize) 字节）→ \(destination.lastPathComponent)", tag: "Media")
            if let pending = pendingMedia.removeValue(forKey: mediaId) {
                pending.timeoutItem?.cancel()
                deliver(.success(destination), pending.completion)
            }
            trimCache()

        case .prewarm:
            guard let destination = installToCache(transfer) else {
                sendMediaResult(
                    transferId: transferId,
                    mediaId: transfer.mediaId,
                    ok: false,
                    code: "INTERNAL_ERROR",
                    sizeBytes: 0
                )
                return
            }
            sendMediaResult(
                transferId: transferId,
                mediaId: transfer.mediaId,
                ok: true,
                code: nil,
                sizeBytes: actualSize
            )
            logger.info("预热素材已落缓存：\(destination.lastPathComponent)", tag: "Media")
            trimCache()
        }
    }

    private func failTransfer(_ transfer: ActiveTransfer, error: DownloadError) {
        logger.error("传输校验失败：\(MediaDownloader.describe(error))", tag: "Media")
        try? FileManager.default.removeItem(at: transfer.partialURL)
        try? FileManager.default.removeItem(at: transfer.sidecarURL)
        sendMediaResult(
            transferId: transfer.transferId.uuidString.lowercased(),
            mediaId: transfer.mediaId,
            ok: false,
            code: "MEDIA_HASH_MISMATCH",
            sizeBytes: 0
        )
        failTarget(transfer.target, error)
    }

    private func expireTransfer(_ transferId: UUID) {
        guard let transfer = active.removeValue(forKey: transferId) else { return }
        try? transfer.handle.close()
        logger.warn(
            "传输 \(transferId.uuidString) 超时，已落盘分片保留供续传（\(fileSize(transfer.partialURL)) 字节）",
            tag: "Media"
        )
        failTarget(transfer.target, .timeout(stage: "MEDIA_TRANSFER"))
    }

    // MARK: - 等待者

    private func resolveScriptPending(versionId: Int64, sha256: String) -> PendingScript? {
        if versionId > 0, let pending = pendingScripts[versionId] {
            return pending
        }
        if !sha256.isEmpty,
           let match = pendingScripts.values.first(where: { $0.request.sha256.lowercased() == sha256 }) {
            return match
        }
        if pendingScripts.count == 1 {
            return pendingScripts.values.first
        }
        return nil
    }

    private func resolveTarget(_ target: Target, url: URL) {
        switch target {
        case .media(let mediaId):
            if let pending = pendingMedia.removeValue(forKey: mediaId) {
                pending.timeoutItem?.cancel()
                deliver(.success(url), pending.completion)
            }
        case .script(let versionId):
            if let pending = pendingScripts.removeValue(forKey: versionId) {
                pending.timeoutItem?.cancel()
                deliver(.success(url), pending.completion)
            }
        case .prewarm:
            break
        }
    }

    private func failTarget(_ target: Target, _ error: DownloadError) {
        switch target {
        case .media(let mediaId):
            failPendingMedia(mediaId, error)
        case .script(let versionId):
            failPendingScript(versionId, error)
        case .prewarm:
            break
        }
    }

    private func failPendingMedia(_ mediaId: Int64, _ error: DownloadError) {
        guard let pending = pendingMedia.removeValue(forKey: mediaId) else { return }
        pending.timeoutItem?.cancel()
        deliver(.failure(error), pending.completion)
    }

    private func failPendingScript(_ versionId: Int64, _ error: DownloadError) {
        guard let pending = pendingScripts.removeValue(forKey: versionId) else { return }
        pending.timeoutItem?.cancel()
        deliver(.failure(error), pending.completion)
    }

    private func deliver<T>(_ result: Result<T, DownloadError>, _ completion: @escaping (Result<T, DownloadError>) -> Void) {
        DispatchQueue.main.async { completion(result) }
    }

    // MARK: - 协议发送

    private func sendReady(transferId: String, accept: Bool, offset: Int, code: String?) {
        var pairs: [String: JSONValue] = [
            "transferId": .string(transferId),
            "accept": .bool(accept),
            "offset": .int(Int64(offset))
        ]
        if let code = code {
            pairs["code"] = .string(code)
        }
        socket.send("MEDIA_READY", body: .object(pairs))
    }

    private func sendMediaResult(
        transferId: String,
        mediaId: Int64,
        ok: Bool,
        code: String?,
        sizeBytes: Int
    ) {
        var pairs: [String: JSONValue] = [
            "transferId": .string(transferId),
            "ok": .bool(ok)
        ]
        if mediaId > 0 {
            pairs["mediaId"] = .int(mediaId)
        }
        if let code = code {
            pairs["code"] = .string(code)
        }
        if sizeBytes > 0 {
            pairs["sizeBytes"] = .int(Int64(sizeBytes))
        }
        socket.send("MEDIA_RESULT", body: .object(pairs))
    }

    // MARK: - 磁盘

    private func storageKey(sha256: String, fallback: String) -> String {
        let normalized = sha256.lowercased()
        if normalized.count == 64 {
            return normalized
        }
        return fallback
    }

    private func resumeOffset(sha256: String, key: String) -> Int {
        let partialURL = partialDirectory.appendingPathComponent("\(key).part")
        let sidecarURL = partialDirectory.appendingPathComponent("\(key).json")
        guard let sidecar = readSidecar(sidecarURL),
              sha256.isEmpty || sidecar.sha256.isEmpty || sidecar.sha256 == sha256.lowercased() else {
            return 0
        }
        return (fileSize(partialURL) / max(1, sidecar.chunkSize)) * max(1, sidecar.chunkSize)
    }

    @discardableResult
    private func installToCache(_ transfer: ActiveTransfer) -> URL? {
        let destination = cacheDirectory.appendingPathComponent(transfer.cacheKey)
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: destination.path) {
            try? fileManager.removeItem(at: destination)
        }
        do {
            try fileManager.moveItem(at: transfer.partialURL, to: destination)
        } catch {
            logger.error("素材落缓存失败：\(error.localizedDescription)", tag: "Media")
            return nil
        }
        try? fileManager.removeItem(at: transfer.sidecarURL)
        return destination
    }

    private func readSidecar(_ url: URL) -> PartialSidecar? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PartialSidecar.self, from: data)
    }

    private func writeSidecar(_ url: URL, _ sidecar: PartialSidecar) {
        guard let data = try? JSONEncoder().encode(sidecar) else { return }
        try? data.write(to: url)
    }

    private func isComplete(_ url: URL, expectedSize: Int64) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        if expectedSize > 0 {
            return Int64(fileSize(url)) == expectedSize
        }
        return true
    }

    private func fileSize(_ url: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.intValue ?? 0
    }

    private func sha256File(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hexDigest([UInt8](data))
    }

    /// 素材缓存治理：先按 TTL 删除过期文件，再按 mtime 从旧到新淘汰到 2 GB 以内（方案 §8）。
    private func trimCache() {
        let fileManager = FileManager.default
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return }

        var total: Int64 = 0
        var entries: [(url: URL, size: Int64, modified: Date)] = []
        let cutoff = Date().addingTimeInterval(-Double(AppConfig.mediaCacheTTLDays) * 86400)

        for url in files {
            let values = try? url.resourceValues(forKeys: keys)
            let size = Int64(values?.fileSize ?? 0)
            let modified = values?.contentModificationDate ?? Date.distantPast
            if modified < cutoff {
                try? fileManager.removeItem(at: url)
                continue
            }
            total += size
            entries.append((url, size, modified))
        }

        guard total > AppConfig.mediaCacheLimitBytes else { return }
        for entry in entries.sorted(by: { $0.modified < $1.modified }) {
            try? fileManager.removeItem(at: entry.url)
            total -= entry.size
            if total <= AppConfig.mediaCacheLimitBytes {
                break
            }
        }
        logger.info("素材缓存已淘汰至 \(total) 字节", tag: "Media")
    }

    // MARK: - 错误描述

    static func describe(_ error: DownloadError) -> String {
        switch error {
        case .notConnected:
            return "连接未就绪"
        case .rejected(let code):
            return "服务端拒绝：\(code)"
        case .timeout(let stage):
            return "\(stage) 超时"
        case .hashMismatch(let expected, let actual):
            return "哈希不符（期望 \(expected)，实际 \(actual)）"
        case .writeFailed:
            return "分片落盘失败"
        case .tooLarge(let size):
            return "文件超过上限（\(size) 字节）"
        }
    }
}
