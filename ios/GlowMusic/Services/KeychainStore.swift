import Foundation
import Security

/// 敏感凭据存储协议（生产默认使用 iOS Keychain，单测可注入内存替身以隔离环境并验证迁移回读逻辑）(F12)
protocol CredentialBackend: Sendable {
    func readData(service: String, account: String) -> Data?
    @discardableResult
    func writeData(_ data: Data, service: String, account: String) -> Bool
    @discardableResult
    func deleteData(service: String, account: String) -> Bool
}

struct SystemKeychainBackend: CredentialBackend {
    func readData(service: String, account: String) -> Data? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return data
    }

    @discardableResult
    func writeData(_ data: Data, service: String, account: String) -> Bool {
        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            for (k, v) in attributes { addQuery[k] = v }
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            return addStatus == errSecSuccess
        }
        return false
    }

    @discardableResult
    func deleteData(service: String, account: String) -> Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// 统一 Keychain 凭据仓库：支持从旧版 UserDefaults 先写、回读校验、再删旧项的无损迁移，避免升级掉登录 (F12)
final class KeychainCredentialStore: @unchecked Sendable {
    static let shared = KeychainCredentialStore()
    static let defaultService = "com.glowmusic.credentials"

    private let service: String
    private let backend: any CredentialBackend
    private let legacyDefaults: UserDefaults
    private let lock = NSLock()

    init(
        service: String = KeychainCredentialStore.defaultService,
        backend: any CredentialBackend = SystemKeychainBackend(),
        legacyDefaults: UserDefaults = .standard
    ) {
        self.service = service
        self.backend = backend
        self.legacyDefaults = legacyDefaults
    }

    func readString(account: String, legacyDefaultsKey: String? = nil) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let data = backend.readData(service: service, account: account),
           let str = String(data: data, encoding: .utf8),
           !str.isEmpty {
            if let legacyKey = legacyDefaultsKey, legacyDefaults.object(forKey: legacyKey) != nil {
                legacyDefaults.removeObject(forKey: legacyKey)
            }
            return str
        }
        guard let legacyKey = legacyDefaultsKey,
              let legacyValue = legacyDefaults.string(forKey: legacyKey),
              !legacyValue.isEmpty else {
            return ""
        }
        // 先写入 Keychain 并回读校验，确认落盘无误后再删除旧 UserDefaults 明文键
        let rawData = Data(legacyValue.utf8)
        if backend.writeData(rawData, service: service, account: account),
           let verified = backend.readData(service: service, account: account),
           verified == rawData {
            legacyDefaults.removeObject(forKey: legacyKey)
        }
        return legacyValue
    }

    @discardableResult
    func writeString(_ value: String, account: String, legacyDefaultsKey: String? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if value.isEmpty {
            let ok = backend.deleteData(service: service, account: account)
            if let legacyKey = legacyDefaultsKey {
                legacyDefaults.removeObject(forKey: legacyKey)
            }
            return ok
        }
        let data = Data(value.utf8)
        let ok = backend.writeData(data, service: service, account: account)
        if ok, let verified = backend.readData(service: service, account: account), verified == data {
            if let legacyKey = legacyDefaultsKey {
                legacyDefaults.removeObject(forKey: legacyKey)
            }
            return true
        }
        return false
    }

    func readData(account: String, legacyDefaultsKey: String? = nil) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if let data = backend.readData(service: service, account: account), !data.isEmpty {
            if let legacyKey = legacyDefaultsKey, legacyDefaults.object(forKey: legacyKey) != nil {
                legacyDefaults.removeObject(forKey: legacyKey)
            }
            return data
        }
        guard let legacyKey = legacyDefaultsKey,
              let legacyData = legacyDefaults.data(forKey: legacyKey),
              !legacyData.isEmpty else {
            return nil
        }
        if backend.writeData(legacyData, service: service, account: account),
           let verified = backend.readData(service: service, account: account),
           verified == legacyData {
            legacyDefaults.removeObject(forKey: legacyKey)
        }
        return legacyData
    }

    @discardableResult
    func writeData(_ data: Data?, account: String, legacyDefaultsKey: String? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let data, !data.isEmpty else {
            let ok = backend.deleteData(service: service, account: account)
            if let legacyKey = legacyDefaultsKey {
                legacyDefaults.removeObject(forKey: legacyKey)
            }
            return ok
        }
        let ok = backend.writeData(data, service: service, account: account)
        if ok, let verified = backend.readData(service: service, account: account), verified == data {
            if let legacyKey = legacyDefaultsKey {
                legacyDefaults.removeObject(forKey: legacyKey)
            }
            return true
        }
        return false
    }

    func delete(account: String, legacyDefaultsKey: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        backend.deleteData(service: service, account: account)
        if let legacyKey = legacyDefaultsKey {
            legacyDefaults.removeObject(forKey: legacyKey)
        }
    }
}
