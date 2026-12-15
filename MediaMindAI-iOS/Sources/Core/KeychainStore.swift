import Foundation
import Security

/// iOS Keychain 安全存储（对标 Android SecureStore / EncryptedSharedPreferences）。
/// 所有 API Key、网盘令牌与 WebDAV 密码均以 ThisDeviceOnly 级别存入系统钥匙串，绝不写入日志或 UserDefaults。
public enum KeychainStore {
    private static let service = "com.tamu.mediamind.ios"

    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key]
    }

    @discardableResult
    public static func save(_ value: String, forKey key: String) -> Bool {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let item = query(key)
        // 更新失败时保留原凭据，只有首次写入才新增。
        let status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        return SecItemAdd(item.merging(attributes) { _, new in new } as CFDictionary, nil) == errSecSuccess
    }

    public static func load(forKey key: String) -> String? {
        var item = query(key)
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    public static func delete(forKey key: String) -> Bool {
        let status = SecItemDelete(query(key) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: - 业务密钥便捷读写

    enum APIKey: String {
        case tmdb = "tmdb_api_key"
        case ai = "ai_api_key"

        @discardableResult
        func store(_ input: String) -> Bool {
            let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? KeychainStore.delete(forKey: rawValue) : KeychainStore.save(value, forKey: rawValue)
        }
    }

    public static var tmdbApiKey: String {
        get { load(forKey: APIKey.tmdb.rawValue) ?? "" }
        set { APIKey.tmdb.store(newValue) }
    }

    public static var aiApiKey: String {
        get { load(forKey: APIKey.ai.rawValue) ?? "" }
        set { APIKey.ai.store(newValue) }
    }

    @discardableResult
    public static func saveAccountSecret(_ secret: String, accountId: String) -> Bool {
        save(secret, forKey: "acct_secret_\(accountId)")
    }

    public static func loadAccountSecret(accountId: String) -> String? {
        load(forKey: "acct_secret_\(accountId)")
    }

    public static func deleteAccountSecret(accountId: String) {
        delete(forKey: "acct_secret_\(accountId)")
    }
}
