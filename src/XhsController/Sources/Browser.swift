import Foundation

/// 浏览循环状态机（逻辑与 C# FeedBrowser.RunAsync 一致）
final class Browser {
    private let api: WdaApi
    private let log: (String) -> Void
    private var visited = Set<String>()

    private let appBundleId = "com.xingin.discover"

    // 实测 iPhone 8 逻辑分辨率
    private let screenWidth = 375
    private let screenHeight = 667
    /// 底部 Tab 栏高度，卡片点击需避开
    private let bottomBarHeight = 60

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
        await backToFeedPage()

        var browsed = 0
        var emptyRounds = 0

        while browsed < browseCount {
            try Task.checkCancellation()

            // 每轮先把小红书拉回前台，避免 App 切走导致解析到别的界面
            try? await api.activateApp(appBundleId)
            try? await Task.sleep(nanoseconds: 800_000_000)

            guard let xml = try? await api.getSource() else {
                emptyRounds += 1
                if emptyRounds > maxEmptyRounds {
                    log("连续多轮无法读取界面，结束浏览")
                    break
                }
                log("读取界面失败，重试")
                try await Task.sleep(nanoseconds: 1_500_000_000)
                continue
            }

            let cells = NoteParser.parse(xml).filter { isTappable($0) }
            let fresh = cells.filter { !visited.contains($0.key) }

            if fresh.isEmpty {
                emptyRounds += 1
                if emptyRounds > maxEmptyRounds {
                    log("连续多轮没有新笔记，结束浏览")
                    break
                }

                if cells.isEmpty {
                    log("未检测到笔记卡片，尝试返回首页")
                    await backToFeedPage()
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

            let returned = await backToFeedPage()
            if !returned {
                log("⚠️ 未能确认回到首页，继续尝试")
            }
            browsed += 1

            let gapSeconds = Int.random(in: minGapSeconds...maxGapSeconds)
            try await Task.sleep(nanoseconds: UInt64(gapSeconds) * 1_000_000_000)
        }

        log("浏览结束，共浏览 \(browsed) 篇笔记")
    }

    /// 回到首页：优先点「返回」按钮，其次左边缘右滑，最后点底部首页 Tab
    @discardableResult
    private func backToFeedPage() async -> Bool {
        for i in 0..<4 {
            guard let xml = try? await api.getSource() else { return false }
            if NoteParser.isFeedPage(xml) {
                return true
            }

            if let p = NoteParser.backButtonCenter(xml) {
                log("点击「返回」按钮 (\(i + 1)/4)")
                try? await api.tap(x: p.x, y: p.y)
            } else {
                log("左边缘右滑返回 (\(i + 1)/4)")
                await edgeSwipeBack()
            }
            try? await Task.sleep(nanoseconds: 1_800_000_000)
        }

        log("兜底：激活小红书并点击底部「首页」")
        try? await api.activateApp(appBundleId)
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        try? await api.tap(x: 37, y: 645)
        try? await Task.sleep(nanoseconds: 2_000_000_000)

        if let xml = try? await api.getSource(), NoteParser.isFeedPage(xml) {
            return true
        }
        return false
    }

    /// 左边缘右滑返回手势
    private func edgeSwipeBack() async {
        let y = Int.random(in: 280...420)
        let toX = Int.random(in: 240...290)
        try? await api.swipe(fromX: 2, fromY: y, toX: toX, toY: y, durationMs: 350)
    }

    /// 卡片必须大部分可见，且不能压在底部 Tab 栏上
    private func isTappable(_ cell: NoteParser.NoteCell) -> Bool {
        let top = max(0, cell.y)
        let bottom = min(screenHeight - bottomBarHeight, cell.y + cell.height)
        let visibleHeight = bottom - top
        guard visibleHeight > 0, cell.width > 0, cell.height > 0 else { return false }
        return Double(visibleHeight) / Double(cell.height) >= 0.6
    }

    /// 卡片区域内 8% 内缩随机点击（坐标裁剪到可见区域）
    private func tapInCell(_ cell: NoteParser.NoteCell) async {
        let insetX = cell.width * 8 / 100
        let insetY = cell.height * 8 / 100

        let minX = max(cell.x + insetX, 8)
        let maxX = min(cell.x + cell.width - insetX, screenWidth - 8)
        let minY = max(cell.y + insetY, 60)
        let maxY = min(cell.y + cell.height - insetY, screenHeight - bottomBarHeight - 8)

        guard minX < maxX, minY < maxY else {
            let cx = min(max(cell.x + cell.width / 2, 8), screenWidth - 8)
            let cy = min(max(cell.y + cell.height / 2, 60), screenHeight - bottomBarHeight - 8)
            try? await api.tap(x: cx, y: cy)
            return
        }

        try? await api.tap(x: Int.random(in: minX...maxX), y: Int.random(in: minY...maxY))
    }

    /// 向上翻页
    private func scroll() async {
        let startX = Int.random(in: 100...300)
        let startY = 600 + Int.random(in: 0...40)
        let endY = 200 + Int.random(in: 0...40)
        try? await api.swipe(fromX: startX, fromY: startY, toX: startX, toY: endY, durationMs: 400)
    }
}
