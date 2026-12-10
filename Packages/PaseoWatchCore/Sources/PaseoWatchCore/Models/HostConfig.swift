import Foundation

public struct HostConfig: Equatable, Sendable {
    public let pairingLink: String
    public let relay: RelayConnectionURI

    public init(validating pairingLink: String) throws {
        let trimmed = pairingLink.trimmingCharacters(in: .whitespacesAndNewlines)
        relay = try RelayConnectionURI.parse(trimmed)
        self.pairingLink = trimmed
    }

    public init?(pairingLink: String) {
        try? self.init(validating: pairingLink)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pairingLink == rhs.pairingLink
    }
}
