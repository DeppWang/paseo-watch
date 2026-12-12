import CryptoKit
import Foundation
import XCTest
@testable import PaseoWatchCore

final class SessionClientTests: XCTestCase {
    @MainActor
    func testProtectedSessionRPCAndForwardCompatibility() async throws {
        let daemon = Curve25519.KeyAgreement.PrivateKey()
        let transport = MockRelay(key: daemon)
        let uri = try makeURI(daemon)
        let client = PaseoSessionClient(uri: uri, clientID: "watch", transport: transport)
        try await client.connect()
        do {
            try await client.ping()
            XCTFail("Sent ping before server_info.")
        } catch {
            XCTAssertEqual(error as? PaseoSessionClient.SessionError, .invalidState)
        }
        let info = try await client.receive()
        XCTAssertEqual(info, .serverInfo(.init(serverID: "test-host", features: ["future": .bool(true)])))
        let ping = try await client.receive()
        XCTAssertEqual(ping, .ping)
        let future = try await client.receive()
        XCTAssertEqual(future, .unknown(type: "future.session.event"))

        try await client.ping()
        let pong = try await client.receive()
        XCTAssertEqual(pong, .pong)

        try await client.send(.fetchAgents(requestID: "agents-1"))
        guard case .response(.fetchAgents, let payload) = try await client.receive() else {
            return XCTFail("Expected an agent list response.")
        }
        XCTAssertEqual(payload["requestId"], .string("agents-1"))
        let received = await transport.appMessages
        XCTAssertEqual(received.first?["auth"]?.object?["password"], .string("test+password"))
        XCTAssertEqual(received.first?["clientType"], .string("mobile"))
        XCTAssertEqual(received.first?["protocolVersion"], .integer(1))
        XCTAssertEqual(received.first?["capabilities"]?.object, [
            "hello_rejection": .bool(true),
            "evolvable_hello_rejection": .bool(true),
            "selective_agent_timeline": .bool(true),
            "all_providers": .bool(true),
        ])
        XCTAssertEqual(received.compactMap { $0["type"]?.string }, ["hello", "ping", "session"])
        XCTAssertEqual(received.last?["message"]?.object?["type"], .string("fetch_agents_request"))
        await client.close()
        let closeCode = await transport.closeCode
        XCTAssertEqual(closeCode, 1000)
    }

    @MainActor
    func testHandshakeRetriesIdenticalHelloAndHandlesDuplicateReady() async throws {
        let daemon = Curve25519.KeyAgreement.PrivateKey()
        let transport = MockRelay(key: daemon, mode: .retry)
        let channel = RelaySecureChannel(
            daemonPublicKey: daemon.publicKey.rawRepresentation, transport: transport,
            retryInterval: .milliseconds(5)
        )
        try await channel.open()
        let hellos = await transport.hellos
        XCTAssertGreaterThanOrEqual(hellos.count, 2)
        XCTAssertTrue(hellos.allSatisfy { $0 == hellos.first })
        try await channel.send(.text("{\"type\":\"hello\"}"))
        guard case .text = try await channel.receive() else {
            return XCTFail("Expected a protected text frame after the repeated ready.")
        }
        await channel.close()
    }

    @MainActor
    func testLegacyReadyAndInvalidRecordCloseWithProtocolCodes() async throws {
        let daemon = Curve25519.KeyAgreement.PrivateKey()
        let uri = try makeURI(daemon)
        let legacy = MockRelay(key: daemon, mode: .legacy)
        let rejected = RelaySecureChannel(uri: uri, transport: legacy)
        do {
            try await rejected.open()
            XCTFail("Accepted legacy ready.")
        } catch {
            XCTAssertEqual(error as? RelaySecureChannel.ChannelError, .invalidHandshake)
        }
        let legacyCode = await legacy.closeCode
        XCTAssertEqual(legacyCode, 4002)

        let invalidParameters = MockRelay(key: daemon, mode: .invalidParameters)
        let invalidHandshake = RelaySecureChannel(uri: uri, transport: invalidParameters)
        do {
            try await invalidHandshake.open()
            XCTFail("Accepted reserved negotiation flags.")
        } catch {
            XCTAssertEqual(error as? RelaySecureChannel.ChannelError, .invalidHandshake)
        }
        let parameterCode = await invalidParameters.closeCode
        XCTAssertEqual(parameterCode, 4002)

        let badRecord = MockRelay(key: daemon, mode: .invalidRecord)
        let channel = RelaySecureChannel(uri: uri, transport: badRecord)
        try await channel.open()
        do {
            _ = try await channel.receive()
            XCTFail("Accepted invalid record.")
        } catch {
            XCTAssertEqual(error as? RelaySecureChannel.ChannelError, .invalidRecord)
        }
        let recordCode = await badRecord.closeCode
        XCTAssertEqual(recordCode, 4003)
    }

