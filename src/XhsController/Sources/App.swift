import SwiftUI
import AVFoundation

@main
struct XhsControllerApp: App {
    var body: some Scene {
        WindowGroup {
            HomeView()
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var status: String = "就绪"
    @Published var logs: String = ""
    @Published var running: Bool = false

    private let api = WdaApi()
    private var task: Task<Void, Never>?

    func start() {
        guard !running else { return }
        running = true
        status = "运行中"
        logs = ""

        task = Task {
            do {
                log("检查 WDA 服务...")
                try await waitForWda()
                log("WDA 就绪")

                _ = try await api.createSession()
                log("会话已创建")

                try KeepAlive.shared.start()
                log("后台保活已开启（可按 Home 键切走）")

                try await api.launchApp("com.xingin.discover")
                log("已启动小红书，等待 3 秒")
                try await Task.sleep(nanoseconds: 3_000_000_000)

                let browser = Browser(api: api, log: log)
                try await browser.run()
                status = "已完成"
            } catch is CancellationError {
                log("用户已停止")
                status = "已停止"
            } catch {
                log("失败: " + error.localizedDescription)
                status = "出错"
            }
            try? await api.deleteSession()
            KeepAlive.shared.stop()
            running = false
        }
    }

    func stop() {
        task?.cancel()
        status = "正在停止..."
    }

    /// 等待 WDA 就绪：每 2 秒探测一次，最多等 5 分钟（可用「停止」中断）
    private func waitForWda(timeoutSeconds: Int = 300) async throws {
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        var attempt = 0

        while true {
            try Task.checkCancellation()

            if (try? await api.checkReady()) == true {
                status = "运行中"
                return
            }

            attempt += 1
            if Date() >= deadline {
                throw WdaError.notReady
            }

            status = "等待 WDA 服务"
            if attempt == 1 {
                log("等待 WDA 服务（请先用电脑执行 ios runwda 启动 WDA），每 2 秒重试，最长 5 分钟")
            } else if attempt % 15 == 0 {
                log("仍在等待 WDA 服务，已等待 \(attempt * 2) 秒")
            }

            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func log(_ text: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        logs += formatter.string(from: Date()) + "  " + text + "\n"
    }
}

struct HomeView: View {
    @StateObject private var state = AppState()

    var body: some View {
        VStack(spacing: 12) {
            Text("小红书自动浏览控制器")
                .font(.title2)
                .bold()
                .padding(.top, 8)

            Text(state.status)
                .font(.subheadline)
                .foregroundColor(.secondary)

            HStack(spacing: 16) {
                Button(action: state.start) {
                    Text("启动浏览")
                        .frame(width: 120, height: 42)
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.running)

                Button(action: state.stop) {
                    Text("停止")
                        .frame(width: 100, height: 42)
                }
                .buttonStyle(.bordered)
                .disabled(!state.running)
            }

            ScrollView {
                Text(state.logs)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(Color.black)
            .foregroundColor(Color.green)
            .cornerRadius(8)
            .padding(.horizontal, 12)
        }
        .padding(.bottom, 8)
    }
}
