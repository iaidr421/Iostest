import Foundation

/// 设备身份与会话凭证的集中入口（方案 §8.1 SecureStore）。
///
/// 存放位置约定：
/// - 密钥类（installationId / deviceId / deviceSecret / sessionToken / 账号密码）→ Keychain；
/// - 「是否保存用户名密码」这类非敏感开关 → UserDefaults（只存布尔，不存凭据）。
final class SecureStore {
    private enum DefaultsKey {
        static let saveCredentials = "jwh.saveCredentials"
        static let pipEnabled = "jwh.pipEnabled"
    }

    private let keychain: KeychainStore
    private let defaults: UserDefaults

    init(keychain: KeychainStore = KeychainStore(), defaults: UserDefaults = .standard) {
        self.keychain = keychain
        self.defaults = defaults
    }

    // MARK: - 安装标识

    /// 安装标识：首次启动生成并写入 Keychain，普通重装后仍保留（抹机才会丢）。
    var installationId: String {
        if let existing = keychain.string(.installationId), !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString.lowercased()
        keychain.set(created, for: .installationId)
        return created
    }

    // MARK: - 设备凭证

    var deviceId: String? {
        get { keychain.string(.deviceId) }
        set { setOrRemove(newValue, item: .deviceId) }
    }

    var deviceNo: String? {
        get { keychain.string(.deviceNo) }
        set { setOrRemove(newValue, item: .deviceNo) }
    }

    var deviceSecret: String? {
        get { keychain.string(.deviceSecret) }
        set { setOrRemove(newValue, item: .deviceSecret) }
    }

    /// 抹机/换机时上报的原设备号（方案 §5.4.1 第 3 步）。
    var previousDeviceNo: String? {
        get { keychain.string(.previousDeviceNo) }
        set { setOrRemove(newValue, item: .previousDeviceNo) }
    }

    var sessionToken: String? {
        get { keychain.string(.sessionToken) }
        set { setOrRemove(newValue, item: .sessionToken) }
    }

    var sessionExpireAt: Int64 {
        get { Int64(keychain.string(.sessionExpireAt) ?? "") ?? 0 }
        set { keychain.set(String(newValue), for: .sessionExpireAt) }
    }

    // MARK: - 用户信息（展示用，不含密码）

    var userId: String? {
        get { keychain.string(.userId) }
        set { setOrRemove(newValue, item: .userId) }
    }

    var userName: String? {
        get { keychain.string(.userName) }
        set { setOrRemove(newValue, item: .userName) }
    }

    var userNo: String? {
        get { keychain.string(.userNo) }
        set { setOrRemove(newValue, item: .userNo) }
    }

    // MARK: - 登录页「保存用户名密码」

    var saveCredentialsEnabled: Bool {
        get { defaults.bool(forKey: DefaultsKey.saveCredentials) }
        set { defaults.set(newValue, forKey: DefaultsKey.saveCredentials) }
    }

    /// 已保存的账号密码；仅在用户勾选保存时存在。
    var savedCredentials: (loginName: String, password: String)? {
        guard let name = keychain.string(.loginName), let password = keychain.string(.loginPassword) else {
            return nil
        }
        return (name, password)
    }

    func saveCredentials(loginName: String, password: String) {
        keychain.set(loginName, for: .loginName)
        keychain.set(password, for: .loginPassword)
    }

    func clearSavedCredentials() {
        keychain.remove(.loginName)
        keychain.remove(.loginPassword)
    }

    // MARK: - 远端开关缓存

    /// `client.pip.enabled` 本地缓存（随 HELLO_OK 更新）。
    var pipEnabled: Bool {
        get {
            if defaults.object(forKey: DefaultsKey.pipEnabled) == nil {
                return AppConfig.defaultPiPEnabled
            }
            return defaults.bool(forKey: DefaultsKey.pipEnabled)
        }
        set { defaults.set(newValue, forKey: DefaultsKey.pipEnabled) }
    }

    // MARK: - 清理

    /// 设备被吊销（DEVICE_REVOKE / 4403）时清理：设备密钥、会话令牌、本地队列。
    func clearDeviceSession() {
        keychain.remove(.deviceSecret)
        keychain.remove(.sessionToken)
        keychain.remove(.sessionExpireAt)
    }

    /// 退出登录：连同设备身份一起清掉（需重新 DEVICE_LOGIN）。
    func clearAll() {
        keychain.removeAll()
        defaults.removeObject(forKey: DefaultsKey.pipEnabled)
    }

    private func setOrRemove(_ value: String?, item: KeychainStore.Item) {
        if let value = value, !value.isEmpty {
            keychain.set(value, for: item)
        } else {
            keychain.remove(item)
        }
    }
}
