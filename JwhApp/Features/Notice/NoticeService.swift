import Foundation

/// 「通知公告」页数据（方案 §8.1、§4.4.34、`GET /api/v1/notices`）。
///
/// 职责：
/// - 用 `webToken` 拉取公告列表（服务端只返回已发布且在有效期内的公告）；
/// - 已读明细按 `announcementId` **只在客户端本地记录**（方案 §4.4.34：服务端只累计 `readCount`）；
/// - 「全部已读」由页面调 `markNoticesRead` 回写原生，原生持久化后推 `noticeUpdated`。
final class NoticeService {
    struct Notice {
        var id: String
        var title: String
        var content: String
        var tag: String
        var publishedAt: String
        var unread: Bool

        var summary: String {
            let flat = content.replacingOccurrences(of: "\n", with: " ")
            return flat.count > 80 ? String(flat.prefix(80)) + "…" : flat
        }

        var jsonValue: JSONValue {
            .object([
                "id": .string(id),
                "announcementId": .string(id),
                "title": .string(title),
                "content": .string(content),
                "tag": .string(tag),
                "summary": .string(summary),
                "time": .string(publishedAt),
                "publishedAt": .string(publishedAt),
                "unread": .bool(unread)
            ])
        }
    }

    private let logger: ClientLogger
    private let tokenService: WebTokenService
    private let secureStore: SecureStore
    private let session: URLSession
    private let readFileURL: URL
    private let queue = DispatchQueue(label: "com.jwh.emm2.notice")

    private var notices: [Notice] = []
    private var readIds: Set<String> = []
    private var fetchedAt: Int64 = 0
    private var fetching = false

    /// 未读数或列表变化（主线程回调，供 `noticeUpdated` 事件与角标使用）。
    var onChange: ((Int) -> Void)?

    init(logger: ClientLogger, tokenService: WebTokenService, secureStore: SecureStore) {
        self.logger = logger
        self.tokenService = tokenService
        self.secureStore = secureStore

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)

        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let directory = documents.appendingPathComponent("Notices", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.readFileURL = directory.appendingPathComponent("read.json")

        loadReadState()
    }

    var unreadCount: Int {
        queue.sync { notices.filter { $0.unread }.count }
    }

    /// 页面载荷（`getNotices` 与 `noticeUpdated` 共用）。
    func payload() -> JSONValue {
        queue.sync { payloadLocked() }
    }

    /// 已在本队列上时使用（避免 `queue.sync` 自锁）。
    private func payloadLocked() -> JSONValue {
        JSONValue.object([
            "items": .array(notices.map { $0.jsonValue }),
            "unread": .int(Int64(notices.filter { $0.unread }.count)),
            "fetchedAt": .int(fetchedAt),
            "total": .int(Int64(notices.count))
        ])
    }

    /// 拉取公告列表（页面进入、下拉刷新、心跳 `hasPending` 触发）。
    func refresh(completion: ((JSONValue) -> Void)? = nil) {
        guard AppConfig.webAPIBaseURL != nil else {
            logger.debug("未配置页面接口地址，公告列表走本地空列表", tag: "Notice")
            completion?(payload())
            return
        }

        queue.async {
            guard !self.fetching else { return }
            self.fetching = true

            self.tokenService.ensure { token in
                self.queue.async {
                    guard let token = token else {
                        self.fetching = false
                        self.logger.warn("没有可用 webToken，公告列表未刷新", tag: "Notice")
                        completion?(self.payloadLocked())
                        return
                    }
                    self.request(token: token, completion: completion)
                }
            }
        }
    }

