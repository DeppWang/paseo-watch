import Foundation

/// Call receive() in a single loop to process events, replies, and keepalives.
public actor PaseoSessionClient {
    public enum SessionError: Error, Equatable {
        case invalidState, expectedText, receiveInProgress
    }

    private enum State {
        case idle, opening, awaitingServerInfo, ready, closed
    }

    private let channel: RelaySecureChannel
    private let clientID: String
    private let password: String?
    private var state = State.idle
    private var isReceiving = false
    public private(set) var serverInfo: PaseoWireMessages.ServerInfo?

    public init(uri: RelayConnectionURI, clientID: String, transport: (any RelayWebSocketTransport)? = nil) {
        channel = RelaySecureChannel(uri: uri, transport: transport)
        self.clientID = clientID
        password = uri.password
    }

    /// Opens the encrypted channel and sends hello. The session becomes ready on server_info.
    public func connect() async throws {
        guard state == .idle else { throw SessionError.invalidState }
        state = .opening
        do {
            let hello = try PaseoWireMessages.encodeHello(clientID: clientID, password: password)
            try await channel.open()
            try await channel.send(.text(hello))
            guard state == .opening else { throw SessionError.invalidState }
            state = .awaitingServerInfo
        } catch {
            await close()
            throw error
        }
    }

    public func send(_ request: PaseoWireMessages.Request) async throws {
        guard state == .ready else { throw SessionError.invalidState }
        let text = try PaseoWireMessages.encode(request)
        try await sendText(text)
    }

    public func ping() async throws {
        guard state == .ready else { throw SessionError.invalidState }
        try await sendText("{\"type\":\"ping\"}")
    }

    public func receive() async throws -> PaseoWireMessages.Incoming {
        guard state == .ready || state == .awaitingServerInfo else { throw SessionError.invalidState }
        guard !isReceiving else { throw SessionError.receiveInProgress }
        isReceiving = true
        defer { isReceiving = false }
        let frame: RelayWebSocketFrame
        do {
            frame = try await channel.receive()
        } catch {
            await close()
            throw error
        }
        guard state != .closed else { throw SessionError.invalidState }
        guard case .text(let text) = frame else { throw SessionError.expectedText }
        let incoming = try PaseoWireMessages.decode(text)
        switch incoming {
        case .helloRejected:
            await close()
        case .serverInfo(let info):
            serverInfo = info
            state = .ready
        default:
            break
        }
        return incoming
    }

    public func close() async {
        guard state != .closed else { return }
        state = .closed
        serverInfo = nil
        await channel.close()
    }

    private func sendText(_ text: String) async throws {
        do {
            try await channel.send(.text(text))
        } catch {
            await close()
            throw error
        }
    }
}
