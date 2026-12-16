import Foundation
import Security

/// Platform-agnostic secret storage contract (macOS Keychain in production, in-memory stub in tests).
public protocol SecretStoring: Sendable {
    var hasKey: Bool { get }
    func load() -> String?
    func save(_ key: String) throws
    func remove() throws
}

/// Thread-safe in-memory secret store for headless unit/integration tests (never touches host Keychain).
public final class InMemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var secret: String?

    public init(initialKey: String? = nil) {
        self.secret = initialKey
    }

    public var hasKey: Bool { lock.withLock { secret?.isEmpty == false } }
    public func load() -> String? { lock.withLock { secret } }
    public func save(_ key: String) throws { lock.withLock { secret = key } }
    public func remove() throws { lock.withLock { secret = nil } }
}

/// The user's Gemini API key, kept exclusively in the macOS login Keychain as a generic password.
public struct GeminiKeyStore: SecretStoring, Sendable {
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

    /// Off-main-thread async Keychain read to avoid blocking `@MainActor`.
    public func loadAsync() async -> String? {
        await Task.detached(priority: .userInitiated) {
            self.load()
        }.value
    }

    /// Reads item attributes only (never the secret), avoiding macOS Keychain prompt stalls at launch.
    public var hasKey: Bool {
        var query = identity
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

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

    public func remove() throws {
        let status = SecItemDelete(identity as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw GeminiKeyStoreError.keychain(status) }
    }
}

public enum GeminiKeyStoreError: Error, Equatable, Sendable {
    case keychain(OSStatus)
}
