import Foundation
import os

struct RelayConnectionDiagnostic: Error, Sendable {
    static let logger = Logger(subsystem: "org.paseowatch", category: "Relay")

    let summary: String

    static func authority(_ url: URL?) -> String {
        guard let url, let scheme = url.scheme, let host = url.host,
              scheme == "ws" || scheme == "wss" else { return "Relay" }
        let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(address)" + (url.port.map { ":\($0)" } ?? "")
    }

    static func describe(_ error: any Error) -> String {
        if let diagnostic = error as? Self { return diagnostic.summary }
        if let channel = error as? RelaySecureChannel.ChannelError {
            switch channel {
            case .invalidHandshake: return "Noise handshake rejected"
            case .invalidRecord: return "Invalid encrypted record"
            case .closed: return "Relay channel closed"
            case .invalidState, .receiveInProgress: return "Unexpected relay channel state"
            }
        }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else {
            return "Connection error \(nsError.code)"
        }
        let detail: String
        switch URLError.Code(rawValue: nsError.code) {
        case .timedOut: detail = "Connection timed out"
        case .cannotFindHost, .dnsLookupFailed: detail = "DNS lookup failed"
        case .cannotConnectToHost: detail = "Could not connect to host"
        case .networkConnectionLost: detail = "Network connection was lost"
        case .notConnectedToInternet: detail = "No internet connection"
        case .secureConnectionFailed: detail = "TLS handshake failed"
        case .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid: detail = "TLS certificate rejected"
        case .dataNotAllowed: detail = "Network data access denied"
        case .cancelled: detail = "Request cancelled"
        default: detail = "Network request failed"
        }
        return "URLError \(nsError.code): \(detail)"
    }
}
