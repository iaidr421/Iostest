import Foundation
import Security

/// Keychain 读写封装（方案 §8.1 SecureStore、§8.11）。
///
/// - 统一使用 `kSecAttrAccessibleAfterFirstUnlock`：设备重启后首次解锁起可读，
///   静音保活的后台任务也能取到设备密钥；
/// - 不写 `UserDefaults`、不落明文文件。
final class KeychainStore {
    enum Item: String {
        case installationId = "installationId"
        case deviceId = "deviceId"
        case deviceNo = "deviceNo"
        case deviceSecret = "deviceSecret"
        case previousDeviceNo = "previousDeviceNo"
        case sessionToken = "sessionToken"
        case sessionExpireAt = "sessionExpireAt"
        case loginName = "loginName"
        case loginPassword = "loginPassword"
        case userId = "userId"
        case userName = "userName"
        case userNo = "userNo"
    }

    private let service: String

    init(service: String = "com.jwh.emm2.client") {
        self.service = service
    }

    func string(_ item: Item) -> String? {
        var query = baseQuery(item)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func set(_ value: String, for item: Item) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }

        let query = baseQuery(item)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }

        var insert = query
        for (key, value) in attributes {
            insert[key] = value
        }
        let addStatus = SecItemAdd(insert as CFDictionary, nil)
        return addStatus == errSecSuccess
    }

    func remove(_ item: Item) {
        SecItemDelete(baseQuery(item) as CFDictionary)
    }

    func removeAll() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func baseQuery(_ item: Item) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue
        ]
    }
}
