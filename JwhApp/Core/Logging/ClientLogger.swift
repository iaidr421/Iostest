import Foundation

/// 客户端本地日志（方案 §8.1 ClientLogger、清单第 20/31/38 条）。
///
/// - 按天滚动：`Logs/yyyy-MM-dd.log`；
/// - 只保留 3 天，每天 03:00 清理；
/// - 成功默认不上报；任务失败时导出「执行前 10 分钟至当前」的日志文本（上报流程留待 P5 二进制通道）。
final class ClientLogger {
    enum Level: String, Equatable, Comparable {
        case debug = "D"
        case info = "I"
        case warn = "W"
        case error = "E"

        private var order: Int {
            switch self {
            case .debug: return 0
            case .info: return 1
            case .warn: return 2
            case .error: return 3
            }
        }

        static func < (lhs: Level, rhs: Level) -> Bool {
            lhs.order < rhs.order
        }
    }

    /// 日志目录：`Documents/Logs`。
    let directory: URL
    private let queue = DispatchQueue(label: "com.jwh.emm2.logger")
    private let fileManager: FileManager
    private var cleanupTimer: DispatchSourceTimer?

    /// 需要脱敏的字符串（设备密钥、口令等），注册后写入日志时自动替换为 ***。
    private var secrets: [String] = []
    private let secretLock = NSLock()

    /// 最低落盘级别。
    var minimumLevel: Level = .info

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    init(directory: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        if let directory = directory {
            self.directory = directory
        } else {
            let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.directory = documents.appendingPathComponent("Logs", isDirectory: true)
        }
        try? fileManager.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    // MARK: - 写入

    func debug(_ message: String, tag: String = "App") {
        write(.debug, message, tag: tag)
    }

    func info(_ message: String, tag: String = "App") {
        write(.info, message, tag: tag)
    }

    func warn(_ message: String, tag: String = "App") {
        write(.warn, message, tag: tag)
    }

    func error(_ message: String, tag: String = "App") {
        write(.error, message, tag: tag)
    }

    func registerSecret(_ value: String?) {
        guard let value = value, value.count >= 6 else { return }
        secretLock.lock()
        defer { secretLock.unlock() }
        if !secrets.contains(value) {
            secrets.append(value)
        }
    }

    private func write(_ level: Level, _ message: String, tag: String, now: Date = Date()) {
        guard level >= minimumLevel else { return }

        let masked = mask(message)
        let timestamp = ClientLogger.timestampFormatter.string(from: now)
        let line = "\(timestamp) [\(level.rawValue)] [\(tag)] \(masked)\n"

        queue.async {
            let url = self.logFileURL(for: now)
            self.append(line, to: url)
        }
    }

    private func append(_ line: String, to url: URL) {
        guard let data = line.data(using: .utf8) else { return }
        if !fileManager.fileExists(atPath: url.path) {
            fileManager.createFile(atPath: url.path, contents: data)
            return
        }

        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        handle.write(data)
    }

    private func mask(_ message: String) -> String {
        secretLock.lock()
        let snapshot = secrets
        secretLock.unlock()

        var result = message
        for secret in snapshot where !secret.isEmpty {
            result = result.replacingOccurrences(of: secret, with: "***")
        }
        return result
    }

    // MARK: - 文件位置与清理

    /// 指定日期的日志文件路径。
    func logFileURL(for date: Date) -> URL {
        let day = ClientLogger.dayFormatter.string(from: date)
        return directory.appendingPathComponent("\(day).log")
    }

    /// 清理超过保留天数的日志（默认 3 天）。
    func purgeExpiredLogs(retentionDays: Int = AppConfig.logRetentionDays, now: Date = Date()) {
        let calendar = Calendar.current
        guard let deadline = calendar.date(byAdding: .day, value: -retentionDays, to: calendar.startOfDay(for: now)) else {
            return
        }

        queue.async {
            guard let files = try? self.fileManager.contentsOfDirectory(
                at: self.directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }

            for file in files where file.pathExtension == "log" {
                let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                let modified = values?.contentModificationDate ?? Date.distantPast
                if modified < deadline {
                    try? self.fileManager.removeItem(at: file)
                }
            }
        }
    }

    /// 启动每天 03:00 的清理任务。
    func startDailyCleanup(hour: Int = AppConfig.logCleanupHour) {
        cleanupTimer?.cancel()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: nextCleanupDate(hour: hour), repeating: 24 * 60 * 60)
        timer.setEventHandler { [weak self] in
            self?.purgeExpiredLogs()
        }
        timer.resume()
        cleanupTimer = timer
    }

    private func nextCleanupDate(hour: Int, now: Date = Date()) -> DispatchTime {
        let calendar = Calendar.current
        var components = calendar.dateComponents([.year, .month, .day], from: now)
        components.hour = hour
        components.minute = 0
        components.second = 0

        var target = calendar.date(from: components) ?? now.addingTimeInterval(3600)
        if target <= now {
            target = calendar.date(byAdding: .day, value: 1, to: target) ?? target.addingTimeInterval(86400)
        }

        let interval = target.timeIntervalSince(now)
        return .now() + max(1, interval)
    }

    // MARK: - 读取与导出

    /// 读取最近 N 分钟的日志文本（失败上报用，方案 §7.4 ctx.log / 清单第 38 条）。
    func recentLogText(minutes: Int, now: Date = Date()) -> String {
        let since = now.addingTimeInterval(TimeInterval(-minutes * 60))
        var result = ""
        let calendar = Calendar.current
        let days = Set([
            calendar.startOfDay(for: since),
            calendar.startOfDay(for: now)
        ])

        for day in days.sorted() {
            let url = logFileURL(for: day)
            guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in content.split(separator: "\n", omittingEmptySubsequences: true) {
                guard line.count > 24 else { continue }
                let stamp = String(line.prefix(24))
                if let date = ClientLogger.timestampFormatter.date(from: stamp), date >= since {
                    result += line + "\n"
                }
            }
        }
        return result
    }

    /// 导出最近 N 分钟日志到临时文件，返回路径。
    ///
    /// 占位：真正的上报要走 `MEDIA_BEGIN(purpose=log)` + 二进制分片（方案 §5.2.2），
    /// 二进制通道在服务端 P5 阶段才启用，这里只落本地文件并返回路径。
    func exportRecentLog(minutes: Int, now: Date = Date()) -> URL? {
        let text = recentLogText(minutes: minutes, now: now)
        guard !text.isEmpty else { return nil }

        let name = "client-log-\(Int(now.timeIntervalSince1970)).log"
        let url = directory.appendingPathComponent(name)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }
}
