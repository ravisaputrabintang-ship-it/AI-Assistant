import Foundation
import Security

/// The user's Gemini API key, kept in the login Keychain as a generic password. Never written anywhere else.
public struct GeminiKeyStore: Sendable {
    public let service: String
    private let account = "api-key"

    public init(service: String = "local.pip.Pip.gemini") {
        self.service = service
    }

    private var identity: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func load() -> String? {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public var hasKey: Bool { load() != nil }

    /// Saves the key, replacing any existing one.
    public func save(_ key: String) throws {
        let data = Data(key.utf8)
        let update = SecItemUpdate(identity as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw GeminiKeyStoreError.keychain(update) }
        var add = identity
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw GeminiKeyStoreError.keychain(status) }
    }

    /// Removes the key. Removing when none is saved is not an error.
    public func remove() throws {
        let status = SecItemDelete(identity as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GeminiKeyStoreError.keychain(status) }
    }
}

public enum GeminiKeyStoreError: Error, Equatable, Sendable {
    case keychain(OSStatus)
}
