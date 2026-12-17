import Foundation

/// 浏览循环状态机（逻辑与 C# FeedBrowser.RunAsync 一致）
final class Browser {
    private let api: WdaApi
    private let log: (String) -> Void
    private var visited = Set<String>()

    // 浏览参数（与 config.json 默认值一致）
    private let browseCount = 20
    private let minWatchSeconds = 5
    private let maxWatchSeconds = 10
    private let minGapSeconds = 2
    private let maxGapSeconds = 5
    private let maxEmptyRounds = 8

    init(api: WdaApi, log: @escaping (String) -> Void) {
        self.api = api
        self.log = log
    }

    func run() async throws {
        await ensureFeedPage()

        var browsed = 0
        var emptyRounds = 0

        while browsed < browseCount {
            try Task.checkCancellation()

            let xml = try await api.getSource()
            let cells = NoteParser.parse(xml)
            let fresh = cells.filter { !visited.contains($0.key) }

            if fresh.isEmpty {
                emptyRounds += 1
                if emptyRounds > maxEmptyRounds {
                    log("连续多轮没有新笔记，结束浏览")
                    break
                }

                if cells.isEmpty {
                    log("未检测到笔记卡片，尝试返回首页")
                    await ensureFeedPage()
                } else {
                    log("当前屏幕笔记已看完，向上翻页")
                    await scroll()
                    try await Task.sleep(nanoseconds: 2_500_000_000)
                }
                continue
            }

            emptyRounds = 0
            let target = fresh.randomElement()!
            visited.insert(target.key)

            log("[\(browsed + 1)/\(browseCount)] 进入笔记: \(target.title)")
            log("    作者: \(target.author) | 点赞: \(target.likes)")

            await tapInCell(target)

            let watchSeconds = Int.random(in: minWatchSeconds...maxWatchSeconds)
            log("    观看 \(watchSeconds) 秒")
            try await Task.sleep(nanoseconds: UInt64(watchSeconds) * 1_000_000_000)

            await back()
            browsed += 1

            let gapSeconds = Int.random(in: minGapSeconds...maxGapSeconds)
            try await Task.sleep(nanoseconds: UInt64(gapSeconds) * 1_000_000_000)
        }

        log("浏览结束，共浏览 \(browsed) 篇笔记")
    }

    /// 首页校验：不在首页则点左上角返回位（29,48），最多重试 4 次
    private func ensureFeedPage() async {
        for i in 0..<4 {
            guard let xml = try? await api.getSource() else { return }
            if NoteParser.isFeedPage(xml) {
                return
            }
            log("当前不在首页，点击左上角返回 (\(i + 1)/4)")
            try? await api.tap(x: 29, y: 48)
            try? await Task.sleep(nanoseconds: 1_800_000_000)
        }
    }

    /// 详情页返回箭头固定在左上角
    private func back() async {
        try? await api.tap(x: 29, y: 48)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
    }

    /// 卡片区域内 8% 内缩随机点击
    private func tapInCell(_ cell: NoteParser.NoteCell) async {
        let insetX = cell.width * 8 / 100
        let insetY = cell.height * 8 / 100

        let minX = cell.x + insetX
        let maxX = cell.x + cell.width - insetX
        let minY = cell.y + insetY
        let maxY = cell.y + cell.height - insetY

        let px = minX < maxX ? Int.random(in: minX...maxX) : cell.x + cell.width / 2
        let py = minY < maxY ? Int.random(in: minY...maxY) : cell.y + cell.height / 2

        try? await api.tap(x: px, y: py)
    }

    /// 向上翻页
    private func scroll() async {
        let startX = Int.random(in: 100...300)
        let startY = 600 + Int.random(in: 0...40)
        let endY = 200 + Int.random(in: 0...40)
        try? await api.swipe(fromX: startX, fromY: startY, toX: startX, toY: endY, durationMs: 400)
    }
}
