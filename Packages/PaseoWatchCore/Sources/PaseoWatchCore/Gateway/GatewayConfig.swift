import Foundation
import Security

public struct GatewayConfig: Codable, Equatable, Sendable {
    public let baseURL: URL
    public let token: String

    public init(baseURL: URL, token: String) throws {
        guard let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.scheme == "https" ||
                (components.scheme == "http" && ["localhost", "127.0.0.1"].contains(host)),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              token.utf8.count >= 16, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw GatewayConfigStore.ConfigError.invalid
        }
        self.baseURL = baseURL
        self.token = token
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(baseURL: values.decode(URL.self, forKey: .baseURL),
                      token: values.decode(String.self, forKey: .token))
    }
}

public protocol GatewayConfigurationStorage: Sendable {
    func load() throws -> GatewayConfig?
}

public struct GatewayConfigStore: GatewayConfigurationStorage {
    public enum ConfigError: Error, Equatable {
        case invalid, keychain(OSStatus)
    }

    private let environment: [String: String]
    private let service: String

    public init(environment: [String: String] = ProcessInfo.processInfo.environment,
                service: String = "org.paseowatch.gateway") {
        self.environment = environment
        self.service = service
    }

    public func load() throws -> GatewayConfig? {
        let url = environment["PASEO_WATCH_GATEWAY_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = environment["PASEO_WATCH_GATEWAY_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if url?.isEmpty == false || token?.isEmpty == false {
            guard let url, let base = URL(string: url), let token else { throw ConfigError.invalid }
            let config = try GatewayConfig(baseURL: base, token: token)
            if (try? loadSaved()) != config { try? save(config) }
            return config
        }
        return try loadSaved()
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "https",
         kSecUseDataProtectionKeychain as String: true]
    }

    public func loadSaved() throws -> GatewayConfig? {
        var readQuery = query
        readQuery[kSecReturnData as String] = true
        readQuery[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(readQuery as CFDictionary, &value)
        if status == errSecItemNotFound || status == errSecMissingEntitlement { return nil }
        guard status == errSecSuccess else { throw ConfigError.keychain(status) }
        guard let data = value as? Data else { throw ConfigError.invalid }
        return try JSONDecoder().decode(GatewayConfig.self, from: data)
    }

    public func save(_ config: GatewayConfig) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(config),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemAdd(query.merging(attributes) { _, value in value } as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        }
        guard status == errSecSuccess else { throw ConfigError.keychain(status) }
    }
}
