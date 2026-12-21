import Foundation

/// 设备上各平台账号与登录态（方案 §5.3 `ACCOUNT_STATE`、§4.4.7）。
///
/// 上报时机（方案 §5.3：状态变化时单独发送，不塞进心跳）：
/// - 脚本通过 `ctx.account.report(...)` 发现账号登录态变化时立即上报（同一事件 2 秒内合并）；
/// - 每次 `HELLO_OK` 后补发最近一次快照（重连/重启后服务端能重新拿到当前登录态）。
///
/// 本地只保留「最近一次有效快照」（`Documents/Accounts/accounts.json`），不含密码与 Cookie。
struct AccountStateReport: Codable, Equatable {
    /// 服务端账号 id（可选，脚本一般不知道；留空由服务端按 Platform + AccountRef/AccountName 定位）。
    var accountId: String
    /// 平台账号显示名（昵称）。
    var accountName: String
    /// 平台内稳定标识（如小红书号、抖音号）。
    var accountRef: String
    /// 平台枚举（与 `PlatformAccount.Platform` 一致，由脚本按平台填写）。
    var platform: Int
    /// 登录态：0 未知 / 10 已登录 / 20 未登录 / 30 需验证（附录 A `PlatformAccount.LoginStatus`）。
    var loginStatus: Int
    var checkedAt: Int64

    var jsonValue: JSONValue {
        .object([
            "accountId": .string(accountId),
            "accountName": .string(accountName),
            "accountRef": .string(accountRef),
            "platform": .int(Int64(platform)),
            "loginStatus": .int(Int64(loginStatus)),
            "checkedAt": .int(checkedAt)
        ])
    }
}

/// `ACCOUNT_STATE` 上报器：本地快照 + 变更合并 + 重连补发。
final class AccountStateReporter {
    private let socket: SocketClient
    private let logger: ClientLogger
    private let secureStore: SecureStore
    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.jwh.emm2.account-state")

    private var accounts: [AccountStateReport] = []
    private var dirty = false
    private var sending = false
    private var scheduled: DispatchWorkItem?

    /// 合并窗口：2 秒内的多次状态变化只发一帧（脚本循环里改账号不会打爆连接）。
    private let mergeWindow: TimeInterval = 2

    init(socket: SocketClient, logger: ClientLogger, secureStore: SecureStore) {
        self.socket = socket
        self.logger = logger
        self.secureStore = secureStore

        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let directory = documents.appendingPathComponent("Accounts", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.fileURL = directory.appendingPathComponent("accounts.json")

        load()
    }

    /// 脚本上报一条账号状态。
    func report(_ report: AccountStateReport) {
        queue.async {
            var item = report
            if item.checkedAt <= 0 {
                item.checkedAt = Envelope.nowMilliseconds()
            }
            if item.accountName.isEmpty {
                item.accountName = item.accountRef
            }
            guard !item.accountName.isEmpty || !item.accountRef.isEmpty else {
                self.logger.warn("ACCOUNT_STATE 上报缺少账号名与账号标识，已忽略", tag: "Account")
                return
            }

            if let index = self.accounts.firstIndex(where: { self.sameAccount($0, item) }) {
                // 状态没变就不重复上报（方案 §5.3：状态变化时才发）。
                if self.accounts[index].loginStatus == item.loginStatus,
                   self.accounts[index].accountName == item.accountName {
                    self.accounts[index].checkedAt = item.checkedAt
                    self.persist()
                    return
                }
                self.accounts[index] = item
            } else {
                self.accounts.append(item)
            }

            self.dirty = true
            self.persist()
            self.scheduleSend()
        }
    }

    /// `HELLO_OK` 后调用：重连后补发最近一次快照。
    func resendAfterHello() {
        queue.async {
            guard !self.accounts.isEmpty else { return }
            self.dirty = true
            self.sendNow()
        }
    }

    /// 退出登录时清空本地快照（账号属于上一个登录用户）。
    func clear() {
        queue.async {
            self.accounts.removeAll()
            self.dirty = false
            try? FileManager.default.removeItem(at: self.fileURL)
        }
    }

    // MARK: - 内部

    private func sameAccount(_ left: AccountStateReport, _ right: AccountStateReport) -> Bool {
        if !left.accountRef.isEmpty || !right.accountRef.isEmpty {
            return left.platform == right.platform && left.accountRef == right.accountRef
        }
        return left.platform == right.platform && left.accountName == right.accountName
    }

    private func scheduleSend() {
        scheduled?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.sendNow()
        }
        scheduled = work
        queue.asyncAfter(deadline: .now() + mergeWindow, execute: work)
    }

    private func sendNow() {
        guard !sending, dirty, !accounts.isEmpty else { return }
        guard socket.state == .online else {
            logger.debug("连接未就绪，ACCOUNT_STATE 等 HELLO 后补发", tag: "Account")
            return
        }

        sending = true
        dirty = false
        let body = JSONValue.object([
            "deviceId": .optional(secureStore.deviceId),
            "accounts": .array(accounts.map { $0.jsonValue })
        ])

        socket.request("ACCOUNT_STATE", body: body, timeout: 15) { [weak self] response in
            guard let self = self else { return }
            self.queue.async {
                self.sending = false
                guard let response = response else {
                    self.dirty = true
                    self.logger.warn("ACCOUNT_STATE 无应答，等待重连后补发", tag: "Account")
                    return
                }

                if response.type == "ACCOUNT_STATE_OK" {
                    let accepted = response.body["accepted"]?.intValue ?? 0
                    self.logger.info(
                        "ACCOUNT_STATE 已上报：本地 \(self.accounts.count) 条，服务端接收 \(accepted) 条",
                        tag: "Account"
                    )
                    return
                }

                if response.type == "ERROR" {
                    let code = response.body["code"]?.stringValue ?? ""
                    self.logger.warn("ACCOUNT_STATE 被拒：\(code)", tag: "Account")
                    // 设备不匹配/Demo 之外的硬错误不再重试；网络类错误保留脏标记。
                    if code != "DEVICE_MISMATCH" && code != "BAD_REQUEST" {
                        self.dirty = true
                    }
                    return
                }

                self.dirty = true
            }
        }
    }

    private func persist() {
        let payload = JSONValue.object([
            "accounts": .array(accounts.map { $0.jsonValue })
        ])
        try? payload.canonicalJSONData.write(to: fileURL, options: .atomic)
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let value = JSONValue.parse(data),
              let items = value["accounts"]?.arrayValue else {
            return
        }

        accounts = items.compactMap { item in
            guard let name = item["accountName"]?.stringValue, let platform = item["platform"]?.intValue else {
                return nil
            }
            return AccountStateReport(
                accountId: item["accountId"]?.stringValue ?? "",
                accountName: name,
                accountRef: item["accountRef"]?.stringValue ?? "",
                platform: Int(platform),
                loginStatus: Int(item["loginStatus"]?.intValue ?? 0),
                checkedAt: item["checkedAt"]?.intValue ?? 0
            )
        }
    }
}
