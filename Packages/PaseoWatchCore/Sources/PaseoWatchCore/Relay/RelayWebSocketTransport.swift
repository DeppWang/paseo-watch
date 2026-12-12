import Foundation
import os

public enum RelayWebSocketFrame: Equatable, Sendable {
    case text(String)
    case binary(Data)
}

public protocol RelayWebSocketTransport: Sendable {
    func start() async
    func send(_ frame: RelayWebSocketFrame) async throws
    func receive() async throws -> RelayWebSocketFrame
    /// Closing must unblock pending sends and receives.
    func close(code: Int) async
}

public extension RelayWebSocketTransport {
    func start() async {}
}

public final class URLSessionRelayWebSocketTransport: RelayWebSocketTransport {
    private let task: URLSessionWebSocketTask
    private let ownedSession: URLSession?
    private let delegate: WebSocketEvents?

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        configuration.waitsForConnectivity = false
        return configuration
    }

    public convenience init(url: URL) {
        let delegate = WebSocketEvents(url: url)
        let session = URLSession(configuration: Self.configuration(), delegate: delegate, delegateQueue: nil)
        self.init(task: session.webSocketTask(with: url), ownedSession: session, delegate: delegate)
    }

    public convenience init(url: URL, session: URLSession) {
        self.init(task: session.webSocketTask(with: url))
    }

    convenience init(task: URLSessionWebSocketTask) {
        self.init(task: task, ownedSession: nil, delegate: nil)
    }

    private init(task: URLSessionWebSocketTask, ownedSession: URLSession?, delegate: WebSocketEvents?) {
        self.task = task
        self.ownedSession = ownedSession
        self.delegate = delegate
        task.maximumMessageSize = 8 * 1024 * 1024
    }

    deinit {
        task.cancel()
        ownedSession?.invalidateAndCancel()
    }

    public func start() async {
        task.resume()
    }

    public func send(_ frame: RelayWebSocketFrame) async throws {
        do {
            switch frame {
            case .text(let string): try await task.send(.string(string))
            case .binary(let data): try await task.send(.data(data))
            }
        } catch {
            throw failure(error, operation: "send")
        }
    }

    public func receive() async throws -> RelayWebSocketFrame {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let message: URLSessionWebSocketTask.Message
            do { message = try await task.receive() }
            catch { throw failure(error, operation: "receive") }
            try Task.checkCancellation()
            switch message {
            case .string(let string): return .text(string)
            case .data(let data): return .binary(data)
            @unknown default: throw RelaySecureChannel.ChannelError.invalidRecord
            }
        } onCancel: {
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    private func failure(_ error: any Error, operation: String) -> any Error {
        if Task.isCancelled { return CancellationError() }
        let events = delegate?.snapshot()
        let phase = events.map { $0.opened ? "WebSocket open" : "before WebSocket open" } ?? "WebSocket"
        let code = events?.closeCode ?? task.closeCode.rawValue
        let reasonBytes = events?.reasonBytes ?? task.closeReason?.count ?? 0
        var details = [phase, operation]
        if code != URLSessionWebSocketTask.CloseCode.invalid.rawValue {
            details.append(WebSocketEvents.closeSummary(code, reasonBytes: reasonBytes))
        }
        details.append(RelayConnectionDiagnostic.describe(error))
        return RelayConnectionDiagnostic(summary: details.joined(separator: " · "))
    }

    public func close(code: Int) async {
        guard let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: code) else {
            task.cancel()
            return
        }
        task.cancel(with: closeCode, reason: nil)
    }
}


private final class WebSocketEvents: NSObject, URLSessionWebSocketDelegate, Sendable {
    struct Snapshot: Sendable {
        var opened = false
        var closeCode: Int?
        var reasonBytes = 0
    }

    private let authority: String
    private let state = OSAllocatedUnfairLock(initialState: Snapshot())

    init(url: URL) {
        authority = RelayConnectionDiagnostic.authority(url)
    }

    func snapshot() -> Snapshot { state.withLock { $0 } }

    static func closeSummary(_ code: Int, reasonBytes: Int) -> String {
        // The peer controls the reason text. Only expose its size.
        reasonBytes > 0 ? "close \(code) (reason: \(reasonBytes) bytes)" : "close \(code)"
    }

    func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocolName: String?
    ) {
        state.withLock { $0.opened = true }
        let negotiated = protocolName == nil ? "none" : "present"
        RelayConnectionDiagnostic.logger.notice("WebSocket opened · \(self.authority, privacy: .public) · subprotocol \(negotiated, privacy: .public)")
    }

    func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
    ) {
        let reasonBytes = reason?.count ?? 0
        state.withLock {
            $0.closeCode = closeCode.rawValue
            $0.reasonBytes = reasonBytes
        }
        let details = Self.closeSummary(closeCode.rawValue, reasonBytes: reasonBytes)
        RelayConnectionDiagnostic.logger.notice("WebSocket closed · \(self.authority, privacy: .public) · \(details, privacy: .public)")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let error else { return }
        let details = RelayConnectionDiagnostic.describe(error)
        RelayConnectionDiagnostic.logger.notice("WebSocket task completed · \(self.authority, privacy: .public) · \(details, privacy: .public)")
    }
}
