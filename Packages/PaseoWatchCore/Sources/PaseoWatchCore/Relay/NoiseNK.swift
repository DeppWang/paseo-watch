import CryptoKit
import Foundation

public enum NoiseError: Error, Equatable {
    case unexpectedHandshakeStep
    case invalidMessageLength
    case nonceExhausted
    case authenticationFailed
}

/// Keep one live state per direction. Copying a live state and using both copies repeats nonces.
public struct NoiseCipherState: Sendable {
    private let key: SymmetricKey
    private var counter: UInt64 = 0

    init(key: SymmetricKey) {
        self.key = key
    }

    private func nonce() throws -> ChaChaPoly.Nonce {
        guard counter < UInt64.max else { throw NoiseError.nonceExhausted }
        var littleEndian = counter.littleEndian
        let bytes = withUnsafeBytes(of: &littleEndian) { Data($0) }
        return try ChaChaPoly.Nonce(data: Data(repeating: 0, count: 4) + bytes)
    }

    public mutating func encrypt(_ plaintext: Data, authenticating ad: Data = Data()) throws -> Data {
        guard plaintext.count <= 65_519 else { throw NoiseError.invalidMessageLength }
        let sealed = try ChaChaPoly.seal(plaintext, using: key, nonce: nonce(), authenticating: ad)
        counter += 1
        return sealed.ciphertext + sealed.tag
    }

    public mutating func decrypt(_ ciphertext: Data, authenticating ad: Data = Data()) throws -> Data {
        guard (16...65_535).contains(ciphertext.count) else { throw NoiseError.invalidMessageLength }
        let box = try ChaChaPoly.SealedBox(
            nonce: nonce(), ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16)
        )
        let plaintext: Data
        do {
            plaintext = try ChaChaPoly.open(box, using: key, authenticating: ad)
        } catch {
            throw NoiseError.authenticationFailed
        }
        counter += 1
        return plaintext
    }
}

public struct NoiseNK: Sendable {
    public static let paseoPrologue = Data("paseo-relay-e2ee/1".utf8)
    private enum Role: Sendable {
        case initiator(Curve25519.KeyAgreement.PublicKey)
        case responder(Curve25519.KeyAgreement.PrivateKey)
    }

    private let role: Role
    private let ephemeral: Curve25519.KeyAgreement.PrivateKey
    private var remoteEphemeral: Curve25519.KeyAgreement.PublicKey?
    private var step = 0
    private var chainingKey: Data
    private var cipher: NoiseCipherState?
    public private(set) var handshakeHash: Data

    public init(
        daemonPublicKey: Data,
        ephemeral: Curve25519.KeyAgreement.PrivateKey = .init(),
        prologue: Data = Self.paseoPrologue
    ) throws {
        let key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: daemonPublicKey)
        self.init(role: .initiator(key), staticPublicKey: daemonPublicKey, ephemeral: ephemeral, prologue: prologue)
    }

    public init(
        daemonPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        ephemeral: Curve25519.KeyAgreement.PrivateKey = .init(),
        prologue: Data = Self.paseoPrologue
    ) {
        self.init(role: .responder(daemonPrivateKey), staticPublicKey: daemonPrivateKey.publicKey.rawRepresentation,
                  ephemeral: ephemeral, prologue: prologue)
    }

    private init(role: Role, staticPublicKey: Data, ephemeral: Curve25519.KeyAgreement.PrivateKey, prologue: Data) {
        self.role = role
        self.ephemeral = ephemeral
        let name = Data("Noise_NK_25519_ChaChaPoly_SHA256".utf8)
        chainingKey = name
        handshakeHash = name
        mixHash(prologue)
        mixHash(staticPublicKey)
    }

    public mutating func writeMessage(_ payload: Data) throws -> Data {
        guard payload.count <= 65_487 else { throw NoiseError.invalidMessageLength }
        var next = self
        let publicKey = ephemeral.publicKey.rawRepresentation
        next.mixHash(publicKey)
        switch (role, step) {
        case (.initiator(let remoteStatic), 0):
            try next.mixKey(ephemeral, remoteStatic)
        case (.responder, 1):
            guard let remoteEphemeral else { throw NoiseError.unexpectedHandshakeStep }
            try next.mixKey(ephemeral, remoteEphemeral)
        default:
            throw NoiseError.unexpectedHandshakeStep
        }
        guard var cipher = next.cipher else { throw NoiseError.unexpectedHandshakeStep }
        let ciphertext = try cipher.encrypt(payload, authenticating: next.handshakeHash)
        next.cipher = cipher
        next.mixHash(ciphertext)
        next.step += 1
        self = next
        return publicKey + ciphertext
    }

    public mutating func readMessage(_ message: Data) throws -> Data {
        guard (48...65_535).contains(message.count) else { throw NoiseError.invalidMessageLength }
        var next = self
        let publicKey = Data(message.prefix(32))
        let remote = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
        next.mixHash(publicKey)
        switch (role, step) {
        case (.responder(let staticKey), 0):
            try next.mixKey(staticKey, remote)
        case (.initiator, 1):
            try next.mixKey(ephemeral, remote)
        default:
            throw NoiseError.unexpectedHandshakeStep
        }
        let ciphertext = Data(message.dropFirst(32))
        guard var cipher = next.cipher else { throw NoiseError.unexpectedHandshakeStep }
        let payload = try cipher.decrypt(ciphertext, authenticating: next.handshakeHash)
        next.cipher = cipher
        next.remoteEphemeral = remote
        next.mixHash(ciphertext)
        next.step += 1
        self = next
        return payload
    }

    public mutating func split() throws -> (send: NoiseCipherState, receive: NoiseCipherState) {
        guard step == 2 else { throw NoiseError.unexpectedHandshakeStep }
        step += 1
        let (first, second) = Self.deriveKeys(chainingKey, Data())
        let c1 = NoiseCipherState(key: SymmetricKey(data: first))
        let c2 = NoiseCipherState(key: SymmetricKey(data: second))
        switch role {
        case .initiator: return (c1, c2)
        case .responder: return (c2, c1)
        }
    }

    private mutating func mixHash(_ bytes: Data) {
        handshakeHash = Data(SHA256.hash(data: handshakeHash + bytes))
    }

    private mutating func mixKey(
        _ local: Curve25519.KeyAgreement.PrivateKey, _ remote: Curve25519.KeyAgreement.PublicKey
    ) throws {
        let secret = try local.sharedSecretFromKeyAgreement(with: remote)
        let bytes = secret.withUnsafeBytes { Data($0) }
        let (newChainingKey, key) = Self.deriveKeys(chainingKey, bytes)
        chainingKey = newChainingKey
        cipher = NoiseCipherState(key: SymmetricKey(data: key))
    }

    private static func deriveKeys(_ chainingKey: Data, _ input: Data) -> (Data, Data) {
        let tempKey = SymmetricKey(data: HMAC<SHA256>.authenticationCode(
            for: input, using: SymmetricKey(data: chainingKey)
        ))
        let first = Data(HMAC<SHA256>.authenticationCode(for: Data([1]), using: tempKey))
        let second = Data(HMAC<SHA256>.authenticationCode(for: first + Data([2]), using: tempKey))
        return (first, second)
    }
}
