import Foundation

enum WdaError: LocalizedError {
    case notReady
    case badResponse

    var errorDescription: String? {
        switch self {
        case .notReady:
            return "等待 WDA 服务超时（请先用电脑执行 ios runwda 启动 WDA）"
        case .badResponse:
            return "WDA 响应格式异常"
        }
    }
}

/// WebDriverAgent HTTP 接口封装（访问手机本机 127.0.0.1:8100）
final class WdaApi {
    private let base = URL(string: "http://127.0.0.1:8100")!
    private(set) var sessionId: String?

    private func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> Data {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 30
        if let body = body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw WdaError.badResponse
        }
        return data
    }

    func checkReady() async throws -> Bool {
        let data = try await request("GET", "status")
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let value = obj?["value"] as? [String: Any]
        return value?["ready"] as? Bool ?? false
    }

    func createSession() async throws -> String {
        let body: [String: Any] = [
            "capabilities": [
                "alwaysMatch": ["shouldWaitForQuiescence": false]
            ]
        ]
        let data = try await request("POST", "session", body: body)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let value = obj?["value"] as? [String: Any], let sid = value["sessionId"] as? String {
            sessionId = sid
            return sid
        }
        if let sid = obj?["sessionId"] as? String {
            sessionId = sid
            return sid
        }
        throw WdaError.badResponse
    }

    func launchApp(_ bundleId: String) async throws {
        guard let sid = sessionId else { throw WdaError.badResponse }
        _ = try await request("POST", "session/\(sid)/wda/apps/launch", body: ["bundleId": bundleId])
    }

    /// 把已运行的目标 App 拉回前台（不重新启动，避免状态丢失）
    func activateApp(_ bundleId: String) async throws {
        guard let sid = sessionId else { throw WdaError.badResponse }
        _ = try await request("POST", "session/\(sid)/wda/apps/activate", body: ["bundleId": bundleId])
    }

    func getSource() async throws -> String {
        guard let sid = sessionId else { throw WdaError.badResponse }
        let data = try await request("GET", "session/\(sid)/source")
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let xml = obj?["value"] as? String else {
            throw WdaError.badResponse
        }
        return xml
    }

    /// W3C actions 点击（与 C# 端已验证格式一致）
    func tap(x: Int, y: Int) async throws {
        guard let sid = sessionId else { throw WdaError.badResponse }
        let body: [String: Any] = [
            "actions": [[
                "type": "pointer",
                "id": "finger1",
                "parameters": ["pointerType": "touch"],
                "actions": [
                    ["type": "pointerMove", "duration": 0, "x": x, "y": y],
                    ["type": "pointerDown", "button": 0],
                    ["type": "pause", "duration": 0.05],
                    ["type": "pointerUp", "button": 0]
                ]
            ]]
        ]
        _ = try await request("POST", "session/\(sid)/actions", body: body)
    }

    func swipe(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMs: Int) async throws {
        guard let sid = sessionId else { throw WdaError.badResponse }
        let body: [String: Any] = [
            "actions": [[
                "type": "pointer",
                "id": "finger1",
                "parameters": ["pointerType": "touch"],
                "actions": [
                    ["type": "pointerMove", "duration": 0, "x": fromX, "y": fromY],
                    ["type": "pointerDown", "button": 0],
                    ["type": "pointerMove", "duration": durationMs, "x": toX, "y": toY],
                    ["type": "pointerUp", "button": 0]
                ]
            ]]
        ]
        _ = try await request("POST", "session/\(sid)/actions", body: body)
    }

    func deleteSession() async {
        guard let sid = sessionId else { return }
        try? await request("DELETE", "session/\(sid)")
        sessionId = nil
    }
}
