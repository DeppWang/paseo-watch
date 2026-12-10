import CryptoKit
import Foundation
import os
import XCTest
@testable import PaseoWatchCore

final class PaseoWatchStoreTests: XCTestCase {
    typealias Wire = PaseoWireMessages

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
        XCTAssertEqual(fetch["order"], .string("attention"))
        XCTAssertEqual(fetch["page"]?.object?["limit"], .integer(20))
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
