import Foundation

public struct RelayConnectionURI: Sendable {
    public enum ParseError: Error, Equatable {
        case invalidURL, missingServerID, invalidPublicKey, protectedSecurityRequired, duplicateParameter
    }

    public let serverID: String
    public let daemonPublicKey: Data
    public let password: String?
    public let webSocketURL: URL

    public static func parse(_ input: String) throws -> Self {
        try Self(input)
    }

    public var endpoint: String {
        let authority = URLComponents(url: webSocketURL, resolvingAgainstBaseURL: false)
        let host = authority?.host ?? ""
        let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return authority?.port.map { "\(address):\($0)" } ?? address
    }

    public init(_ input: String) throws {
        var link = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let wrapper = URLComponents(string: link),
           wrapper.scheme?.lowercased() == "https", wrapper.host?.isEmpty == false {
            guard let fragment = wrapper.percentEncodedFragment,
                  fragment.hasPrefix("connect="),
                  let decoded = fragment.dropFirst(8).removingPercentEncoding else {
                throw ParseError.invalidURL
            }
            link = decoded
        }
        guard let relay = URLComponents(string: link),
              relay.scheme?.lowercased() == "relay",
              let host = relay.host, !host.isEmpty,
              relay.user == nil, relay.password == nil, relay.fragment == nil,
              let port = relay.port, (1...65535).contains(port) else {
            throw ParseError.invalidURL
        }
        let path = relay.path.dropFirst()
        guard relay.path.hasPrefix("/"), !path.isEmpty, !path.contains("/") else {
            throw ParseError.missingServerID
        }
        // Apply form decoding before URLComponents decodes percent escapes.
        var form = URLComponents()
        form.percentEncodedQuery = relay.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        var items: [String: String] = [:]
        for item in form.queryItems ?? [] where ["key", "security", "ssl", "password"].contains(item.name) {
            guard items[item.name] == nil else { throw ParseError.duplicateParameter }
            items[item.name] = item.value ?? ""
        }
        guard let encodedKey = items["key"], let key = Data(base64Encoded: encodedKey),
              key.count == 32 else { throw ParseError.invalidPublicKey }
        guard items["security"] == "protected" else { throw ParseError.protectedSecurityRequired }

        let useTLS: Bool
        switch items["ssl"] {
        case "true": useTLS = true
        case "false": useTLS = false
        case nil: useTLS = port == 443
        default: throw ParseError.invalidURL
        }
        var socket = URLComponents()
        socket.scheme = useTLS ? "wss" : "ws"
        socket.host = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        socket.port = port
        socket.path = "/ws"
        // Escape '+' so query parsers that use form encoding keep the server ID.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=;?#")
        guard let queryID = path.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw ParseError.invalidURL
        }
        socket.percentEncodedQuery = "serverId=\(queryID)&role=client&v=2"
        guard let url = socket.url else { throw ParseError.invalidURL }
        serverID = String(path)
        daemonPublicKey = key
        password = items["password"].flatMap { $0.isEmpty ? nil : $0 }
        webSocketURL = url
    }
}
