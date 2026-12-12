import Foundation
import XCTest
@testable import PaseoWatchCore

final class GatewayTests: XCTestCase {
    func testGatewayConfigurationAndRequestEncoding() throws {
        let token = "local-test-token-0123456789"
        XCTAssertThrowsError(try GatewayConfig(baseURL: XCTUnwrap(URL(string: "http://example.com")), token: token))
        XCTAssertThrowsError(try GatewayConfig(baseURL: XCTUnwrap(URL(string: "https://example.com")), token: "too-short"))
        let config = try GatewayConfig(baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:6789")), token: token)
        XCTAssertEqual(try JSONDecoder().decode(GatewayConfig.self, from: JSONEncoder().encode(config)), config)
        let client = GatewayHTTPClient(config: config)
        let timeline = try client.makeRequest(.timeline(agentId: "id/with spaces"))
        XCTAssertEqual(timeline.url?.absoluteString, "http://127.0.0.1:6789/v1/agents/id%2Fwith%20spaces/timeline?limit=60")
        XCTAssertEqual(timeline.value(forHTTPHeaderField: "Authorization"), "Bearer " + token)
        let permission = try client.makeRequest(.permission(requestId: "p1", agentId: "a1", behavior: .deny))
        XCTAssertEqual(permission.httpMethod, "POST")
        let body = try JSONDecoder().decode(PaseoWireMessages.Object.self, from: XCTUnwrap(permission.httpBody))
        XCTAssertEqual(body, ["agentId": .string("a1"), "behavior": .string("deny")])
        XCTAssertFalse(try XCTUnwrap(GatewayHTTPClient.ClientError.http(401).errorDescription).contains(token))
    }

    @MainActor
    func testHTTPClientRejectsUnauthorizedResponseWithoutEchoingBody() async throws {
        let config = try GatewayConfig(baseURL: XCTUnwrap(URL(string: "https://gateway.example")),
                                       token: "local-test-token-0123456789")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UnauthorizedProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = GatewayHTTPClient(config: config, session: session)
        do {
            _ = try await client.request(.snapshot)
            XCTFail("Expected HTTP 401")
        } catch {
            XCTAssertEqual(error as? GatewayHTTPClient.ClientError, .http(401))
            XCTAssertFalse(error.localizedDescription.contains(config.token))
        }
    }

    @MainActor
    func testStoreUsesGatewaySnapshotTimelineAndActions() async throws {
        let config = try GatewayConfig(baseURL: XCTUnwrap(URL(string: "https://gateway.example")),
                                       token: "local-test-token-0123456789")
        let mock = GatewayMock()
        let store = PaseoWatchStore(gatewayStorage: ConfigFixture(config: config), gatewayFactory: { _ in mock })
        defer { store.disconnect() }
        store.becameActive()
        try await wait { store.isConnected }
        XCTAssertTrue(store.usesGateway)
        XCTAssertEqual(store.agents.map(\.id), ["a"])
        XCTAssertEqual(store.permissions.first?.id.requestID, "p")
        store.openTimeline(agentId: "a")
        try await wait { store.messages.first?.text == "Projected reply" }
        await store.loadWorkspaces()
        XCTAssertEqual(store.workspaces.first?.id, "w")
        let created = await store.createAgent(workspaceId: "w", provider: "codex", prompt: "hi")
        XCTAssertEqual(created, "new")
        let sent = await store.sendMessage(agentId: "a", text: "hi")
        XCTAssertTrue(sent)
        let stopped = await store.stopAgent(agentId: "a")
        XCTAssertTrue(stopped)
        let denied = await store.respondPermission(agentId: "a", requestId: "p", behavior: .deny)
        XCTAssertTrue(denied)
        XCTAssertTrue(store.permissions.isEmpty)
        await store.refreshAgents()
        let operations = await mock.operations
        for expected in ["snapshot", "timeline", "workspaces", "create", "message", "cancel", "permission"] {
            XCTAssertTrue(operations.contains(expected), "Missing \(expected)")
        }
        store.closeTimeline(agentId: "a")
        XCTAssertTrue(store.messages.isEmpty)
    }

    @MainActor
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw GatewayHTTPClient.ClientError.invalidResponse
    }
}

private struct ConfigFixture: GatewayConfigurationStorage {
    let config: GatewayConfig
    func load() -> GatewayConfig? { config }
}

private actor GatewayMock: GatewayClient {
    typealias Object = PaseoWireMessages.Object
    var operations: [String] = []
    var pending = true

    func request(_ operation: GatewayRequest) async throws -> Object {
        switch operation {
        case .snapshot:
            operations.append("snapshot")
            return [
                "connected": .bool(true), "serverId": .string("mini"),
                "agents": .array([.object(["agent": .object(["id": .string("a"), "status": .string("idle")])])]),
                "permissions": .array(pending ? [.object([
                    "agentId": .string("a"), "request": .object(["id": .string("p"), "name": .string("Shell")]),
                ])] : []),
            ]
        case .timeline:
            operations.append("timeline")
            return ["agentId": .string("a"), "status": .string("idle"), "entries": .array([
                .object(["seqEnd": .integer(1), "item": .object([
                    "type": .string("assistant_message"), "text": .string("Projected reply"),
                ])]),
            ])]
        case .workspaces:
            operations.append("workspaces")
            return ["workspaces": .array([.object([
                "id": .string("w"), "name": .string("Workspace"), "workspaceDirectory": .string("/tmp/work"),
            ])])]
        case .create:
            operations.append("create")
            return ["agentId": .string("new"), "agent": .object(["id": .string("new")])]
        case .message: operations.append("message")
        case .cancel: operations.append("cancel")
        case .permission:
            operations.append("permission")
            pending = false
        }
        return [:]
    }
}

private final class UnauthorizedProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((request.value(forHTTPHeaderField: "Authorization") ?? "").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
