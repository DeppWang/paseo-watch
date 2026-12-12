import CryptoKit
import Foundation
import os
import XCTest
@testable import PaseoWatchCore

final class PaseoWatchStoreTests: XCTestCase {
    typealias Wire = PaseoWireMessages

    @MainActor
    func testRelayConnectFailureShowsSafeNetworkDiagnostic() async throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let transport = MockRelay(key: key, mode: .networkFailure)
        let store = PaseoWatchStore(storage: MemoryHosts(), factory: MockConnectionFactory(transport: transport))
        defer { store.disconnect() }
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString().replacingOccurrences(of: "+", with: "%2B")
        XCTAssertTrue(store.pair(with: "relay://relay.example:443/private-server?key=\(publicKey)&security=protected&password=sample-secret"))
        try await wait { if case .failed = store.state { return true }; return false }
        guard case .failed(let message) = store.state else { return XCTFail("Expected connection failure.") }
        XCTAssertTrue(message.contains("wss://relay.example:443"))
        XCTAssertTrue(message.contains("URLError -1005"))
        XCTAssertFalse(message.contains("sample-secret"))
        XCTAssertFalse(message.contains("private-server"))
        XCTAssertFalse(message.contains(publicKey))
    }

    @MainActor
    func testRelayStoreFlowThroughEncryptedTransport() async throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let transport = MockRelay(key: key, mode: .storeFlow)
        let storage = MemoryHosts()
        let store = PaseoWatchStore(
            storage: storage, factory: MockConnectionFactory(transport: transport),
            heartbeatInterval: .milliseconds(30)
        )
        defer { store.disconnect() }
        store.becameActive()
        XCTAssertEqual(store.state, .unconfigured)

        let publicKey = key.publicKey.rawRepresentation.base64EncodedString().replacingOccurrences(of: "+", with: "%2B")
        let link = "relay://relay.example:443/mini?key=\(publicKey)&security=protected"
        store.pair(with: link)
        XCTAssertEqual(storage.load()?.pairingLink, link)
        XCTAssertTrue(store.pair(with: link))
        XCTAssertEqual(storage.saveCount, 1)
        XCTAssertEqual(store.state, .connecting)
        let hello = try await outbound("hello", transport: transport)
        XCTAssertEqual(hello["clientType"], .string("mobile"))
        XCTAssertNil(hello["auth"])
        let beforeReady = await transport.appMessages
        XCTAssertFalse(beforeReady.contains { $0["type"] == .string("ping") })

        try await transport.sendText(#"{"type":"session","message":{"type":"status","payload":{"status":"server_info","serverId":"mini"}}}"#)
        let fetch = try await outbound("fetch_agents_request", transport: transport)
        XCTAssertEqual(store.state, .connected(serverId: "mini"))
        XCTAssertEqual(fetch["scope"], .string("active"))
        XCTAssertEqual(fetch["order"], .string("updated_at"))
        XCTAssertEqual(fetch["page"]?.object?["limit"], .integer(100))
        XCTAssertEqual(fetch["subscribe"], .object([:]))
        let agentID = "a"
        let firstAgent: Wire.Object = [
            "id": .string(agentID), "title": .string("Build"), "status": .string("idle"),
            "pendingPermissions": .array([]),
        ]
        try await push("fetch_agents_response", [
            "requestId": try XCTUnwrap(fetch["requestId"]),
            "entries": .array([.object([
                "agent": .object(firstAgent),
                "project": .object(["workspaceName": .string("My workspace")]),
            ])]),
        ], to: transport)
        try await wait { store.agents.count == 1 }
        XCTAssertEqual(store.agents.first?.workspace, "My workspace")

        var running = firstAgent
        running["status"] = .string("running")
        try await push("agent_update", ["kind": .string("upsert"), "agent": .object(running)], to: transport)
        try await push("agent_update", [
            "kind": .string("upsert"), "agent": .object(["id": .string("b"), "title": .string("Review")]),
        ], to: transport)
        try await wait { store.agents.count == 2 && store.agents.first?.isRunning == true }
        XCTAssertEqual(store.agents.first?.workspace, "My workspace")
        try await push("agent_update", ["kind": .string("remove"), "agentId": .string("b")], to: transport)
        try await wait { store.agents.map(\.id) == [agentID] }

        store.openTimeline(agentId: agentID)
        let subscribe = try await outbound("agent.timeline.set_subscription.request", transport: transport)
        XCTAssertEqual(subscribe["agentIds"], .array([.string(agentID)]))
        let tail = try await outbound("fetch_agent_timeline_request", transport: transport)
        XCTAssertEqual(tail["direction"], .string("tail"))
        XCTAssertEqual(tail["limit"], .integer(60))
        XCTAssertEqual(tail["wholeTurns"], .bool(true))
        XCTAssertEqual(tail["projection"], .string("projected"))
        let code = "Working\n```swift\n" + String(repeating: "x", count: 2_000) + "\n```"
        try await push("agent_stream", [
            "agentId": .string(agentID), "epoch": .string("epoch"), "seq": .integer(2),
            "event": .object(["type": .string("timeline"), "item": .object([
                "type": .string("assistant_message"), "text": .string(code), "messageId": .string("m2"),
            ])]),
        ], to: transport)
        try await push("agent_stream", [
            "agentId": .string(agentID), "epoch": .string("epoch"), "seq": .integer(3),
            "event": .object(["type": .string("timeline"), "item": .object([
                "type": .string("assistant_message"), "text": .string(" finished"), "messageId": .string("m2"),
            ])]),
        ], to: transport)
        try await push("fetch_agent_timeline_response", [
            "requestId": try XCTUnwrap(tail["requestId"]), "agentId": .string(agentID),
            "epoch": .string("epoch"), "window": .object(["maxSeq": .integer(1)]),
            "entries": .array([.object([
                "item": .object(["type": .string("user_message"), "text": .string("Start")]),
                "seqStart": .integer(1), "seqEnd": .integer(1),
            ])]),
        ], to: transport)
        try await wait { store.messages.count == 2 }
        XCTAssertEqual(store.messages.map(\.text), ["Start", "Working\n[Code block] finished"])

        let sent = await store.sendMessage(agentId: agentID, text: "  Continue  ")
        XCTAssertTrue(sent)
        let followUp = try await outbound("send_agent_message_request", transport: transport)
        XCTAssertEqual(followUp["text"], .string("Continue"))
        XCTAssertNotNil(followUp["messageId"]?.string.flatMap(UUID.init(uuidString:)))
        let stopped = await store.stopAgent(agentId: agentID)
        XCTAssertTrue(stopped)
        let cancel = try await outbound("cancel_agent_request", transport: transport)
        XCTAssertEqual(cancel["agentId"], .string(agentID))

        let failures: [(String, Wire.Object, String)] = [
            ("send_agent_message_response", [
                "requestId": try XCTUnwrap(followUp["requestId"]),
                "agentId": .string(agentID), "accepted": .bool(false), "error": .string("Agent is unavailable."),
            ], "Agent is unavailable."),
            ("cancel_agent_response", [
                "requestId": try XCTUnwrap(cancel["requestId"]),
                "agentId": .string(agentID), "agent": .null, "error": .string("Run could not be stopped."),
            ], "Run could not be stopped."),
            ("rpc_error", ["requestId": .string("r"), "error": .string("Access denied.")], "Access denied."),
            ("send_agent_message_response", [
                "requestId": .string("r"), "agentId": .string(agentID), "accepted": .bool(false), "error": .null,
            ], "The agent rejected the message."),
        ]
        for (type, payload, reason) in failures {
            try await push(type, payload, to: transport)
            try await wait { store.actionError == reason }
            store.actionError = nil
        }

        for id in ["p1", "p1", "p2"] {
            try await push("agent_permission_request", [
                "agentId": .string(agentID), "request": .object([
                    "id": .string(id), "name": .string("Bash"), "title": .string("Run tests"),
                ]),
            ], to: transport)
        }
        try await wait { store.permissions.count == 2 }
        XCTAssertEqual(store.permissions.first?.title, "Run tests")
        let allowed = await store.respondPermission(agentId: agentID, requestId: "p1", behavior: .allow)
        XCTAssertTrue(allowed)
        let response = try await outbound("agent_permission_response", transport: transport)
        XCTAssertEqual(response["requestId"], .string("p1"))
        XCTAssertEqual(response["response"]?.object?["behavior"], .string("allow"))
        XCTAssertEqual(store.permissions.map(\.id.requestID), ["p2"])
        try await push("agent_permission_resolved", ["agentId": .string(agentID), "requestId": .string("p2")], to: transport)
        try await wait { store.permissions.isEmpty }

        store.closeTimeline(agentId: agentID)
        _ = try await outbound("agent.timeline.set_subscription.request", transport: transport) {
            $0["agentIds"] == .array([])
        }
        XCTAssertTrue(store.messages.isEmpty)
        _ = try await outbound("ping", transport: transport)
        store.becameActive()
        let starts = await transport.startCount
        XCTAssertEqual(starts, 1)
        store.disconnect()
        try await wait { await transport.closeCode != nil }
        let pingCount = await transport.appMessages.filter { $0["type"] == .string("ping") }.count
        try await Task.sleep(for: .milliseconds(70))
        let finalPingCount = await transport.appMessages.filter { $0["type"] == .string("ping") }.count
        XCTAssertEqual(pingCount, finalPingCount)
    }

    @MainActor
    func testForegroundPingReconnectsOnSendFailureOrMissingPong() async throws {
        for mode: MockRelay.Mode in [.failedPing, .silentPing] {
            let key = Curve25519.KeyAgreement.PrivateKey()
            let first = MockRelay(key: key, mode: mode)
            let second = MockRelay(key: key, mode: .storeFlow)
            let storage = MemoryHosts()
            let store = PaseoWatchStore(
                storage: storage, factory: MockConnectionFactory([first, second]),
                foregroundProbeTimeout: .milliseconds(30)
            )
            defer { store.disconnect() }
            let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
                .replacingOccurrences(of: "+", with: "%2B")
            XCTAssertTrue(store.pair(with: "relay://relay.example:443/mini?key=\(publicKey)&security=protected"))
            _ = try await outbound("hello", transport: first)
            try await push("status", ["status": .string("server_info"), "serverId": .string("mini")], to: first)
            _ = try await outbound("fetch_agents_request", transport: first)
            store.becameActive()

            _ = try await outbound("ping", transport: first)
            _ = try await outbound("hello", transport: second)
            try await push("status", ["status": .string("server_info"), "serverId": .string("mini")], to: second)
            _ = try await outbound("fetch_agents_request", transport: second)
            XCTAssertEqual(store.state, .connected(serverId: "mini"))
            try await wait { await first.closeCode != nil }
        }
    }

    @MainActor
    func testLoadWorkspacesAndCreateAgentFromMatchingReply() async throws {
        let (store, transport) = try await connectedStore()
        defer { store.disconnect() }

        let loading = Task { await store.loadWorkspaces() }
        let request = try await outbound("fetch_workspaces_request", transport: transport)
        XCTAssertEqual(request["page"]?.object?["limit"], .integer(20))
        XCTAssertTrue(store.isLoadingWorkspaces)
        try await push("fetch_workspaces_response", [
            "requestId": .string("other"), "entries": .array([]),
        ], to: transport)
        try await push("agent_update", [
            "kind": .string("upsert"), "agent": .object([
                "id": .string("recent"), "provider": .string("custom"), "updatedAt": .string("2026-01-02T03:04:05.123Z"),
            ]),
        ], to: transport)
        try await push("agent_update", [
            "kind": .string("upsert"), "agent": .object([
                "id": .string("older"), "provider": .string("claude"), "updatedAt": .string("2026-01-01T03:04:05Z"),
            ]),
        ], to: transport)
        try await wait { store.agents.count == 2 }
        XCTAssertEqual(store.preferredProvider, "custom")
        XCTAssertTrue(store.isLoadingWorkspaces)
        XCTAssertTrue(store.workspaces.isEmpty)

        try await replyWithWorkspace(request, transport: transport)
        await loading.value
        XCTAssertFalse(store.isLoadingWorkspaces)
        let workspace = try XCTUnwrap(store.workspaces.first)
        XCTAssertEqual(workspace.name, "Review")
        XCTAssertEqual(workspace.project, "Sample")
        XCTAssertEqual(workspace.cwd, "/tmp/sample/review")
        XCTAssertEqual(workspace.branch, "review")

        let task = Task {
            await store.createAgent(workspaceId: workspace.id, provider: "custom", prompt: "  Run tests  ")
        }
        let creation = try await outbound("create_agent_request", transport: transport)
        let requestID = try XCTUnwrap(creation["requestId"])
        XCTAssertTrue(store.isCreatingAgent)
        XCTAssertEqual(creation["workspaceId"], .string(workspace.id))
        XCTAssertEqual(creation["initialPrompt"], .string("Run tests"))
        XCTAssertEqual(creation["config"], .object(["provider": .string("custom"), "cwd": .string(workspace.cwd)]))
        try await push("status", [
            "status": .string("agent_create_failed"), "requestId": .string("other"), "error": .string("Unrelated."),
        ], to: transport)
        try await push("status", [
            "status": .string("agent_created"), "requestId": requestID, "agentId": .string("new-agent"),
            "agent": .object([
                "id": .string("new-agent"), "title": .string("Run tests"),
                "provider": .string("custom"), "status": .string("running"),
            ]),
        ], to: transport)

        let agentID = await task.value
        XCTAssertEqual(agentID, "new-agent")
        XCTAssertEqual(store.agents.first { $0.id == agentID }?.workspace, "Review")
        XCTAssertEqual(store.agents.first { $0.id == agentID }?.provider, "custom")
        XCTAssertFalse(store.isCreatingAgent)
        XCTAssertNil(store.agentCreationError)

        let second = Task {
            await store.createAgent(workspaceId: workspace.id, provider: "custom", prompt: "Next")
        }
        let secondFrame = try await outbound("create_agent_request", transport: transport) {
            $0["initialPrompt"] == .string("Next")
        }
        try await push("agent_update", [
            "kind": .string("upsert"), "agent": .object([
                "id": .string("second"), "provider": .string("custom"), "status": .string("running"),
            ]),
        ], to: transport)
        try await push("status", [
            "status": .string("agent_created"), "requestId": try XCTUnwrap(secondFrame["requestId"]),
            "agentId": .string("second"), "agent": .object(["id": .string("second"), "status": .string("idle")]),
        ], to: transport)
        let secondID = await second.value
        XCTAssertEqual(secondID, "second")
        XCTAssertEqual(store.agents.filter { $0.id == secondID }.map(\.status), ["running"])
    }

    @MainActor
    func testWorkspaceAndCreationErrorsClearRequestsAndAllowRetry() async throws {
        let (store, transport) = try await connectedStore()
        defer { store.disconnect() }
        let failedLoad = Task { await store.loadWorkspaces() }
        let failedRequest = try await outbound("fetch_workspaces_request", transport: transport)
        try await push("rpc_error", [
            "requestId": try XCTUnwrap(failedRequest["requestId"]), "error": .string("Workspace access denied."),
        ], to: transport)
        await failedLoad.value
        XCTAssertFalse(store.isLoadingWorkspaces)
        XCTAssertEqual(store.workspaceError, "Workspace access denied.")

        let retry = Task { await store.loadWorkspaces() }
        let workspaceRequest = try await outbound("fetch_workspaces_request", transport: transport) {
            $0["requestId"] != failedRequest["requestId"]
        }
        try await replyWithWorkspace(workspaceRequest, transport: transport)
        await retry.value
        XCTAssertNil(store.workspaceError)

        for type in ["status", "rpc_error"] {
            let creation = Task {
                await store.createAgent(workspaceId: "workspace", provider: "codex", prompt: type)
            }
            let frame = try await outbound("create_agent_request", transport: transport) {
                $0["initialPrompt"] == .string(type)
            }
            var failure: Wire.Object = [
                "requestId": try XCTUnwrap(frame["requestId"]), "error": .string("Provider unavailable."),
            ]
            if type == "status" { failure["status"] = .string("agent_create_failed") }
            try await push(type, failure, to: transport)
            let result = await creation.value
            XCTAssertNil(result)
            XCTAssertFalse(store.isCreatingAgent)
            XCTAssertEqual(store.agentCreationError, "Provider unavailable.")
        }
    }

    @MainActor
    func testCreateTimeoutCancellationAndDisconnectReleaseWaiter() async throws {
        let (store, transport) = try await connectedStore(workspaceRequestTimeout: .milliseconds(150))
        defer { store.disconnect() }
        let loading = Task { await store.loadWorkspaces() }
        let request = try await outbound("fetch_workspaces_request", transport: transport)
        try await replyWithWorkspace(request, transport: transport)
        await loading.value

        for reason in ["timeout", "cancellation", "disconnect"] {
            let creation = Task {
                await store.createAgent(workspaceId: "workspace", provider: "codex", prompt: reason)
            }
            _ = try await outbound("create_agent_request", transport: transport) {
                $0["initialPrompt"] == .string(reason)
            }
            if reason == "cancellation" { creation.cancel() }
            if reason == "disconnect" { store.disconnect() }
            let result = await creation.value
            XCTAssertNil(result)
            XCTAssertFalse(store.isCreatingAgent)
            switch reason {
            case "timeout": XCTAssertTrue(store.agentCreationError?.contains("did not confirm") == true)
            case "cancellation": XCTAssertNil(store.agentCreationError)
            default: XCTAssertEqual(store.agentCreationError, "The Relay connection closed.")
            }
        }
    }

    @MainActor
    func testNewAgentsSurfaceAtTopAfterSnapshotThroughLiveUpdateAndCreationReceipt() async throws {
        let (store, transport) = try await connectedStore()
        defer { store.disconnect() }
        let request = try await outbound("fetch_agents_request", transport: transport)
        let entries: [Wire.Value] = (1...20).map { index in
            .object(["agent": .object([
                "id": .string("old-\(index)"),
                "updatedAt": .string("2026-01-01T00:00:00Z"),
            ])])
        }
        try await push("fetch_agents_response", [
            "requestId": try XCTUnwrap(request["requestId"]), "entries": .array(entries),
        ], to: transport)
        try await wait { store.agents.count == 20 }

        try await push("agent_update", [
            "kind": .string("upsert"), "agent": .object([
                "id": .string("live"), "updatedAt": .string("2026-12-10T07:34:24.842Z"),
            ]),
        ], to: transport)
        try await wait { store.agents.count == 21 }
        XCTAssertEqual(store.agents.first?.id, "live")

        try await push("status", [
            "status": .string("agent_created"), "requestId": .string("expired-request"), "agentId": .string("created"),
            "agent": .object(["id": .string("created"), "createdAt": .string("2026-12-10T07:34:24.843Z")]),
        ], to: transport)
        try await push("agent_update", ["kind": .string("remove"), "agentId": .string("old-20")], to: transport)
        try await wait { !store.agents.contains { $0.id == "old-20" } }
        XCTAssertEqual(store.agents.first?.id, "created")
        let createdAt = try XCTUnwrap(store.agents.first?.activityAt)
        let liveAt = try XCTUnwrap(store.agents.first { $0.id == "live" }?.activityAt)
        let oldAt = try XCTUnwrap(store.agents.first { $0.id == "old-1" }?.activityAt)
        XCTAssertEqual(createdAt.timeIntervalSince(liveAt), 0.001, accuracy: 0.00001)
        XCTAssertLessThan(oldAt, liveAt)
        try await push("agent_update", [
            "kind": .string("upsert"), "agent": .object([
                "id": .string("old-1"), "updatedAt": .string("2026-01-01T00:00:00Z"),
                "pendingPermissions": .array([.object(["id": .string("approve"), "name": .string("Tool")])]),
            ]),
        ], to: transport)
        try await wait { store.agents.first?.id == "old-1" }
        try await push("agent_permission_resolved", [
            "agentId": .string("old-1"), "requestId": .string("approve"),
        ], to: transport)
        try await wait { store.agents.first?.id == "created" }
    }

    @MainActor
    func testAgentRefreshKeepsNewerLiveUpdatesAndDoesNotResubscribe() async throws {
        let (store, transport) = try await connectedStore()
        defer { store.disconnect() }
        let initial = try await outbound("fetch_agents_request", transport: transport)
        let oldAgent: Wire.Object = [
            "id": .string("a"), "title": .string("Old"), "updatedAt": .string("2026-12-10T07:34:24.840Z"),
        ]
        let removed: Wire.Object = ["id": .string("b"), "title": .string("Removed")]
        let entries: [Wire.Value] = [.object(["agent": .object(oldAgent)]), .object(["agent": .object(removed)])]
        try await push("fetch_agents_response", [
            "requestId": try XCTUnwrap(initial["requestId"]), "entries": .array(entries),
        ], to: transport)
        try await wait { store.agents.count == 2 }
        let refreshing = Task { await store.refreshAgents() }
        let request = try await outbound("fetch_agents_request", transport: transport) {
            $0["requestId"] != initial["requestId"]
        }
        XCTAssertEqual(request["page"]?.object?["limit"], .integer(100))
        XCTAssertEqual(request["order"], .string("updated_at"))
        XCTAssertNil(request["subscribe"])
        var newAgent = oldAgent
        newAgent["title"] = .string("Live")
        newAgent["updatedAt"] = .string("2026-12-10T07:34:24.842Z")
        try await push("agent_update", [
            "kind": .string("upsert"), "agent": .object(newAgent),
        ], to: transport)
        try await push("agent_update", ["kind": .string("remove"), "agentId": .string("b")], to: transport)
        try await push("fetch_agents_response", [
            "requestId": try XCTUnwrap(request["requestId"]), "entries": .array(entries),
        ], to: transport)
        await refreshing.value
        XCTAssertEqual(store.agents.map(\.title), ["Live"])
    }

    @MainActor
    private func connectedStore(
        workspaceRequestTimeout: Duration = .seconds(3)
    ) async throws -> (PaseoWatchStore, MockRelay) {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let transport = MockRelay(key: key, mode: .storeFlow)
        let store = PaseoWatchStore(
            storage: MemoryHosts(), factory: MockConnectionFactory(transport: transport),
            workspaceRequestTimeout: workspaceRequestTimeout
        )
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString().replacingOccurrences(of: "+", with: "%2B")
        XCTAssertTrue(store.pair(with: "relay://relay.example:443/mini?key=\(publicKey)&security=protected"))
        _ = try await outbound("hello", transport: transport)
        try await push("status", ["status": .string("server_info"), "serverId": .string("mini")], to: transport)
        _ = try await outbound("fetch_agents_request", transport: transport)
        return (store, transport)
    }

    @MainActor
    private func replyWithWorkspace(_ request: Wire.Object, transport: MockRelay) async throws {
        try await push("fetch_workspaces_response", [
            "requestId": try XCTUnwrap(request["requestId"]),
            "entries": .array([.object([
                "id": .string("workspace"), "name": .string("Review"), "projectDisplayName": .string("Sample"),
                "workspaceDirectory": .string("/tmp/sample/review"), "projectRootPath": .string("/tmp/sample"),
                "branch": .string("review"),
            ])]),
        ], to: transport)
    }

    @MainActor
    private func outbound(
        _ type: String, transport: MockRelay, matches: (Wire.Object) -> Bool = { _ in true }
    ) async throws -> Wire.Object {
        var result: Wire.Object?
        try await wait {
            let frames = await transport.appMessages
            result = frames.map { $0["message"]?.object ?? $0 }.first { $0["type"] == .string(type) && matches($0) }
            return result != nil
        }
        return try XCTUnwrap(result)
    }

    @MainActor
    private func wait(until condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw TestError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    private func push(_ type: String, _ payload: Wire.Object, to transport: MockRelay) async throws {
        try await transport.sendText(try Wire.encode([
            "type": .string("session"),
            "message": .object(["type": .string(type), "payload": .object(payload)]),
        ]))
    }

    private enum TestError: Error { case timedOut }

    private struct MockConnectionFactory: PaseoWatchConnectionFactory {
        private let transports: OSAllocatedUnfairLock<[MockRelay]>

        init(_ transports: [MockRelay]) {
            self.transports = OSAllocatedUnfairLock(initialState: transports)
        }

        init(transport: MockRelay) { self.init([transport]) }

        func makeConnection(to uri: RelayConnectionURI, clientID: String) -> any PaseoWatchConnection {
            let transport = transports.withLock { $0.removeFirst() }
            return PaseoSessionClient(uri: uri, clientID: clientID, transport: transport)
        }
    }

    private final class MemoryHosts: HostConfigStorage, Sendable {
        private struct State: Sendable {
            var config: HostConfig?
            var saveCount = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        var saveCount: Int { state.withLock { $0.saveCount } }

        func load() -> HostConfig? { loadSaved() }
        func loadSaved() -> HostConfig? { state.withLock { $0.config } }
        func save(_ host: HostConfig) {
            state.withLock {
                $0.config = host
                $0.saveCount += 1
            }
        }
    }
}
