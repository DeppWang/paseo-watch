import Foundation

public enum GatewayRequest: Sendable {
    case snapshot, workspaces
    case create(workspaceId: String, cwd: String, provider: String, prompt: String)
    case timeline(agentId: String)
    case message(agentId: String, text: String, messageId: String)
    case cancel(agentId: String)
    case permission(requestId: String, agentId: String, behavior: PaseoWireMessages.PermissionBehavior)
}

public protocol GatewayClient: Sendable {
    func request(_ request: GatewayRequest) async throws -> PaseoWireMessages.Object
}

public struct GatewayHTTPClient: GatewayClient {
    public enum ClientError: Error, LocalizedError, Equatable {
        case invalidResponse, invalidResource, http(Int), network(Int)

        public var errorDescription: String? {
            switch self {
            case .invalidResponse: "Gateway returned an invalid response."
            case .invalidResource: "Invalid gateway resource."
            case .http(401): "Gateway authorization failed (HTTP 401)."
            case .http(let status): "Gateway request failed (HTTP \(status))."
            case .network(let code): "Could not reach the gateway (URLError \(code))."
            }
        }
    }

    private let config: GatewayConfig
    private let session: URLSession
    private let delegate = RejectRedirects()

    public init(config: GatewayConfig, session: URLSession? = nil) {
        self.config = config
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.allowsExpensiveNetworkAccess = true
            configuration.allowsConstrainedNetworkAccess = true
            configuration.timeoutIntervalForRequest = 15
            configuration.urlCache = nil
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
            self.session = URLSession(configuration: configuration)
        }
    }

    public func request(_ request: GatewayRequest) async throws -> PaseoWireMessages.Object {
        let urlRequest = try makeRequest(request)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: urlRequest, delegate: delegate)
        } catch let error as URLError {
            if Task.isCancelled { throw CancellationError() }
            throw ClientError.network(error.code.rawValue)
        }
        guard let response = response as? HTTPURLResponse else { throw ClientError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else { throw ClientError.http(response.statusCode) }
        guard let body = try? JSONDecoder().decode(PaseoWireMessages.Object.self, from: data) else {
            throw ClientError.invalidResponse
        }
        return body
    }

    func makeRequest(_ request: GatewayRequest) throws -> URLRequest {
        typealias Value = PaseoWireMessages.Value
        let path: [String]
        var body: PaseoWireMessages.Object?
        var query: [URLQueryItem]?
        switch request {
        case .snapshot: path = ["snapshot"]
        case .workspaces: path = ["workspaces"]
        case .create(let workspace, let cwd, let provider, let prompt):
            path = ["agents"]
            body = ["workspaceId": .string(workspace), "cwd": .string(cwd),
                    "provider": .string(provider), "initialPrompt": .string(prompt)]
        case .timeline(let id):
            path = ["agents", id, "timeline"]
            query = [URLQueryItem(name: "limit", value: "60")]
        case .message(let id, let text, let message):
            path = ["agents", id, "messages"]
            body = ["text": .string(text), "messageId": .string(message)]
        case .cancel(let id):
            path = ["agents", id, "cancel"]
            body = [:]
        case .permission(let id, let agent, let behavior):
            path = ["permissions", id]
            body = ["agentId": .string(agent), "behavior": .string(behavior.rawValue)]
        }
        guard var parts = URLComponents(url: config.baseURL, resolvingAgainstBaseURL: false) else {
            throw ClientError.invalidResource
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let encoded = try path.map { part in
            guard !part.isEmpty, part != ".", part != "..", let segment = part.addingPercentEncoding(withAllowedCharacters: allowed)
            else { throw ClientError.invalidResource }
            return segment
        }
        if parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        parts.percentEncodedPath += "/v1/" + encoded.joined(separator: "/")
        parts.queryItems = query
        guard let url = parts.url else { throw ClientError.invalidResource }
        var result = URLRequest(url: url)
        result.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        if let body {
            result.httpMethod = "POST"
            result.setValue("application/json", forHTTPHeaderField: "Content-Type")
            result.httpBody = try JSONEncoder().encode(Value.object(body))
        }
        return result
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
