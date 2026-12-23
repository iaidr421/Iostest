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
    @Published var exporting: Bool = false

    private let api = WdaApi()
    private let exporter = IpaExporter()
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

    /// 导出小红书 IPA 并通过 HTTP 服务分享
    func exportIpa() {
        guard !exporting else { return }
        exporting = true
        status = "正在导出..."
        log("开始导出小红书 IPA")

        Task {
            do {
                // TrollStore root 权限，直接读文件系统
                let ipaURL = try exporter.exportIpa(bundleId: "com.xingin.discover", log: log)
                try exporter.startServer(log: log)
                status = "等待下载"
                log("下载地址: http://\(getDeviceIP()):\(exporter.serverPort)/\(ipaURL.lastPathComponent)")
                log("下载完成后可点击「停止导出」关闭服务")
            } catch {
                log("导出失败: " + error.localizedDescription)
                status = "导出出错"
            }
            exporting = false
        }
    }

    func stopExport() {
        exporter.stopServer()
        status = "就绪"
        log("HTTP 服务已关闭")
    }

    private func getDeviceIP() -> String {
        var address = "手机IP"
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return address }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family
            if addrFamily == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name == "en0" {
                    var addr = interface.ifa_addr.pointee
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(&addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                                &hostname, socklen_t(hostname.count),
                                nil, 0, NI_NUMERICHOST)
                    address = String(cString: hostname)
                }
            }
        }
        return address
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

            HStack(spacing: 16) {
                Button(action: state.exportIpa) {
                    Text("导出 IPA")
                        .frame(width: 120, height: 36)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(state.exporting || state.running)

                Button(action: state.stopExport) {
                    Text("停止导出")
                        .frame(width: 100, height: 36)
                }
                .buttonStyle(.bordered)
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
