import CryptoKit
import Foundation
import XCTest
@testable import PaseoWatchCore

final class RelayCoreTests: XCTestCase {
    func testDirectAndWrappedConnectionURI() throws {
        let key = Data(repeating: 255, count: 32)
        let direct = "relay://relay.example:443/host%2B1?key=\(key.base64EncodedString())&security=protected&password=a%2B%26b"
        let uri = try RelayConnectionURI(direct)
        XCTAssertEqual(uri.webSocketURL.absoluteString, "wss://relay.example:443/ws?serverId=host%2B1&role=client&v=2")
        XCTAssertEqual(uri.daemonPublicKey, key)
        XCTAssertEqual(uri.serverID, "host+1")
        XCTAssertEqual(uri.password, "a+&b")
        var wrapper = URLComponents()
        wrapper.scheme = "https"
        wrapper.host = "paseo.example"
        wrapper.fragment = "connect=\(direct)"
        let wrapped = try RelayConnectionURI(try XCTUnwrap(wrapper.url).absoluteString)
        XCTAssertEqual(wrapped.webSocketURL, uri.webSocketURL)
        XCTAssertEqual(wrapped.password, uri.password)
        XCTAssertEqual(
            try RelayConnectionURI(direct.replacingOccurrences(of: ":443", with: ":8080") + "&ssl=true")
                .webSocketURL.scheme, "wss"
        )
        XCTAssertEqual(
            try RelayConnectionURI(direct.replacingOccurrences(of: ":443", with: ":8080"))
                .webSocketURL.scheme, "ws"
        )
    }

    func testMissingAndDuplicateConnectionFields() throws {
        let key = Data(repeating: 1, count: 32).base64EncodedString()
        let query = "key=\(key)&security=protected"
        XCTAssertThrowsError(try RelayConnectionURI("relay://relay.example:443/?\(query)"))
        XCTAssertThrowsError(try RelayConnectionURI("relay://relay.example:443/id?security=protected"))
        XCTAssertThrowsError(try RelayConnectionURI("relay://relay.example:443/id?key=\(key)"))
        XCTAssertThrowsError(try RelayConnectionURI("relay://relay.example:443/id?\(query)&key=\(key)"))
        XCTAssertThrowsError(try RelayConnectionURI("https://paseo.example/#connect=%E0"))
    }

    func testFormEncodedPasswordAndExplicitTLSWithIPv6() throws {
        let key = Data(repeating: 251, count: 32)
        let encodedKey = key.base64EncodedString().replacingOccurrences(of: "+", with: "%2B")
        let query = "key=\(encodedKey)&security=protected"

        let uri = try RelayConnectionURI("relay://[2001:db8::1]:443/id?\(query)&ssl=false&password=two+words")
        XCTAssertEqual(uri.webSocketURL.absoluteString, "ws://[2001:db8::1]:443/ws?serverId=id&role=client&v=2")
        XCTAssertEqual(uri.daemonPublicKey, key)
        XCTAssertEqual(uri.password, "two words")
        let empty = try RelayConnectionURI("relay://relay.example:443/id?\(query)&password=")
        XCTAssertNil(empty.password)
        XCTAssertEqual(empty.webSocketURL.scheme, "wss")
        let hello = try PaseoWireMessages.encodeHello(clientID: "watch", password: empty.password)
        XCTAssertNil(try JSONDecoder().decode(PaseoWireMessages.Object.self, from: Data(hello.utf8))["auth"])
        XCTAssertThrowsError(try RelayConnectionURI("relay://relay.example/id?\(query)")) {
            XCTAssertEqual($0 as? RelayConnectionURI.ParseError, .invalidURL)
        }
        XCTAssertThrowsError(try RelayConnectionURI("relay://relay.example:443/id?\(query)&ssl=other"))
    }

    func testRecordLengthClaimsAtSigned32BitBoundaries() throws {
        let cases: [(length: UInt32, chunks: UInt64, wireLength: UInt64)] = [
            (0x7fff_ffff, 32_780, 0x800c_011f),
            (0x7ff4_0000, 32_768, 0x8000_0000),
            (0x8000_0000, 32_780, 0x800c_0120),
        ]
        for example in cases {
            let layout = ProtectedRecords.recordLayout(for: example.length)
            XCTAssertEqual(layout.chunks, example.chunks)
            XCTAssertEqual(layout.wireLength, example.wireLength)
            var sender = NoiseCipherState(key: testKey)
            var receiver = sender
            var length = example.length.bigEndian
            let header = Data([0, 1]) + withUnsafeBytes(of: &length) { Data($0) }
            let sealed = try sender.encrypt(header)
            let record = Data([0, UInt8(sealed.count)]) + sealed
            XCTAssertThrowsError(try ProtectedRecords.decode(record, receiver: &receiver)) {
                XCTAssertEqual($0 as? ProtectedRecords.RecordError, .invalidLength)
            }
        }
    }

    func testURLSessionConfigurationAllowsExpensiveAndConstrainedNetworks() {
        let configuration = URLSessionRelayWebSocketTransport.configuration()
        XCTAssertTrue(configuration.allowsExpensiveNetworkAccess)
        XCTAssertTrue(configuration.allowsConstrainedNetworkAccess)
        XCTAssertFalse(configuration.waitsForConnectivity)
    }

    func testURLSessionTransportIsSuspendedWithLargerMessageLimit() throws {
        let url = try XCTUnwrap(URL(string: "wss://relay.example:443/ws"))
        let task = URLSession.shared.webSocketTask(with: url)
        let transport = URLSessionRelayWebSocketTransport(task: task)
        withExtendedLifetime(transport) {
            XCTAssertEqual(task.state, .suspended)
            XCTAssertEqual(task.maximumMessageSize, 8 * 1024 * 1024)
        }
    }

