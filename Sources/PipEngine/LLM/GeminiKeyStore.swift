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

    /// Whether a key is saved. Reads only the item's attributes, never the key itself, so macOS never asks
    /// the user to allow access here. (Reading the key can ask after a rebuild; doing that for the menu's
    /// status line froze Pip at launch until the prompt was answered: 20 minutes on 2026-12-12.)
    public var hasKey: Bool {
        var query = identity
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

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
