import Foundation

public struct TimelineCursor: Codable, Equatable, Sendable {
    public let epoch: String
    public let seq: Int64

    public init(epoch: String, seq: Int64) {
        self.epoch = epoch
        self.seq = seq
    }
}

public struct GatewayTimelinePage: Sendable {
    public let agentId: String
    public let status: String?
    public let hasOlder: Bool
    public let oldestCursor: TimelineCursor?
    public let permissions: [PaseoWireMessages.Value]?
    public let entries: [PaseoWireMessages.Value]

    init(_ body: PaseoWireMessages.Object) throws {
        guard let id = body["agentId"]?.string, let entries = body["entries"]?.array else {
            throw GatewayHTTPClient.ClientError.invalidResponse
        }
        agentId = id
        status = body["status"]?.string
        self.entries = entries
        permissions = body["permissions"]?.array
        if let cursor = body["oldestCursor"]?.object, let epoch = cursor["epoch"]?.string,
           !epoch.isEmpty, let seq = cursor["seq"]?.integer, seq >= 0 {
            oldestCursor = TimelineCursor(epoch: epoch, seq: seq)
        } else {
            oldestCursor = nil
        }
        hasOlder = body["hasOlder"] == .bool(true) && oldestCursor != nil
    }
}

public enum GatewayRequest: Sendable {
    case snapshot
    case workspaces(serverId: String? = nil)
    case create(workspaceId: String, cwd: String, provider: String, prompt: String, serverId: String? = nil)
    case timeline(agentId: String, limit: Int = 15, beforeCursor: TimelineCursor? = nil, serverId: String? = nil)
    case message(agentId: String, text: String, messageId: String, serverId: String? = nil)
    case ack(agentId: String, serverId: String? = nil)
    case cancel(agentId: String, serverId: String? = nil)
    case archive(agentId: String, serverId: String? = nil)
    case permission(requestId: String, agentId: String, behavior: PaseoWireMessages.PermissionBehavior, serverId: String? = nil)
}

public enum GatewayConditionalResponse<Body: Sendable>: Sendable {
    case modified(Body, etag: String?)
    case notModified
}

public protocol GatewayClient: Sendable {
    func request(_ request: GatewayRequest) async throws -> PaseoWireMessages.Object
    func conditionalRequest(_ request: GatewayRequest, ifNoneMatch: String?) async throws
        -> GatewayConditionalResponse<PaseoWireMessages.Object>
}

public extension GatewayClient {
    func conditionalRequest(_ request: GatewayRequest, ifNoneMatch: String?) async throws
        -> GatewayConditionalResponse<PaseoWireMessages.Object> {
        .modified(try await self.request(request), etag: nil)
    }

    func fetchSnapshot(ifNoneMatch: String? = nil) async throws -> GatewayConditionalResponse<PaseoWireMessages.Object> {
        try await conditionalRequest(.snapshot, ifNoneMatch: ifNoneMatch)
    }

    func fetchTimeline(agentId: String, limit: Int = 15, beforeCursor: TimelineCursor? = nil, serverId: String? = nil) async throws -> GatewayTimelinePage {
        guard case .modified(let page, _) = try await fetchTimeline(
            agentId: agentId, limit: limit, beforeCursor: beforeCursor, serverId: serverId, ifNoneMatch: nil
        ) else { throw GatewayHTTPClient.ClientError.invalidResponse }
        return page
    }