    func testNoiseStandardVectors() throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "nk-25519-chachapoly-sha256", withExtension: "json"))
        let vectors = try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: fixture))
        for vector in vectors.vectors {
            var client = try NoiseNK(
                daemonPublicKey: hex(vector.init_remote_static),
                ephemeral: Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex(vector.init_ephemeral)),
                prologue: hex(vector.init_prologue)
            )
            var daemon = try NoiseNK(
                daemonPrivateKey: Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex(vector.resp_static)),
                ephemeral: Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex(vector.resp_ephemeral)),
                prologue: hex(vector.resp_prologue)
            )
            let first = try client.writeMessage(hex(vector.messages[0].payload))
            XCTAssertEqual(first, hex(vector.messages[0].ciphertext))
            XCTAssertEqual(try daemon.readMessage(first), hex(vector.messages[0].payload))
            let second = try daemon.writeMessage(hex(vector.messages[1].payload))
            XCTAssertEqual(second, hex(vector.messages[1].ciphertext))
            XCTAssertEqual(try client.readMessage(second), hex(vector.messages[1].payload))
            XCTAssertEqual(client.handshakeHash, daemon.handshakeHash)
            if let hash = vector.handshake_hash {
                XCTAssertEqual(client.handshakeHash, hex(hash))
            }
            var clientKeys = try client.split()
            var daemonKeys = try daemon.split()
            XCTAssertThrowsError(try client.split())
            for (index, message) in vector.messages.dropFirst(2).enumerated() {
                let ciphertext: Data
                let plaintext: Data
                if index.isMultiple(of: 2) {
                    ciphertext = try clientKeys.send.encrypt(hex(message.payload))
                    plaintext = try daemonKeys.receive.decrypt(ciphertext)
                } else {
                    ciphertext = try daemonKeys.send.encrypt(hex(message.payload))
                    plaintext = try clientKeys.receive.decrypt(ciphertext)
                }
                XCTAssertEqual(ciphertext, hex(message.ciphertext))
                XCTAssertEqual(plaintext, hex(message.payload))
            }
        }
    }

    func testProtectedRecordRoundTrips() throws {
        var sender = NoiseCipherState(key: testKey)
        var receiver = NoiseCipherState(key: testKey)
        for size in [0, 13, 65_513, 65_514, 131_027] {
            let data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
            let kind: ProtectedRecords.Kind = size < 65_514 ? .text : .binary
            let wire = try ProtectedRecords.encode(data, kind: kind, sender: &sender)
            let decoded = try ProtectedRecords.decode(wire, receiver: &receiver)
            XCTAssertEqual(decoded.kind, kind)
            XCTAssertEqual(decoded.data, data)
        }
    }

    func testProtectedRecordsRejectTruncationReplayAndReordering() throws {
        var sender = NoiseCipherState(key: testKey)
        var receiver = NoiseCipherState(key: testKey)
        let data = Data(repeating: 0x12, count: ProtectedRecords.maxChunkData + 1)
        let first = try ProtectedRecords.encode(data, kind: .binary, sender: &sender)
        let second = try ProtectedRecords.encode(Data([1]), kind: .binary, sender: &sender)
        for invalid in [Data(), Data(first.dropLast()), first + Data([0]),
                        Data(first.dropFirst(65_537)) + first.prefix(65_537), second] {
            XCTAssertThrowsError(try ProtectedRecords.decode(invalid, receiver: &receiver))
        }
        XCTAssertEqual(try ProtectedRecords.decode(first, receiver: &receiver).data, data)
        XCTAssertThrowsError(try ProtectedRecords.decode(first, receiver: &receiver))
        XCTAssertEqual(try ProtectedRecords.decode(second, receiver: &receiver).data, Data([1]))
    }

    func testAuthenticatedBadHeadersAndLengthClaims() throws {
        let invalidHeaders: [[UInt8]] = [
            [2, 3, 0, 0, 0, 0], [0, 7, 0, 0, 0, 0],
            [0, 2, 0, 0, 0, 0], [0, 1, 0, 0, 0, 0],
            [0, 3, 255, 255, 255, 255],
        ]
        for header in invalidHeaders {
            var sender = NoiseCipherState(key: testKey)
            var receiver = sender
            let sealed = try sender.encrypt(Data(header))
            let wire = Data([0, UInt8(sealed.count)]) + sealed
            XCTAssertThrowsError(try ProtectedRecords.decode(wire, receiver: &receiver))
        }
    }

    private var testKey: SymmetricKey { SymmetricKey(data: Data(repeating: 7, count: 32)) }

    private func hex(_ value: String) -> Data {
        let bytes = Array(value.utf8)
        func digit(_ byte: UInt8) -> UInt8 { byte >= 97 ? byte - 87 : byte - 48 }
        return Data(stride(from: 0, to: bytes.count, by: 2).map {
            digit(bytes[$0]) << 4 | digit(bytes[$0 + 1])
        })
    }

    private struct VectorFile: Decodable {
        let vectors: [Vector]
    }

    private struct Vector: Decodable {
        let init_prologue: String
        let init_ephemeral: String
        let init_remote_static: String
        let resp_prologue: String
        let resp_static: String
        let resp_ephemeral: String
        let handshake_hash: String?
        let messages: [Message]

        struct Message: Decodable {
            let payload: String
            let ciphertext: String
        }
    }
}
