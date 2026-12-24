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
        XCTAssertEqual(timeline.url?.absoluteString, "http://127.0.0.1:6789/v1/agents/id%2Fwith%20spaces/timeline?limit=15")
        XCTAssertEqual(timeline.value(forHTTPHeaderField: "Authorization"), "Bearer " + token)
        let earlier = try client.makeRequest(.timeline(agentId: "a", limit: 25, beforeCursor: .init(epoch: "test+epoch", seq: 4)))
        XCTAssertEqual(earlier.url?.absoluteString, "http://127.0.0.1:6789/v1/agents/a/timeline?limit=25&beforeEpoch=test%2Bepoch&beforeSeq=4")
        let permission = try client.makeRequest(.permission(requestId: "p1", agentId: "a1", behavior: .deny))
        XCTAssertEqual(permission.httpMethod, "POST")
        let body = try JSONDecoder().decode(PaseoWireMessages.Object.self, from: XCTUnwrap(permission.httpBody))
        XCTAssertEqual(body, ["agentId": .string("a1"), "behavior": .string("deny")])
        let archive = try client.makeRequest(.archive(agentId: "a"))
        XCTAssertEqual(archive.httpMethod, "DELETE")
        XCTAssertEqual(archive.url?.path, "/v1/agents/a")
        XCTAssertNil(archive.httpBody)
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
    func testArchiveClearsAgentAndPermissionOnlyAfterSuccess() async throws {
        let url = try XCTUnwrap(URL(string: "https://gateway.example"))
        let config = try GatewayConfig(baseURL: url, token: "local-test-token-0123456789")
        let mock = GatewayMock()
        let store = PaseoWatchStore(gatewayStorage: ConfigFixture(config: config), gatewayFactory: { _ in mock })
        defer { store.disconnect() }
        store.becameActive()
        try await wait { store.isConnected }
        let failed = await store.archiveAgent(agentId: "missing")
        XCTAssertFalse(failed)
        XCTAssertEqual(store.agents.map(\.id), ["a"])
        XCTAssertTrue(store.actionError?.contains("422") == true)
        let archived = await store.archiveAgent(agentId: "a")
        XCTAssertTrue(archived)
        XCTAssertTrue(store.agents.isEmpty)
        XCTAssertTrue(store.permissions.isEmpty)
    }

    @MainActor
    func testTimelineCursorsCacheAndPrependWithoutDuplicates() async throws {
        let url = try XCTUnwrap(URL(string: "https://gateway.example"))
        let config = try GatewayConfig(baseURL: url, token: "local-test-token-0123456789")
        let mock = GatewayMock()
        let page = try await mock.fetchTimeline(agentId: "a")
        XCTAssertTrue(page.hasOlder)
        XCTAssertEqual(page.oldestCursor, .init(epoch: "e", seq: 3))

        let store = PaseoWatchStore(gatewayStorage: ConfigFixture(config: config), gatewayFactory: { _ in mock })
        defer { store.disconnect() }
        store.becameActive()
        try await wait { store.isConnected }
        store.openTimeline(agentId: "a")
        try await wait { store.messages.count == 2 }
        store.closeTimeline(agentId: "a")
        XCTAssertTrue(store.messages.isEmpty)
        store.openTimeline(agentId: "a")
        XCTAssertEqual(store.messages.map(\.id), ["history-3", "history-4"])
        XCTAssertTrue(store.hasOlderMessages)
        await store.loadOlderMessages(agentId: "a")
        XCTAssertEqual(store.messages.map(\.id), ["history-1", "history-3", "history-4"])
        XCTAssertFalse(store.hasOlderMessages)
        XCTAssertFalse(store.isLoadingOlderMessages)
        let cursor = await mock.requestedCursor
        XCTAssertEqual(cursor, .init(epoch: "e", seq: 3))
    }

    @MainActor
    func testIdleForegroundDiscoversRemotePermission() async throws {
        let url = try XCTUnwrap(URL(string: "https://gateway.example"))
        let config = try GatewayConfig(baseURL: url, token: "test-token-idle-permission")
        let mock = GatewayMock()
        await mock.setPending(false)
        let store = PaseoWatchStore(gatewayStorage: ConfigFixture(config: config), gatewayFactory: { _ in mock },
                                    idleSnapshotInterval: .milliseconds(25))
        defer { store.disconnect() }
        store.becameActive()
        try await wait { store.isConnected }
        XCTAssertTrue(store.permissions.isEmpty)
        XCTAssertFalse(store.agents.contains(where: \.isRunning))
        await mock.setPending(true)
        try await wait { store.permissions.first?.id.requestID == "p" }

        store.becameInactive()
        let operationsBefore = await mock.operations
        await mock.setPending(false)
        try await Task.sleep(for: .milliseconds(100))
        let operationsAfter = await mock.operations
        XCTAssertEqual(operationsAfter, operationsBefore)
        XCTAssertFalse(store.permissions.isEmpty)

        store.becameActive()
        try await wait { store.permissions.isEmpty }
    }

    @MainActor
    func testHTTPNotModifiedBypassesJSONDecoding() async throws {
        let config = try GatewayConfig(baseURL: XCTUnwrap(URL(string: "https://gateway.example")),
                                       token: "test-token-conditional-http")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ConditionalProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = GatewayHTTPClient(config: config, session: session)
        guard case .modified(_, let etag) = try await client.fetchSnapshot() else {
            return XCTFail("Expected a new snapshot")
        }
        XCTAssertEqual(etag, ConditionalProtocol.etag)
        guard case .notModified = try await client.fetchTimeline(agentId: "a", ifNoneMatch: etag) else {
            return XCTFail("Expected 304 without a timeline body")
        }
    }

    @MainActor
    func testChatUsesTimelineOnlyAndPausesWhenScreenDims() async throws {
        let config = try GatewayConfig(baseURL: XCTUnwrap(URL(string: "https://gateway.example")),
                                       token: "test-token-chat-polling")
        let mock = GatewayMock()
        await mock.setPending(false)
        await mock.setTimelineStatus("running")
        let store = PaseoWatchStore(gatewayStorage: ConfigFixture(config: config), gatewayFactory: { _ in mock },
                                    idleSnapshotInterval: .milliseconds(25), timelineInterval: .milliseconds(25))
        defer { store.disconnect() }
        store.becameActive()
        try await wait { store.isConnected }
        store.openTimeline(agentId: "a")
        try await wait { store.messages.count == 2 && store.agents.first?.isRunning == true }
        let snapshots = await mock.operations.filter { $0 == "snapshot" }.count
        await mock.setPending(true)
        try await wait { store.permissions.count == 1 }
        try await Task.sleep(for: .milliseconds(70))
        let duringChat = await mock.operations
        XCTAssertEqual(duringChat.filter { $0 == "snapshot" }.count, snapshots)
        XCTAssertTrue(duringChat.contains("304"))
        XCTAssertEqual(store.messages.count, 2)
        XCTAssertEqual(store.permissions.first?.id.requestID, "p")

        store.becameInactive()
        let paused = await mock.operations
        await mock.setTimelineStatus("idle")
        await mock.setPending(false)
        try await Task.sleep(for: .milliseconds(80))
        let asleep = await mock.operations
        XCTAssertEqual(asleep, paused)
        store.becameActive()
        try await wait { store.permissions.isEmpty && store.agents.first?.isRunning == false }
        let idleChat = await mock.operations
        try await Task.sleep(for: .milliseconds(80))
        let stillIdle = await mock.operations
        XCTAssertEqual(stillIdle, idleChat)
        store.closeTimeline(agentId: "a")
        await store.refreshAgents()
        let backOnList = await mock.operations
        XCTAssertGreaterThan(backOnList.filter { $0 == "snapshot" }.count, snapshots)
    }

    @MainActor
    func testUnreadCompletionClearsOnOpenAndArchiveAndSkipsOpenChat() async throws {
        let config = try GatewayConfig(baseURL: XCTUnwrap(URL(string: "https://gateway.example")),
                                       token: "test-token-unread-completion")
        let mock = GatewayMock()
        let suite = "PaseoWatchTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = PaseoWatchStore(gatewayStorage: ConfigFixture(config: config), gatewayFactory: { _ in mock },
                                    timelineInterval: .milliseconds(25), preferences: defaults)
        defer {
            store.disconnect()
            defaults.removePersistentDomain(forName: suite)
        }
        await mock.setSnapshotStatus("running")
        store.becameActive()
        try await wait { store.agents.first?.isRunning == true }
        XCTAssertFalse(store.isUnreadCompleted("a"))
        await mock.setSnapshotStatus("idle")
        await store.refreshAgents()
        XCTAssertTrue(store.isUnreadCompleted("a"))

        await mock.setTimelineStatus("running")
        store.openTimeline(agentId: "a")
        XCTAssertFalse(store.isUnreadCompleted("a"))
        try await wait { store.agents.first?.isRunning == true }
        await mock.setTimelineStatus("idle")
        try await wait { store.agents.first?.isRunning == false }
        XCTAssertFalse(store.isUnreadCompleted("a"))
        store.closeTimeline(agentId: "a")
        await store.refreshAgents()
        XCTAssertFalse(store.isUnreadCompleted("a"))

        await mock.setSnapshotStatus("running")
        await store.refreshAgents()
        await mock.setSnapshotStatus("idle")
        await store.refreshAgents()
        XCTAssertTrue(store.isUnreadCompleted("a"))
        let archived = await store.archiveAgent(agentId: "a")
        XCTAssertTrue(archived)
        XCTAssertFalse(store.isUnreadCompleted("a"))
        XCTAssertTrue(store.agents.isEmpty)
    }

    @MainActor
    func testUnreadCompletionSurvivesRestartForPreviouslySeenAgent() async throws {
        let config = try GatewayConfig(baseURL: XCTUnwrap(URL(string: "https://gateway.example")),
                                       token: "test-token-unread-restart")
        let mock = GatewayMock()
        let suite = "PaseoWatchTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = PaseoWatchStore(gatewayStorage: ConfigFixture(config: config), gatewayFactory: { _ in mock },
                                    preferences: defaults)
        await mock.setSnapshotStatus("idle", updatedAt: "2026-01-01T12:00:00.123Z")
        first.becameActive()
        try await wait { first.isConnected }
        XCTAssertFalse(first.isUnreadCompleted("a"))
        first.openTimeline(agentId: "a")
        first.disconnect()

        await mock.setSnapshotStatus("idle", updatedAt: Date.now.addingTimeInterval(60).ISO8601Format())
        let restarted = PaseoWatchStore(gatewayStorage: ConfigFixture(config: config), gatewayFactory: { _ in mock },
                                        preferences: defaults)
        defer { restarted.disconnect() }
        restarted.becameActive()
        try await wait { restarted.isConnected }
        XCTAssertTrue(restarted.isUnreadCompleted("a"))
        restarted.openTimeline(agentId: "a")
        XCTAssertFalse(restarted.isUnreadCompleted("a"))
        restarted.closeTimeline(agentId: "a")
        await restarted.refreshAgents()
        XCTAssertFalse(restarted.isUnreadCompleted("a"))
    }

    @MainActor
    func testMultiHostGroupsRoutingAndUnreadIsolation() async throws {
        let config = try GatewayConfig(baseURL: XCTUnwrap(URL(string: "https://gateway.example")),
                                       token: "test-token-multiple-hosts")
        let mock = MultiHostGatewayMock()
        let suite = "PaseoWatchTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = PaseoWatchStore(gatewayStorage: ConfigFixture(config: config), gatewayFactory: { _ in mock },
                                    preferences: defaults)
        defer {
            store.disconnect()
            defaults.removePersistentDomain(forName: suite)
        }
        store.becameActive()
        try await wait { store.isConnected }
        XCTAssertEqual(store.onlineHostCount, 2)
        XCTAssertEqual(store.agentGroups.map(\.title), ["Shared", "Recent", "其他"])
        XCTAssertEqual(store.agentGroups.first?.agents.map(\.serverId), ["air", "mini"])
        await store.loadWorkspaces()
        XCTAssertEqual(store.workspaces.count, 2)
        let created = await store.createAgent(workspaceId: "w", serverId: "air", provider: "codex", prompt: "Run tests")
        XCTAssertEqual(created, "new")
        await mock.complete()
        await store.refreshAgents()
        XCTAssertTrue(store.isUnreadCompleted("same", serverId: "mini"))
        XCTAssertTrue(store.isUnreadCompleted("same", serverId: "air"))
        store.openTimeline(agentId: "same", serverId: "air")
        XCTAssertTrue(store.isUnreadCompleted("same", serverId: "mini"))
        XCTAssertFalse(store.isUnreadCompleted("same", serverId: "air"))
        try await wait { store.messages.first?.text == "air" }
        store.closeTimeline(agentId: "same", serverId: "air")
        store.openTimeline(agentId: "same", serverId: "mini")
        XCTAssertTrue(store.messages.isEmpty)
        try await wait { store.messages.first?.text == "mini" }
        let sent = await store.sendMessage(agentId: "same", serverId: "air", text: "Check")
        XCTAssertTrue(sent)
        let archived = await store.archiveAgent(agentId: "same", serverId: "air")
        XCTAssertTrue(archived)
        XCTAssertTrue(store.agents.contains { $0.id == "same" && $0.serverId == "mini" })
        let operations = await mock.routedOperations
        XCTAssertTrue(operations.contains("create:air"))
        XCTAssertTrue(operations.contains("timeline:air"))
        XCTAssertTrue(operations.contains("message:air"))
        XCTAssertTrue(operations.contains("archive:air"))

        let client = GatewayHTTPClient(config: config)
        let timeline = try client.makeRequest(.timeline(agentId: "same", serverId: "air"))
        XCTAssertEqual(timeline.url?.query, "limit=15&serverId=air")
        let cancel = try client.makeRequest(.cancel(agentId: "same", serverId: "air"))
        let body = try JSONDecoder().decode(PaseoWireMessages.Object.self, from: XCTUnwrap(cancel.httpBody))
        XCTAssertEqual(body["serverId"], .string("air"))
    }

    @MainActor
    func testAttentionAndWorkspaceGroupsRankByStatusAndHostIdentity() async throws {
        let config = try GatewayConfig(baseURL: XCTUnwrap(URL(string: "https://gateway.example")),
                                       token: "test-token-workspace-groups")
        let mock = MultiHostGatewayMock(workspaceFixture: true)
        let suite = "PaseoWatchTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = PaseoWatchStore(gatewayStorage: ConfigFixture(config: config), gatewayFactory: { _ in mock },
                                    preferences: defaults)
        defer { store.disconnect(); defaults.removePersistentDomain(forName: suite) }
        store.becameActive()
        try await wait { store.isConnected }
        await mock.complete()
        await store.refreshAgents()

        XCTAssertEqual(store.attentionAgents.map { store.attention(for: $0) },
                       [.permission, .running, .unreadCompleted, .error])
        XCTAssertEqual(store.attentionAgents.map(\.id), ["same", "other", "same", "misc"])
        let groups = store.workspaceGroups
        XCTAssertEqual(groups.map(\.title), ["Shared · Work", "Recent", "Shared · Work", "misc", "legacy", "legacy"])
        XCTAssertEqual(groups.prefix(4).map { store.highestAttention(in: $0) },
                       [.permission, .running, .unreadCompleted, .error])
        XCTAssertEqual(groups[0].workspaceId, groups[2].workspaceId)
        XCTAssertNotEqual(groups[0].id, groups[2].id)
        XCTAssertNotEqual(groups[4].id, groups[5].id)
        XCTAssertEqual(groups[2].agents.map(\.id), ["same", "quiet"])
        XCTAssertEqual(store.workspaceGroup(id: groups[0].id)?.serverId, "air")

        XCTAssertEqual(compactHostLabel("MacBook Air"), "Air")
        XCTAssertEqual(compactHostLabel("macbook air", branch: "main"), "Air · main")
        XCTAssertEqual(compactHostLabel("Mac mini"), "Mac mini")
        XCTAssertEqual(groups[0].branch, "main")
        XCTAssertEqual(groups[0].agents.first?.branch, "main")
        XCTAssertEqual(groups[2].branch, "feat/workspaces")
        XCTAssertNil(groups[4].branch)

        let projects = store.workspaceProjectGroups
        XCTAssertEqual(projects.map(\.title), ["Shared", "Recent", "其他"])
        XCTAssertEqual(projects.first?.workspaces.map(\.serverId), ["air", "mini"])
        XCTAssertEqual(projects.first?.workspaces.map(\.workspaceTitle), ["Work", "Work"])
        XCTAssertEqual(projects.first?.workspaces.map(\.id), [groups[0].id, groups[2].id])
        XCTAssertEqual(projects.last?.workspaces.map(\.workspaceTitle), ["misc", "legacy", "legacy"])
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
    var timelineStatus = "idle"
    var snapshotStatus = "idle"
    var updatedAt: String?

    func setSnapshotStatus(_ status: String, updatedAt: String? = nil) {
        snapshotStatus = status
        self.updatedAt = updatedAt
    }

    func setTimelineStatus(_ status: String) { timelineStatus = status }

    func conditionalRequest(_ operation: GatewayRequest, ifNoneMatch: String?) async throws
        -> GatewayConditionalResponse<Object> {
        let result = try await request(operation)
        let etag = "mock-\(pending)-\(timelineStatus)-\(snapshotStatus)-\(updatedAt ?? "")-\(archived)"
        if etag == ifNoneMatch {
            operations.append("304")
            return .notModified
        }
        return .modified(result, etag: etag)
    }

    private var pendingRequests: PaseoWireMessages.Value {
        .array(pending ? [.object([
            "agentId": .string("a"), "request": .object(["id": .string("p"), "name": .string("Shell")]),
        ])] : [])
    }
    var archived = false
    var requestedCursor: TimelineCursor?

    func setPending(_ pending: Bool) { self.pending = pending }

    func request(_ operation: GatewayRequest) async throws -> Object {
        switch operation {
        case .snapshot:
            operations.append("snapshot")
            var agent: Object = ["id": .string("a"), "status": .string(snapshotStatus)]
            if let updatedAt { agent["updatedAt"] = .string(updatedAt) }
            return [
                "connected": .bool(true), "serverId": .string("mini"),
                "agents": .array(archived ? [] : [.object(["agent": .object(agent)])]),
                "permissions": pendingRequests,
            ]
        case .timeline(_, _, let cursor, _):
            operations.append("timeline")
            if let cursor { requestedCursor = cursor }
            func entry(_ seq: Int64, _ text: String) -> PaseoWireMessages.Value {
                .object(["seqEnd": .integer(seq), "item": .object([
                    "type": .string("assistant_message"), "text": .string(text),
                ])])
            }
            return [
                "agentId": .string("a"), "status": .string(timelineStatus),
                "permissions": pendingRequests,
                "entries": .array(cursor == nil ? [entry(3, "Projected reply"), entry(4, "Latest")] :
                    [entry(1, "First"), entry(3, "Duplicate")]),
                "hasOlder": .bool(cursor == nil),
                "oldestCursor": .object(["epoch": .string("e"), "seq": .integer(cursor == nil ? 3 : 1)]),
            ]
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
        case .archive(let id, _):
            guard id == "a" else { throw GatewayHTTPClient.ClientError.http(422) }
            archived = true
            pending = false
            return ["archived": .bool(true)]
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

private final class ConditionalProtocol: URLProtocol, @unchecked Sendable {
    static let etag = "\"test-etag\""

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let matches = request.value(forHTTPHeaderField: "If-None-Match") == Self.etag
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: matches ? 304 : 200,
                                             httpVersion: nil, headerFields: ["ETag": Self.etag]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !matches { client?.urlProtocol(self, didLoad: Data("{}".utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor MultiHostGatewayMock: GatewayClient {
    typealias Object = PaseoWireMessages.Object
    var routedOperations: [String] = []
    private var status = "running"
    private let workspaceFixture: Bool
    init(workspaceFixture: Bool = false) { self.workspaceFixture = workspaceFixture }
    func complete() { status = "idle" }

    func request(_ operation: GatewayRequest) async throws -> Object {
        func record(_ name: String, _ serverId: String?) {
            routedOperations.append(name + ":" + (serverId ?? "local"))
        }
        switch operation {
        case .snapshot:
            func row(_ id: String, _ host: String, _ project: String?, _ day: Int,
                     state: String? = nil, workspace: String? = nil, cwd: String? = nil) -> PaseoWireMessages.Value {
                var row: Object = [
                    "serverId": .string(host), "hostLabel": .string(host),
                    "agent": .object([
                        "id": .string(id), "status": .string(state ?? status),
                        "updatedAt": .string("2026-01-0\(day)T00:00:00Z"),
                        "workspaceId": workspace.map(PaseoWireMessages.Value.string) ?? .null,
                        "cwd": cwd.map(PaseoWireMessages.Value.string) ?? .null,
                    ]),
                ]
                if let project {
                    var details: Object = ["projectName": .string(project)]
                    if workspace == "shared" {
                        details["workspaceName"] = .string("Work")
                        details["branch"] = .string(host == "air" ? "main" : "feat/workspaces")
                    }
                    row["project"] = .object(details)
                }
                return .object(row)
            }
            let rows = if workspaceFixture {
                [
                    row("same", "mini", " Shared ", 3, workspace: "shared"),
                    row("same", "air", "Shared", 1, workspace: "shared"),
                    row("other", "air", "Recent", 4, state: "running", workspace: "recent"),
                    row("misc", "mini", nil, 2, state: "error", cwd: "/tmp/misc"),
                    row("quiet", "mini", "Shared", 5, state: "idle", workspace: "shared"),
                    row("old-a", "mini", nil, 2, state: "idle", cwd: "/one/legacy"),
                    row("old-b", "mini", nil, 2, state: "idle", cwd: "/two/legacy"),
                ]
            } else {
                [row("same", "mini", " Shared ", 3), row("same", "air", "Shared", 1),
                 row("other", "air", "Recent", 4), row("misc", "mini", nil, 2)]
            }
            return [
                "serverId": .string("mini"), "connected": .bool(true),
                "hosts": .array([.object(["online": .bool(true)]), .object(["online": .bool(true)])]),
                "agents": .array(rows),
                "permissions": .array([.object(["serverId": .string("air"), "agentId": .string("same"),
                                                "request": .object(["id": .string("p")])])]),
            ]
        case .workspaces:
            return ["workspaces": .array(["mini", "air"].map { host in
                .object(["id": .string("w"), "serverId": .string(host),
                         "name": .string("Shared"), "cwd": .string("/tmp/work")])
            })]
        case .create(_, _, _, _, let host):
            record("create", host)
            return ["agentId": .string("new")]
        case .timeline(let agent, _, _, let host):
            record("timeline", host)
            return ["agentId": .string(agent), "status": .string(status), "entries": .array([
                .object(["seqEnd": .integer(1), "item": .object([
                    "type": .string("assistant_message"), "text": .string(host ?? "local"),
                ])]),
            ])]
        case .message(_, _, _, let host):
            record("message", host)
            return [:]
        case .archive(_, let host):
            record("archive", host)
            return ["archived": .bool(true)]
        default:
            throw GatewayHTTPClient.ClientError.invalidResource
        }
    }
}
