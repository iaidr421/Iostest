import SwiftUI
import UIKit

/// 原生外壳：登录态门控 + 标签栏 + 状态头 + 画中画降级横幅。
///
/// 页面内容全部由 WKWebView 承载（方案 §8.1 WebViewShell），原生只负责：
/// 登录态注入、桥接白名单、状态展示、画中画浮窗与保活。
struct RootView: View {
    let environment: AppEnvironment
    @ObservedObject private var state: AppState

    init(environment: AppEnvironment) {
        self.environment = environment
        self._state = ObservedObject(wrappedValue: environment.state)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            content

            if state.pipFallbackVisible {
                pipBanner
            }
        }
        .onAppear {
            environment.bootstrap()
        }
        .onChange(of: state.taskRunning) { running in
            if running {
                environment.startPictureInPicture()
            } else {
                environment.stopPictureInPicture()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if state.isLoggedIn {
            mainShell
        } else {
            loginShell
        }
    }

    private var mainShell: some View {
        VStack(spacing: 0) {
            statusHeader
            TabView(selection: $state.selectedTab) {
                ForEach(WebPage.tabPages, id: \.self) { page in
                    WebViewShell(page: page, bridge: environment.bridge)
                        .tabItem {
                            Label(page.title, systemImage: RootView.icon(for: page))
                        }
                        .tag(page)
                }
            }
            // PiP 需要一个真实 UIView 承载 AVSampleBufferDisplayLayer。
            PiPHostView(environment: environment)
                .frame(width: 2, height: 2)
                .opacity(0.01)
                .allowsHitTesting(false)
        }
    }

    private var loginShell: some View {
        VStack(spacing: 0) {
            statusHeader
            WebViewShell(page: .login, bridge: environment.bridge)
        }
    }

    private var statusHeader: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(state.connectionStatus)
                    .font(.footnote.weight(.semibold))

                if !state.deviceNo.isEmpty {
                    Text("· \(state.deviceNo)")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Spacer()

                Text(state.wdaReady ? "WDA 就绪" : "WDA 未就绪")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(state.wdaReady ? Color.green.opacity(0.15) : Color.orange.opacity(0.15))
                    .foregroundColor(state.wdaReady ? .green : .orange)
                    .clipShape(Capsule())

                if state.isLoggedIn {
                    Button("退出") {
                        environment.logout()
                    }
                    .font(.caption)
                }
            }

            if !state.taskSummary.isEmpty {
                HStack {
                    Text(state.taskSummary)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Spacer()
                }
            }

            if !state.lastMessage.isEmpty {
                HStack {
                    Text(state.lastMessage)
                        .font(.caption2)
                        .foregroundColor(.red)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private var pipBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "pip")
            Text(state.taskRunning ? "画中画不可用，任务仍在 App 内继续计时" : "画中画不可用")
                .font(.caption)
            Spacer()
        }
        .padding(10)
        .background(Color.orange.opacity(0.9))
        .foregroundColor(.white)
        .cornerRadius(10)
        .padding(12)
    }

    private var statusColor: Color {
        switch state.connectionStatus {
        case "在线":
            return .green
        case "连接中", "鉴权中", "等待重连":
            return .orange
        case "未授权", "已停止":
            return .red
        default:
            return .gray
        }
    }

    private static func icon(for page: WebPage) -> String {
        switch page {
        case .login: return "person.crop.circle"
        case .task: return "play.circle"
        case .withdraw: return "creditcard"
        case .notice: return "megaphone"
        case .support: return "questionmark.circle"
        }
    }
}

/// 给画中画提供宿主 UIView。
private struct PiPHostView: UIViewRepresentable {
    let environment: AppEnvironment

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
        view.backgroundColor = .clear
        environment.pipHostView = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        environment.pipHostView = uiView
    }
}
