import CryptoKit
import Foundation

public actor RelaySecureChannel {
    public enum ChannelError: Error, Equatable {
        case invalidState, invalidHandshake, invalidRecord, receiveInProgress, closed
    }

    private enum State {
        case waiting, handshaking, open, closed
    }

    private struct Ready: Decodable {
        struct Protected: Decodable {
            let v: Int
            let message: String
        }
        let type: String
        let protected: Protected?
    }

    typealias RecordEncoder = @Sendable (Data, ProtectedRecords.Kind, inout NoiseCipherState) throws -> Data

    private let transport: any RelayWebSocketTransport
    private let daemonPublicKey: Data
    private let retryInterval: Duration
    private let encodeRecord: RecordEncoder
    private var state = State.waiting
    private var binaryCiphertext = false
    private var readyText: String?
    private var sender: NoiseCipherState?
    private var receiver: NoiseCipherState?
    private var isReceiving = false
    private var handshakeRetryError: (any Error)?
    private var handshakeRetry: Task<Void, Never>?
    private var sendTail: Task<Void, Error>?
    private var pendingSends = 0

    public init(uri: RelayConnectionURI, transport: (any RelayWebSocketTransport)? = nil) {
        self.init(daemonPublicKey: uri.daemonPublicKey,
                  transport: transport ?? URLSessionRelayWebSocketTransport(url: uri.webSocketURL))
    }

    init(
        daemonPublicKey: Data,
        transport: any RelayWebSocketTransport,
        retryInterval: Duration = .seconds(1),
        encodeRecord: @escaping RecordEncoder = ProtectedRecords.encode
    ) {
        self.daemonPublicKey = daemonPublicKey
        self.transport = transport
        self.retryInterval = retryInterval
        self.encodeRecord = encodeRecord
    }

    public func open() async throws {
        guard state == .waiting else { throw ChannelError.invalidState }
        state = .handshaking
        try await withTaskCancellationHandler {
            try await performHandshake()
        } onCancel: {
            Task { await self.close(code: 1001) }
        }
    }

    private func performHandshake() async throws {
        defer {
            handshakeRetry?.cancel()
            handshakeRetry = nil
        }
        do {
            try Task.checkCancellation()
            await transport.start()
            try Task.checkCancellation()
            guard state == .handshaking else { throw ChannelError.closed }
            var noise = try NoiseNK(daemonPublicKey: daemonPublicKey)
            let message = try noise.writeMessage(Data([1, 1]))
            let hello: [String: Any] = [
                "type": "e2ee_hello",
                "key": Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString(),
                "capabilities": ["binaryCiphertext": true],
                "protected": ["v": 1, "message": message.base64EncodedString()],
            ]
            let data = try JSONSerialization.data(withJSONObject: hello)
            let helloText = String(decoding: data, as: UTF8.self)
            try await transport.send(.text(helloText))
            try Task.checkCancellation()
            guard state == .handshaking else { throw ChannelError.closed }
            handshakeRetry = Task {
                do {
                    while !Task.isCancelled {
                        try await Task.sleep(for: retryInterval)
                        guard state == .handshaking else { return }
                        try await transport.send(.text(helloText))
                    }
                } catch {
                    if !Task.isCancelled, state == .handshaking {
                        handshakeRetryError = error
                        await close(code: 4002)
                    }
                }
            }

            while state == .handshaking {
                let frame = try await transport.receive()
                try Task.checkCancellation()
                guard state == .handshaking else { throw ChannelError.closed }
                guard case .text(let text) = frame,
                      let envelope = try? JSONDecoder().decode(MessageType.self, from: Data(text.utf8)),
                      envelope.type == "e2ee_ready" else { continue }
                guard let ready = try? JSONDecoder().decode(Ready.self, from: Data(text.utf8)),
                      let protected = ready.protected, protected.v == 1,
                      let reply = Data(base64Encoded: protected.message),
                      let params = try? noise.readMessage(reply), params.count == 2,
                      params[0] == 1, (params[1] & 0xfe) == 0 else {
                    throw ChannelError.invalidHandshake
                }
                (sender, receiver) = try noise.split()
                binaryCiphertext = params[1] == 1
                readyText = text
                state = .open
                return
            }
            throw ChannelError.closed
        } catch {
            if Task.isCancelled {
                await close(code: 1001)
                throw CancellationError()
            }
            await close(code: 4002)
            throw handshakeRetryError ?? error
        }
    }

    public func send(_ frame: RelayWebSocketFrame) async throws {
        guard state == .open, var cipher = sender else { throw ChannelError.invalidState }
        let record: Data
        do {
            switch frame {
            case .text(let text): record = try encodeRecord(Data(text.utf8), .text, &cipher)
            case .binary(let data): record = try encodeRecord(data, .binary, &cipher)
            }
        } catch {
            await close(code: 4003)
            throw error
        }
        sender = cipher
        let wire: RelayWebSocketFrame = binaryCiphertext ? .binary(record) : .text(record.base64EncodedString())

        // Queue writes in the same order in which the actor assigned their nonces.
        let previous = sendTail
        let write = Task {
            try await previous?.value
            try Task.checkCancellation()
            guard state == .open else { throw ChannelError.closed }
            try await transport.send(wire)
        }
        sendTail = write
        pendingSends += 1
        defer {
            pendingSends -= 1
            if pendingSends == 0 { sendTail = nil }
        }
        do {
            try await write.value
        } catch {
            await close()
            throw error
        }
    }

    public func receive() async throws -> RelayWebSocketFrame {
        guard state == .open, let cipher = receiver else { throw ChannelError.invalidState }
        guard !isReceiving else { throw ChannelError.receiveInProgress }
        isReceiving = true
        defer { isReceiving = false }
        return try await withTaskCancellationHandler {
            try await receiveRecord(using: cipher)
        } onCancel: {
            Task { await self.close(code: 1001) }
        }
    }

    private func receiveRecord(using cipher: NoiseCipherState) async throws -> RelayWebSocketFrame {
        let wire: RelayWebSocketFrame
        do {
            try Task.checkCancellation()
            var frame = try await transport.receive()
            // A retried hello can leave another copy of ready in flight.
            while let readyText, frame == .text(readyText), state == .open {
                try Task.checkCancellation()
                frame = try await transport.receive()
            }
            try Task.checkCancellation()
            wire = frame
        } catch {
            if Task.isCancelled {
                await close(code: 1001)
                throw CancellationError()
            }
            await close()
            throw error
        }
        guard state == .open else { throw ChannelError.closed }
        do {
            let record: Data
            switch wire {
            case .binary(let data) where binaryCiphertext:
                record = data
            case .text(let text):
                guard let data = Data(base64Encoded: text) else { throw ChannelError.invalidRecord }
                record = data
            default:
                throw ChannelError.invalidRecord
            }
            var cipher = cipher
            let result = try ProtectedRecords.decode(record, receiver: &cipher)
            receiver = cipher
            switch result.kind {
            case .binary: return .binary(result.data)
            case .text:
                guard let text = String(data: result.data, encoding: .utf8) else {
                    throw ChannelError.invalidRecord
                }
                return .text(text)
            }
        } catch {
            await close(code: 4003)
            throw ChannelError.invalidRecord
        }
    }

    public func close(code: Int = 1000) async {
        guard state != .closed else { return }
        state = .closed
        sender = nil
        receiver = nil
        readyText = nil
        handshakeRetry?.cancel()
        sendTail?.cancel()
        await transport.close(code: code)
    }

    private struct MessageType: Decodable {
        let type: String
    }
}
