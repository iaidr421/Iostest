import Foundation

/// 设备 → 服务端的文件上传通道（方案 §5.2.2、§5.11）。
///
/// 时序固定为 `MEDIA_BEGIN` → 分片二进制帧 → `MEDIA_END` → `MEDIA_RESULT`：
/// 分片先落服务端暂存目录再由其转存 OBS，客户端只拿 `transferId`（与回填的 `mediaId`）。
/// 失败路径的「失败截图 + 控件树 + 日志文本」都走这里。
final class MediaUploader {
    struct Receipt: Equatable {
        var transferId: String
        var mediaId: Int64?
    }

    enum UploadError: Error, Equatable {
        case fileUnreadable
        case tooLarge(purpose: String, sizeBytes: Int)
        case rejected(code: String)
        case timeout(stage: String)
        case sendFailed
    }

    private let socket: SocketClient
    private let logger: ClientLogger

    init(socket: SocketClient, logger: ClientLogger) {
        self.socket = socket
        self.logger = logger
    }

    /// 单文件上限（方案 §5.2.2）：截图 10 MB、控件树 5 MB、日志文本 10 MB、脚本包 2 MB、素材 20 MB。
    static func sizeLimit(purpose: String) -> Int {
        switch purpose {
        case "evidence":
            return 10 * 1024 * 1024
        case "source":
            return 5 * 1024 * 1024
        case "log":
            return 10 * 1024 * 1024
        case "script":
            return 2 * 1024 * 1024
        default:
            return 20 * 1024 * 1024
        }
    }

    /// 上传一个本地文件。`completion` 一定在主线程回调。
    func upload(
        fileURL: URL,
        purpose: String,
        mime: String,
        taskId: Int64,
        attemptId: Int64,
        completion: @escaping (Result<Receipt, UploadError>) -> Void
    ) {
        guard let data = try? Data(contentsOf: fileURL) else {
            logger.error("证据文件读取失败：\(fileURL.lastPathComponent)", tag: "Media")
            deliver(.failure(.fileUnreadable), completion)
            return
        }

        let limit = MediaUploader.sizeLimit(purpose: purpose)
        guard data.count <= limit else {
            logger.error("\(purpose) 文件超限：\(data.count) > \(limit) 字节", tag: "Media")
            deliver(.failure(.tooLarge(purpose: purpose, sizeBytes: data.count)), completion)
            return
        }

        let transferId = UUID().uuidString.lowercased()
        let sha256 = SHA256.hexDigest([UInt8](data))
        let chunkSize = BinaryFrame.recommendedChunkSize

        let beginBody = JSONValue.object([
            "transferId": .string(transferId),
            "purpose": .string(purpose),
            "taskId": .int(taskId),
            "attemptId": .int(attemptId),
            "mime": .string(mime),
            "sizeBytes": .int(Int64(data.count)),
            "sha256": .string(sha256),
            "chunkSize": .int(Int64(chunkSize))
        ])

        logger.info("开始上传 \(purpose) \(fileURL.lastPathComponent)（\(data.count) 字节）", tag: "Media")

        socket.request("MEDIA_BEGIN", body: beginBody, timeout: 15) { [weak self] response in
            guard let self = self else { return }
            guard let response = response else {
                self.deliver(.failure(.timeout(stage: "MEDIA_READY")), completion)
                return
            }
            if response.type == "ERROR" {
                let code = response.body["code"]?.stringValue ?? "INTERNAL_ERROR"
                self.deliver(.failure(.rejected(code: code)), completion)
                return
            }
            if response.body["accept"]?.boolValue == false {
                self.deliver(.failure(.rejected(code: "MEDIA_REJECTED")), completion)
                return
            }

            let offset = Int(response.body["offset"]?.intValue ?? 0)
            let tail = data.dropFirst(max(0, min(offset, data.count)))
            let frames = MediaUploader.frames(
                for: Data(tail),
                transferId: transferId,
                baseIndex: offset / chunkSize,
                chunkSize: chunkSize
            )

            self.sendFrames(frames, index: 0) { sent in
                guard sent else {
                    self.deliver(.failure(.sendFailed), completion)
                    return
                }
                self.sendEnd(
                    transferId: transferId,
                    chunkCount: frames.count,
                    sizeBytes: data.count,
                    sha256: sha256,
                    completion: completion
                )
            }
        }
    }

    // MARK: - 内部

    private func sendEnd(
        transferId: String,
        chunkCount: Int,
        sizeBytes: Int,
        sha256: String,
        completion: @escaping (Result<Receipt, UploadError>) -> Void
    ) {
        let body = JSONValue.object([
            "transferId": .string(transferId),
            "chunks": .int(Int64(chunkCount)),
            "sizeBytes": .int(Int64(sizeBytes)),
            "sha256": .string(sha256)
        ])

        socket.request("MEDIA_END", body: body, timeout: 30) { [weak self] response in
            guard let self = self else { return }
            guard let response = response else {
                self.deliver(.failure(.timeout(stage: "MEDIA_RESULT")), completion)
                return
            }
            if response.type == "ERROR" {
                let code = response.body["code"]?.stringValue ?? "INTERNAL_ERROR"
                self.deliver(.failure(.rejected(code: code)), completion)
                return
            }
            guard response.body["ok"]?.boolValue ?? true else {
                let code = response.body["code"]?.stringValue ?? "MEDIA_HASH_MISMATCH"
                self.deliver(.failure(.rejected(code: code)), completion)
                return
            }

            let mediaId = response.body["mediaId"]?.intValue
            self.logger.info("上传完成 transferId=\(transferId) mediaId=\(mediaId.map(String.init) ?? "-")", tag: "Media")
            self.deliver(.success(Receipt(transferId: transferId, mediaId: mediaId)), completion)
        }
    }

    private func sendFrames(_ frames: [BinaryFrame], index: Int, completion: @escaping (Bool) -> Void) {
        guard index < frames.count else {
            completion(true)
            return
        }
        socket.sendBinary(frames[index].encoded()) { [weak self] sent in
            guard let self = self else { return }
            guard sent else {
                self.logger.warn("分片 \(index)/\(frames.count) 发送失败", tag: "Media")
                completion(false)
                return
            }
            self.sendFrames(frames, index: index + 1, completion: completion)
        }
    }

    /// 按续传偏移切分片：`chunkIndex` 从上次已落盘的偏移继续（方案 §5.2.2 断点续传）。
    private static func frames(for data: Data, transferId: String, baseIndex: Int, chunkSize: Int) -> [BinaryFrame] {
        let uuid = UUID(uuidString: transferId) ?? UUID()
        let base = UInt32(max(0, baseIndex))
        return BinaryFrame.slice(data, transferId: uuid, chunkSize: chunkSize).map { frame in
            var updated = frame
            updated.chunkIndex += base
            updated.chunkCount += base
            return updated
        }
    }

    private func deliver(_ result: Result<Receipt, UploadError>, _ completion: @escaping (Result<Receipt, UploadError>) -> Void) {
        DispatchQueue.main.async { completion(result) }
    }
}