    func fetchTimeline(agentId: String, limit: Int = 15, beforeCursor: TimelineCursor? = nil, serverId: String? = nil, ifNoneMatch: String?) async throws
        -> GatewayConditionalResponse<GatewayTimelinePage> {
        switch try await conditionalRequest(.timeline(agentId: agentId, limit: limit, beforeCursor: beforeCursor, serverId: serverId),
                                            ifNoneMatch: ifNoneMatch) {
        case .notModified:
            return .notModified
        case .modified(let body, let etag):
            let page = try GatewayTimelinePage(body)
            guard page.agentId == agentId else { throw GatewayHTTPClient.ClientError.invalidResponse }
            return .modified(page, etag: etag)
        }
    }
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
            configuration.timeoutIntervalForRequest = 45
            configuration.urlCache = nil
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
            self.session = URLSession(configuration: configuration)
        }
    }

    public func request(_ request: GatewayRequest) async throws -> PaseoWireMessages.Object {
        guard case .modified(let body, _) = try await conditionalRequest(request, ifNoneMatch: nil) else {
            throw ClientError.invalidResponse
        }
        return body
    }

    public func conditionalRequest(_ request: GatewayRequest, ifNoneMatch: String?) async throws
        -> GatewayConditionalResponse<PaseoWireMessages.Object> {
        var urlRequest = try makeRequest(request)
        urlRequest.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: urlRequest, delegate: delegate)
        } catch let error as URLError {
            if Task.isCancelled { throw CancellationError() }
            throw ClientError.network(error.code.rawValue)
        }
        guard let response = response as? HTTPURLResponse else { throw ClientError.invalidResponse }
        if response.statusCode == 304, ifNoneMatch != nil { return .notModified }
        guard (200..<300).contains(response.statusCode) else { throw ClientError.http(response.statusCode) }
        guard let body = try? JSONDecoder().decode(PaseoWireMessages.Object.self, from: data) else {
            throw ClientError.invalidResponse
        }
        return .modified(body, etag: response.value(forHTTPHeaderField: "ETag"))
    }

    @discardableResult
    public func archiveAgent(agentId: String, serverId: String? = nil) async throws -> Bool {
        guard try await request(.archive(agentId: agentId, serverId: serverId))["archived"] == .bool(true) else {
            throw ClientError.invalidResponse
        }
        return true
    }

    func makeRequest(_ request: GatewayRequest) throws -> URLRequest {
        typealias Value = PaseoWireMessages.Value
        let path: [String]
        var body: PaseoWireMessages.Object?
        var query: [URLQueryItem] = []
        let serverId: String?
        var method = "GET"
        switch request {
        case .snapshot: path = ["snapshot"]; serverId = nil
        case .workspaces(let host): path = ["workspaces"]; serverId = host
        case .create(let workspace, let cwd, let provider, let prompt, let host):
            serverId = host
            path = ["agents"]
            body = ["workspaceId": .string(workspace), "cwd": .string(cwd),
                    "provider": .string(provider), "initialPrompt": .string(prompt)]
        case .timeline(let id, let limit, let cursor, let host):
            serverId = host
            guard (1...60).contains(limit) else { throw ClientError.invalidResource }
            path = ["agents", id, "timeline"]
            query = [URLQueryItem(name: "limit", value: String(limit))]
            if let cursor {
                query.append(URLQueryItem(name: "beforeEpoch", value: cursor.epoch))
                query.append(URLQueryItem(name: "beforeSeq", value: String(cursor.seq)))
            }
        case .message(let id, let text, let message, let host):
            serverId = host
            path = ["agents", id, "messages"]
            body = ["text": .string(text), "messageId": .string(message)]
        case .ack(let id, let host):
            serverId = host
            path = ["agents", id, "ack"]
            body = [:]
        case .cancel(let id, let host):
            serverId = host
            path = ["agents", id, "cancel"]
            body = [:]
        case .archive(let id, let host):
            serverId = host
            path = ["agents", id]
            method = "DELETE"
        case .permission(let id, let agent, let behavior, let host):
            serverId = host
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
        if let serverId {
            if body != nil { body?["serverId"] = .string(serverId) }
            else { query.append(URLQueryItem(name: "serverId", value: serverId)) }
        }
        parts.queryItems = query.isEmpty ? nil : query
        if let encodedQuery = parts.percentEncodedQuery {
            parts.percentEncodedQuery = encodedQuery.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url else { throw ClientError.invalidResource }
        var result = URLRequest(url: url)
        result.httpMethod = method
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