    @MainActor
    func testHelloRejectionClosesSession() async throws {
        let daemon = Curve25519.KeyAgreement.PrivateKey()
        let transport = MockRelay(key: daemon, mode: .rejectHello)
        let client = PaseoSessionClient(uri: try makeURI(daemon), clientID: "watch", transport: transport)
        try await client.connect()
        let rejection = try await client.receive()
        XCTAssertEqual(rejection, .helloRejected(reason: "incorrect_password", message: nil))
        let code = await transport.closeCode
        XCTAssertEqual(code, 1000)
    }

    @MainActor
    func testCancellingOpenStopsReceiveAndHelloRetries() async throws {
        let daemon = Curve25519.KeyAgreement.PrivateKey()
        let waiting = expectation(description: "Waiting for ready")
        let retried = expectation(description: "Retried hello")
        let finished = expectation(description: "Cancelled open returned")
        let transport = MockRelay(
            key: daemon, mode: .noReady, onRetry: { retried.fulfill() }, onReceiveWait: { waiting.fulfill() }
        )
        let channel = RelaySecureChannel(
            daemonPublicKey: daemon.publicKey.rawRepresentation, transport: transport,
            retryInterval: .milliseconds(5)
        )
        let initialStarts = await transport.startCount
        XCTAssertEqual(initialStarts, 0)
        let opening = Task {
            defer { finished.fulfill() }
            try await channel.open()
        }
        await fulfillment(of: [waiting, retried], timeout: 1)
        opening.cancel()
        await fulfillment(of: [finished], timeout: 1)
        let closeCode = await transport.closeCode
        XCTAssertEqual(closeCode, 1001)
        await channel.close()
        do {
            try await opening.value
            XCTFail("Cancelled open succeeded.")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let starts = await transport.startCount
        XCTAssertEqual(starts, 1)
        let helloCount = await transport.hellos.count
        try await Task.sleep(for: .milliseconds(30))
        let finalHelloCount = await transport.hellos.count
        XCTAssertEqual(helloCount, finalHelloCount)
    }

    @MainActor
    func testCancellingReceiveClosesOpenChannel() async throws {
        let daemon = Curve25519.KeyAgreement.PrivateKey()
        let waiting = expectation(description: "Waiting for record")
        let finished = expectation(description: "Cancelled receive returned")
        let transport = MockRelay(key: daemon, onReceiveWait: { waiting.fulfill() })
        let channel = RelaySecureChannel(uri: try makeURI(daemon), transport: transport)
        try await channel.open()
        let receiving = Task {
            defer { finished.fulfill() }
            return try await channel.receive()
        }
        await fulfillment(of: [waiting], timeout: 1)
        receiving.cancel()
        await fulfillment(of: [finished], timeout: 1)
        let closeCode = await transport.closeCode
        XCTAssertEqual(closeCode, 1001)
        await channel.close()
        do {
            _ = try await receiving.value
            XCTFail("Cancelled receive succeeded.")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    @MainActor
    func testBinaryNegotiationAcceptsBase64TextReply() async throws {
        let daemon = Curve25519.KeyAgreement.PrivateKey()
        let transport = MockRelay(key: daemon, mode: .base64Reply)
        let client = PaseoSessionClient(uri: try makeURI(daemon), clientID: "watch", transport: transport)
        try await client.connect()
        guard case .serverInfo = try await client.receive() else {
            return XCTFail("Expected server_info over Base64 text.")
        }
        await client.close()
    }

    @MainActor
    func testRecordEncodeErrorClosesWith4003() async throws {
        let daemon = Curve25519.KeyAgreement.PrivateKey()
        let transport = MockRelay(key: daemon)
        let channel = RelaySecureChannel(
            daemonPublicKey: daemon.publicKey.rawRepresentation, transport: transport,
            encodeRecord: { _, _, _ in throw NoiseError.nonceExhausted }
        )
        try await channel.open()
        do {
            try await channel.send(.text("sample"))
            XCTFail("Sent a record after encoding failed.")
        } catch {
            XCTAssertEqual(error as? NoiseError, .nonceExhausted)
        }
        let closeCode = await transport.closeCode
        let writes = await transport.writeCount
        XCTAssertEqual(closeCode, 4003)
        XCTAssertEqual(writes, 0)
    }

    @MainActor
    func testCloseStopsEveryQueuedWrite() async throws {
        let daemon = Curve25519.KeyAgreement.PrivateKey()
        let started = expectation(description: "First write reached the transport")
        let encoded = expectation(description: "All three writes encoded")
        encoded.expectedFulfillmentCount = 3
        let transport = MockRelay(key: daemon, mode: .blockedWrite, onWrite: { started.fulfill() })
        let channel = RelaySecureChannel(
            daemonPublicKey: daemon.publicKey.rawRepresentation, transport: transport,
            encodeRecord: { data, kind, cipher in
                let record = try ProtectedRecords.encode(data, kind: kind, sender: &cipher)
                encoded.fulfill()
                return record
            }
        )
        try await channel.open()
        let first = Task { try await channel.send(.text("first")) }
        await fulfillment(of: [started], timeout: 1)
        let queued = (0..<2).map { index in
            Task { try await channel.send(.text("queued \(index)")) }
        }
        await fulfillment(of: [encoded], timeout: 1)
        await channel.close()
        try await first.value
        for write in queued {
            do {
                try await write.value
                XCTFail("Queued write succeeded after close.")
            } catch {
                XCTAssertTrue(error is CancellationError || error as? RelaySecureChannel.ChannelError == .closed)
            }
        }
        let writes = await transport.writeCount
        XCTAssertEqual(writes, 1)
    }

    func testRPCRequestFieldsAndDecodingVariants() throws {
        typealias Wire = PaseoWireMessages
        let requests: [(Wire.Request, String)] = [
            (.fetchAgents(requestID: "r"), "fetch_agents_request"),
            (.fetchWorkspaces(requestID: "r"), "fetch_workspaces_request"),
            (.sendAgentMessage(requestID: "r", agentID: "a", text: "text", messageID: "m"), "send_agent_message_request"),
            (.createAgent(requestID: "r", workspaceID: "w", initialPrompt: "text", config: ["cwd": .string("/")]), "create_agent_request"),
            (.cancelAgent(requestID: "r", agentID: "a"), "cancel_agent_request"),
            (.fetchTimeline(requestID: "r", agentID: "a", limit: 10), "fetch_agent_timeline_request"),
            (.setTimelineSubscription(requestID: "r", agentIDs: ["a"]), "agent.timeline.set_subscription.request"),
            (.agentPermissionResponse(agentID: "a", requestID: "r", behavior: .allow, selectedActionID: "s"), "agent_permission_response"),
        ]
        let messages = try requests.map { request, type in
            let json = try JSONDecoder().decode(Wire.Object.self, from: Data(Wire.encode(request).utf8))
            let message = try XCTUnwrap(json["message"]?.object)
            XCTAssertEqual(json["type"], .string("session"))
            XCTAssertEqual(message["type"], .string(type))
            XCTAssertEqual(message["requestId"], .string("r"))
            return message
        }
        XCTAssertEqual(messages[5]["direction"], .string("tail"))
        XCTAssertEqual(messages[5]["projection"], .string("projected"))
        XCTAssertEqual(messages[7]["response"]?.object?["selectedActionId"], .string("s"))
        XCTAssertEqual(try Wire.decode(#"{"type":"hello.rejected","reason":"new_reason","future":true}"#),
                       .helloRejected(reason: "new_reason", message: nil))
        XCTAssertEqual(try Wire.decode(#"{"type":"session","message":{"type":"agent_update","payload":{"kind":"remove","agentId":"a","future":null}}}"#),
                       .agentUpdate(.remove(agentID: "a")))
        let createFailure = try Wire.decode(#"{"type":"session","message":{"type":"status","payload":{"status":"agent_create_failed","requestId":"r","error":"Workspace missing"}}}"#)
        guard case .response(.agentCreateFailed, let failure) = createFailure else {
            return XCTFail("Expected an agent create failure.")
        }
        XCTAssertEqual(failure["requestId"], .string("r"))
        XCTAssertEqual(failure["error"], .string("Workspace missing"))
        XCTAssertEqual(try Wire.decode(#"{"type":"new.top.level","extra":[1e999,{"nested":true}]}"#),
                       .unknown(type: "new.top.level"))
    }

    private func makeURI(_ daemon: Curve25519.KeyAgreement.PrivateKey) throws -> RelayConnectionURI {
        let key = daemon.publicKey.rawRepresentation.base64EncodedString().replacingOccurrences(of: "+", with: "%2B")
        return try RelayConnectionURI("relay://relay.example:443/test-host?key=\(key)&security=protected&ssl=true&password=test%2Bpassword")
    }
}

actor MockRelay: RelayWebSocketTransport {
    enum Mode { case normal, legacy, retry, invalidParameters, invalidRecord, rejectHello, noReady, base64Reply, blockedWrite, storeFlow, silentPing, failedPing, networkFailure }

    private let mode: Mode
    private var noise: NoiseNK
    private var keys: (send: NoiseCipherState, receive: NoiseCipherState)?
    private var frames: [RelayWebSocketFrame] = []
    private var blockedWrite: CheckedContinuation<Void, Never>?
    private let onRetry: (@Sendable () -> Void)?
    private let onReceiveWait: (@Sendable () -> Void)?
    private let onWrite: (@Sendable () -> Void)?
    private(set) var writeCount = 0
    private(set) var startCount = 0
    private var waiter: CheckedContinuation<RelayWebSocketFrame, Error>?
    private(set) var hellos: [String] = []
    private(set) var appMessages: [PaseoWireMessages.Object] = []
    private(set) var closeCode: Int?

    init(
        key: Curve25519.KeyAgreement.PrivateKey,
        mode: Mode = .normal,
        onRetry: (@Sendable () -> Void)? = nil,
        onReceiveWait: (@Sendable () -> Void)? = nil,
        onWrite: (@Sendable () -> Void)? = nil
    ) {
        self.mode = mode
        self.onRetry = onRetry
        self.onReceiveWait = onReceiveWait
        self.onWrite = onWrite
        noise = NoiseNK(daemonPrivateKey: key)
    }

    func start() {
        startCount += 1
    }

    func send(_ frame: RelayWebSocketFrame) async throws {
        if mode == .networkFailure { throw URLError(.networkConnectionLost) }
        if case .text(let text) = frame, text.hasPrefix("{") {
            try receiveHello(text)
            return
        }
        writeCount += 1
        if mode == .blockedWrite, writeCount == 1 {
            await withCheckedContinuation {
                blockedWrite = $0
                onWrite?()
            }
            return
        }
        guard var keys else { throw RelaySecureChannel.ChannelError.invalidHandshake }
        let bytes: Data
        switch frame {
        case .binary(let data) where mode != .retry: bytes = data
        case .text(let data) where mode == .retry:
            bytes = try XCTUnwrap(Data(base64Encoded: data))
        default: throw RelaySecureChannel.ChannelError.invalidRecord
        }
        let decoded = try ProtectedRecords.decode(bytes, receiver: &keys.receive)
        let app = try JSONDecoder().decode(PaseoWireMessages.Object.self, from: decoded.data)
        appMessages.append(app)
        self.keys = keys
        switch app["type"]?.string {
        case "hello" where usesManualReplies, "session" where usesManualReplies:
            break
        case "hello" where mode == .rejectHello:
            try sendText(#"{"type":"hello.rejected","reason":"incorrect_password","extra":true}"#)
        case "hello":
            try sendText(#"{"type":"session","message":{"type":"status","payload":{"status":"server_info","serverId":"test-host","features":{"future":true},"other":[1,2,3]}}}"#)
            try sendText(#"{"type":"ping","newField":true}"#)
            try sendText(#"{"type":"session","message":{"type":"future.session.event","payload":42}}"#)
        case "ping" where mode == .failedPing:
            throw URLError(.networkConnectionLost)
        case "ping" where mode == .silentPing:
            break
        case "ping":
            try sendText(#"{"type":"pong"}"#)
        case "session":
            try sendText(#"{"type":"session","message":{"type":"fetch_agents_response","payload":{"requestId":"agents-1","entries":[],"pageInfo":{"hasMore":false}}}}"#)
        default: break
        }
    }

    private var usesManualReplies: Bool {
        mode == .storeFlow || mode == .silentPing || mode == .failedPing
    }

    func receive() async throws -> RelayWebSocketFrame {
        if !frames.isEmpty { return frames.removeFirst() }
        guard closeCode == nil else { throw RelaySecureChannel.ChannelError.closed }
        return try await withCheckedThrowingContinuation {
            waiter = $0
            onReceiveWait?()
        }
    }

    func close(code: Int) {
        closeCode = code
        blockedWrite?.resume()
        blockedWrite = nil
        waiter?.resume(throwing: RelaySecureChannel.ChannelError.closed)
        waiter = nil
    }

    private func receiveHello(_ text: String) throws {
        hellos.append(text)
        if hellos.count == 2 { onRetry?() }
        if mode == .noReady { return }
        let hello = try JSONDecoder().decode(PaseoWireMessages.Object.self, from: Data(text.utf8))
        XCTAssertEqual(hello["type"], .string("e2ee_hello"))
        if mode == .legacy {
            enqueue(.text(#"{"type":"e2ee_ready"}"#))
            return
        }
        guard keys == nil, mode != .retry || hellos.count >= 2 else { return }
        let message = try XCTUnwrap(hello["protected"]?.object?["message"]?.string)
        let bytes = try XCTUnwrap(Data(base64Encoded: message))
        let key = try XCTUnwrap(hello["key"]?.string)
        let independentKey = try XCTUnwrap(Data(base64Encoded: key))
        XCTAssertEqual(independentKey.count, 32)
        XCTAssertNotEqual(independentKey, bytes.prefix(32))
        XCTAssertEqual(try noise.readMessage(bytes), Data([1, 1]))
        let flags: UInt8
        switch mode {
        case .retry: flags = 0
        case .invalidParameters: flags = 3
        default: flags = 1
        }
        let message2 = try noise.writeMessage(Data([1, flags]))
        keys = try noise.split()
        let ready = "{\"type\":\"e2ee_ready\",\"protected\":{\"v\":1,\"message\":\"\(message2.base64EncodedString())\"}}"
        enqueue(.text(ready))
        if mode == .retry { enqueue(.text(ready)) }
        if mode == .invalidRecord { enqueue(.binary(Data([0, 3, 1, 2, 3]))) }
    }

    func sendText(_ text: String) throws {
        guard var keys else { throw RelaySecureChannel.ChannelError.invalidHandshake }
        let wire = try ProtectedRecords.encode(Data(text.utf8), kind: .text, sender: &keys.send)
        self.keys = keys
        enqueue(mode == .retry || mode == .base64Reply ? .text(wire.base64EncodedString()) : .binary(wire))
    }

    private func enqueue(_ frame: RelayWebSocketFrame) {
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: frame)
        } else {
            frames.append(frame)
        }
    }
}
