import Foundation

/// 「今日累计时长」（任务页展示，方案 §8.1「开始任务」页：当前任务状态与今日数据）。
///
/// 口径：本机**任务运行**累计时长，按业务日切分（`Asia/Shanghai`，与服务端对账日切一致）。
/// 落盘 `Documents/Stats/daily-run.json`，App 被杀后当天不会清零；
/// 跨天自动切到新的一天（零点后第一次读写时重置）。
final class DailyRunTracker {
    private struct Snapshot: Codable {
        var date: String
        var seconds: Int
    }

    private let logger: ClientLogger
    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.jwh.emm2.daily-run")
    private let calendar: Calendar

    private var date: String = ""
    private var accumulatedSeconds: Int = 0
    /// 本次运行开始时刻（nil 表示当前不在运行）。
    private var runningSince: Date?
    private var flushTimer: DispatchSourceTimer?

    init(logger: ClientLogger) {
        self.logger = logger

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)!
        self.calendar = calendar
        self.date = DailyRunTracker.dayKey(calendar: calendar, date: Date())

        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let directory = documents.appendingPathComponent("Stats", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.fileURL = directory.appendingPathComponent("daily-run.json")

        load()
    }

    /// 今日累计秒数（运行中会实时累加未落盘的部分）。
    var todaySeconds: Int {
        queue.sync {
            rolloverIfNeededLocked()
            var total = accumulatedSeconds
            if let since = runningSince {
                total += Int(Date().timeIntervalSince(since))
            }
            return total
        }
    }

    /// 开始任务：开始计时并按 30 秒落盘一次（防止被杀丢太多）。
    func start() {
        queue.async {
            self.rolloverIfNeededLocked()
            guard self.runningSince == nil else { return }
            self.runningSince = Date()
            self.startFlushTimerLocked()
            self.logger.debug("今日累计时长开始计时（已累计 \(self.accumulatedSeconds)s）", tag: "Stats")
        }
    }

    /// 停止任务：把本次运行时长并入累计值并落盘。
    func stop() {
        queue.async {
            self.flushLocked()
            self.stopFlushTimerLocked()
            self.persistLocked()
            self.logger.debug("今日累计时长停止计时，合计 \(self.accumulatedSeconds)s", tag: "Stats")
        }
    }

    // MARK: - 内部

    private func startFlushTimerLocked() {
        guard flushTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.flushLocked()
            self.persistLocked()
        }
        timer.resume()
        flushTimer = timer
    }

    private func stopFlushTimerLocked() {
        flushTimer?.cancel()
        flushTimer = nil
    }

    /// 把 `runningSince` 至今的秒数并入累计值（不清 runningSince）。
    private func flushLocked() {
        guard let since = runningSince else { return }
        let elapsed = Int(Date().timeIntervalSince(since))
        guard elapsed > 0 else { return }
        accumulatedSeconds += elapsed
        runningSince = since.addingTimeInterval(TimeInterval(elapsed))
    }

    private func rolloverIfNeededLocked() {
        let today = DailyRunTracker.dayKey(calendar: calendar, date: Date())
        guard today != date else { return }
        logger.info("今日累计时长跨天重置（\(date) → \(today)）", tag: "Stats")
        date = today
        accumulatedSeconds = 0
        runningSince = nil
        stopFlushTimerLocked()
        persistLocked()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else {
            return
        }
        let today = DailyRunTracker.dayKey(calendar: calendar, date: Date())
        guard snapshot.date == today else {
            logger.info("今日累计时长跨天重置（\(snapshot.date) → \(today)）", tag: "Stats")
            return
        }
        date = snapshot.date
        accumulatedSeconds = max(0, snapshot.seconds)
    }

    private func persistLocked() {
        let snapshot = Snapshot(date: date, seconds: max(0, accumulatedSeconds))
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private static func dayKey(calendar: Calendar, date: Date) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 0
        let month = components.month ?? 0
        let day = components.day ?? 0
        return String(format: "%04d-%02d-%02d", year, month, day)
    }
}
