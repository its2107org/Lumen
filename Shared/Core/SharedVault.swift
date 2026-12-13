import Foundation
import Security

/// A small shared space the app, the widgets and the Control Centre buttons can all read and write.
///
/// It lives in the iPhone's keychain, in a group only Lumen's own parts can see. (This avoids
/// a separate "App Group" set-up step on Apple's developer website.)
enum SharedVault {
    static let accessGroup: String? = {
        let value = Bundle.main.object(forInfoDictionaryKey: "LumenKeychainGroup") as? String
        // In unsigned simulator builds the team prefix is missing; fall back to the app's own keychain.
        guard let value, !value.hasPrefix("."), !value.contains("$(") else { return nil }
        return value
    }()

    private static func baseQuery(service: String, account: String?, useGroup: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: true
        ]
        if let account { query[kSecAttrAccount as String] = account }
        if useGroup, let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    /// Changes the item in place (never delete-then-add, so anything reading at the same moment sees
    /// either the old copy or the new one, never nothing).
    @discardableResult
    static func write(_ data: Data, service: String, account: String, thisDeviceOnly: Bool = false) -> Bool {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: thisDeviceOnly ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleAfterFirstUnlock
        ]
        for useGroup in [true, false] {
            let query = baseQuery(service: service, account: account, useGroup: useGroup)
            var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
                // Someone else added it in between: change theirs.
                if status == errSecDuplicateItem { status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary) }
            }
            if status == errSecSuccess { return true }
            if status != errSecMissingEntitlement { return false }
        }
        return false
    }

    /// What a read found: the data, nothing stored yet, or the keychain couldn't be read just now
    /// (locked, busy). Callers must not treat the last as "empty".
    enum ReadResult { case found(Data), missing, unavailable }

    static func readChecked(service: String, account: String) -> ReadResult {
        for useGroup in [true, false] {
            var query = baseQuery(service: service, account: account, useGroup: useGroup)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data { return .found(data) }
            if status == errSecItemNotFound { return .missing }
            if status != errSecMissingEntitlement { return .unavailable }
        }
        // No keychain at all: normal in unsigned simulator test builds (they use the file copy); on a real
        // iPhone or Mac it's a passing fault, never "nothing saved".
        #if targetEnvironment(simulator)
        return .missing
        #else
        return accessGroup == nil ? .missing : .unavailable
        #endif
    }

    /// Stored in iCloud Keychain, so it reaches Lumen on the same person's other devices (the Mac hub and
    /// the iPhone share the hub's secret this way, with nothing to set up).
    /// Only ever in the shared group (never this copy's own keychain), so the iPhone and the Mac see the
    /// same item; with no shared group it isn't stored at all. Never replaces an existing item.
    enum SyncedWrite { case added, alreadyThere, failed }

    static func addSynced(_ data: Data, service: String, account: String) -> SyncedWrite {
        guard accessGroup != nil else { return .failed }
        var query = baseQuery(service: service, account: account, useGroup: true)
        query[kSecAttrSynchronizable as String] = kCFBooleanTrue
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        switch SecItemAdd(query as CFDictionary, nil) {
        case errSecSuccess: return .added
        case errSecDuplicateItem: return .alreadyThere
        default: return .failed
        }
    }

    static func readSynced(service: String, account: String) -> Data? {
        guard accessGroup != nil else { return nil }
        var query = baseQuery(service: service, account: account, useGroup: true)
        query[kSecAttrSynchronizable as String] = kCFBooleanTrue
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess ? result as? Data : nil
    }

    static func read(service: String, account: String) -> Data? {
        for useGroup in [true, false] {
            var query = baseQuery(service: service, account: account, useGroup: useGroup)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess { return result as? Data }
            if status != errSecMissingEntitlement { return nil }
        }
        return nil
    }

    /// All items stored under a service, as (account, data) pairs.
    static func readAll(service: String) -> [(String, Data)] {
        for useGroup in [true, false] {
            var query = baseQuery(service: service, account: nil, useGroup: useGroup)
            query[kSecReturnData as String] = true
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitAll
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess, let items = result as? [[String: Any]] {
                return items.compactMap { item in
                    guard let account = item[kSecAttrAccount as String] as? String,
                          let data = item[kSecValueData as String] as? Data else { return nil }
                    return (account, data)
                }
            }
            if status != errSecMissingEntitlement { return [] }
        }
        return []
    }

    static func delete(service: String, account: String) {
        for useGroup in [true, false] {
            SecItemDelete(baseQuery(service: service, account: account, useGroup: useGroup) as CFDictionary)
        }
    }
}
