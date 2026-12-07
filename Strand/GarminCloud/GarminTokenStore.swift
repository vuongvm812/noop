import Foundation
import Security
import GarminCloud

/// Keychain storage for the Garmin Connect session: one generic-password item holding the JSON-encoded
/// tokens, this device only. The email and password are never stored anywhere.
struct GarminTokenStore: GarminTokenStorage {
    var service = "com.noop.garmincloud"

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "tokens",
        ]
    }

    func load() -> GarminTokens? {
        var query = baseQuery
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(GarminTokens.self, from: data)
    }

    @discardableResult
    func save(_ tokens: GarminTokens) -> Bool {
        guard let data = try? JSONEncoder().encode(tokens) else { return false }
        // Update in place, so a failed write keeps the session already stored. The item keeps the
        // accessibility it was added with.
        let status = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var attrs = baseQuery
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    func clear() { SecItemDelete(baseQuery as CFDictionary) }
}
