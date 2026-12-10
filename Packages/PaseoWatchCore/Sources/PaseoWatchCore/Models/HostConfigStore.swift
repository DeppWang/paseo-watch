import Foundation
import Security

public protocol HostConfigStorage: Sendable {
    func load() throws -> HostConfig?
    func loadSaved() throws -> HostConfig?
    func save(_ config: HostConfig) throws
}

public struct HostConfigStore: HostConfigStorage {
    public static let environmentKey = "PASEO_WATCH_RELAY_URI"

    public enum StorageError: Error, Equatable {
        case keychain(OSStatus)
        case invalidStoredLink
    }

    private let service: String
    private let environment: [String: String]

    public init(
        service: String = "org.paseowatch.pairing",
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.service = service
        self.environment = environment
    }

    public func load() throws -> HostConfig? {
        try load(fallback: loadSaved)
    }

    func load(fallback: () throws -> HostConfig?) throws -> HostConfig? {
        if let override = environment[Self.environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return try HostConfig(validating: override)
        }
        return try fallback()
    }

    public func loadSaved() throws -> HostConfig? {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw StorageError.keychain(status) }
        guard let data = result as? Data, let link = String(data: data, encoding: .utf8) else {
            throw StorageError.invalidStoredLink
        }
        return try HostConfig(validating: link)
    }

    public func save(_ config: HostConfig) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(config.pairingLink.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let query = item
        var status = SecItemAdd(query.merging(attributes) { _, value in value } as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        }
        guard status == errSecSuccess else { throw StorageError.keychain(status) }
    }

    private var item: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "relay",
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}
