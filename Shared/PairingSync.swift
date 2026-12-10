import Combine
import Foundation
import PaseoWatchCore
import WatchConnectivity

@MainActor
final class PairingSync: NSObject, ObservableObject, WCSessionDelegate {
    struct Delivery: Equatable, Sendable {
        let text: String
        let stamp: Double
    }

    @Published private(set) var incomingPairing: Delivery?
    @Published private(set) var isReady = false
    @Published private(set) var status = "Waiting for WatchConnectivity."

    private let session = WCSession.isSupported() ? WCSession.default : nil
    private let stamps = PairingStampStore()
    nonisolated private static let pairingKey = "pairingLink"
    nonisolated private static let stampKey = "pairingTimestamp"

    override init() {
        super.init()
        session?.delegate = self
        session?.activate()
        if session == nil { status = "WatchConnectivity is unavailable." }
    }

    #if os(iOS)
    func send(_ host: HostConfig) {
        guard let session, session.activationState == .activated else {
            status = "Saved on iPhone. WatchConnectivity is inactive."
            return
        }
        guard session.isPaired, session.isWatchAppInstalled else {
            status = "Saved on iPhone. Install Paseo on your paired watch to sync."
            return
        }
        let stamp = max(Date().timeIntervalSince1970, (stamps.latest ?? 0).nextUp)
        stamps.record(stamp)
        let payload: [String: Any] = [
            Self.pairingKey: host.pairingLink,
            Self.stampKey: stamp,
        ]
        do {
            try session.updateApplicationContext(payload)
            session.transferUserInfo(payload)
            status = "Saved on iPhone. Sync queued for Apple Watch."
        } catch {
            session.transferUserInfo(payload)
            status = "Saved on iPhone. Background sync queued."
        }
    }

    nonisolated func session(
        _ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: (any Error)?
    ) {
        let stamp = userInfoTransfer.userInfo[Self.stampKey] as? Double
        let succeeded = error == nil
        Task { @MainActor in
            guard stamp == stamps.latest else { return }
            status = succeeded ? "Pairing link transferred to Apple Watch." : "Watch transfer failed. Try syncing again."
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        Task { @MainActor in
            isReady = false
            status = "WatchConnectivity is inactive."
        }
    }

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }
    #endif

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith state: WCSessionActivationState,
        error: (any Error)?
    ) {
        let ready = state == .activated && error == nil
        Task { @MainActor in
            isReady = ready
            status = ready ? "WatchConnectivity is ready." : "WatchConnectivity could not start."
            #if os(watchOS)
            if ready, let context = self.session?.receivedApplicationContext {
                apply(Self.link(from: context))
            }
            #endif
        }
    }

    nonisolated func session(
        _ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]
    ) {
        #if os(watchOS)
        let link = Self.link(from: applicationContext)
        Task { @MainActor in apply(link) }
        #endif
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        #if os(watchOS)
        let transfer = Self.link(from: userInfo)
        let context = Self.link(from: session.receivedApplicationContext)
        Task { @MainActor in
            apply(context)
            apply(transfer)
        }
        #endif
    }

    #if os(watchOS)
    nonisolated private static func link(from payload: [String: Any]) -> Delivery? {
        guard let link = payload[pairingKey] as? String else { return nil }
        return Delivery(text: link, stamp: payload[stampKey] as? Double ?? 0)
    }

    private func apply(_ link: Delivery?) {
        guard let link, stamps.isNew(link.stamp),
              incomingPairing.map({ link.stamp > $0.stamp }) ?? true else { return }
        incomingPairing = link
    }

    func finishPairing(_ delivery: Delivery, saved: Bool) {
        guard incomingPairing == delivery else { return }
        if saved { stamps.record(delivery.stamp) }
        incomingPairing = nil
    }
    #endif
}