    /// 「全部已读」回写原生：`ids` 为空表示当前列表全部标为已读。
    @discardableResult
    func markRead(ids: [String]) -> JSONValue {
        queue.sync {
            let targets = ids.isEmpty ? notices.map { $0.id } : ids
            for id in targets where !id.isEmpty {
                readIds.insert(id)
            }
            for index in notices.indices where targets.contains(notices[index].id) {
                notices[index].unread = false
            }
            persistReadState()

            let unread = notices.filter { $0.unread }.count
            logger.info("公告已读回写：本次 \(targets.count) 条，剩余未读 \(unread)", tag: "Notice")
            DispatchQueue.main.async {
                self.onChange?(unread)
            }

            return JSONValue.object([
                "items": .array(notices.map { $0.jsonValue }),
                "unread": .int(Int64(unread)),
                "updated": .int(Int64(targets.count))
            ])
        }
    }

    /// 单条已读（页面打开详情时调用）。
    @discardableResult
    func markRead(id: String) -> JSONValue {
        markRead(ids: [id])
    }

    /// 退出登录时清空（公告按用户范围下发，不同账号不能复用已读状态）。
    func clear() {
        queue.async {
            self.notices.removeAll()
            self.readIds.removeAll()
            self.fetchedAt = 0
            try? FileManager.default.removeItem(at: self.readFileURL)
        }
    }

    // MARK: - 网络

    private func request(token: String, completion: ((JSONValue) -> Void)?) {
        guard let base = AppConfig.webAPIBaseURL,
              let url = URL(string: "/api/v1/notices?page=1&pageSize=50", relativeTo: base) else {
            fetching = false
            completion?(payloadLocked())
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            self.queue.async {
                self.fetching = false

                if let error = error {
                    self.logger.warn("公告列表请求失败：\(error.localizedDescription)", tag: "Notice")
                    completion?(self.payloadLocked())
                    return
                }
                guard let http = response as? HTTPURLResponse, let data = data else {
                    completion?(self.payloadLocked())
                    return
                }
                guard (200...299).contains(http.statusCode) else {
                    let text = String(data: data, encoding: .utf8) ?? ""
                    self.logger.warn("公告列表被拒（HTTP \(http.statusCode)）：\(text.prefix(200))", tag: "Notice")
                    completion?(self.payloadLocked())
                    return
                }

                let parsed = self.parse(data)
                self.notices = parsed
                self.fetchedAt = Envelope.nowMilliseconds()
                self.persistReadState()

                let unread = self.notices.filter { $0.unread }.count
                self.logger.info("公告列表已刷新：\(self.notices.count) 条，未读 \(unread)", tag: "Notice")

                DispatchQueue.main.async {
                    self.onChange?(unread)
                }
                completion?(self.payloadLocked())
            }
        }.resume()
    }

    private func parse(_ data: Data) -> [Notice] {
        guard let root = JSONValue.parse(data) else { return [] }
        let payload = root["data"] ?? root
        let items = payload["items"]?.arrayValue ?? payload.arrayValue ?? []

        return items.compactMap { item in
            guard let title = item["title"]?.stringValue else { return nil }
            let id = item["announcementId"]?.stringValue
                ?? item["id"]?.stringValue
                ?? String(SHA256.hexDigest(title).prefix(16))
            let scope = Int(item["scope"]?.intValue ?? 10)

            return Notice(
                id: id,
                title: title,
                content: item["content"]?.stringValue ?? "",
                tag: scope == 30 ? "任务" : "公告",
                publishedAt: item["publishAt"]?.stringValue ?? item["publishedAt"]?.stringValue ?? "",
                unread: !readIds.contains(id)
            )
        }
    }

    // MARK: - 已读明细

    private func loadReadState() {
        guard let data = try? Data(contentsOf: readFileURL),
              let value = JSONValue.parse(data),
              let ids = value["ids"]?.arrayValue else {
            return
        }
        readIds = Set(ids.compactMap { $0.stringValue })
    }

    private func persistReadState() {
        let payload = JSONValue.object(["ids": .array(readIds.sorted().map { .string($0) })])
        try? payload.canonicalJSONData.write(to: readFileURL, options: .atomic)
    }
}
