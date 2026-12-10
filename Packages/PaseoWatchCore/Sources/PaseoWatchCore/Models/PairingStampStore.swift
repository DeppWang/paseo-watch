import Foundation

/// Stores delivery order only. The pairing link belongs in Keychain.
@MainActor
public struct PairingStampStore {
    private let defaults: UserDefaults
    private let key = "paseo.watch.latestPairingStamp"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var latest: Double? { defaults.object(forKey: key) as? Double }

    public func isNew(_ stamp: Double) -> Bool {
        guard stamp.isFinite, stamp >= 0 else { return false }
        return latest.map { stamp > $0 } ?? true
    }

    public func record(_ stamp: Double) {
        if isNew(stamp) { defaults.set(stamp, forKey: key) }
    }
}
