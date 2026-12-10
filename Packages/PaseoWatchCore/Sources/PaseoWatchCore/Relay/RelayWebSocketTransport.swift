import Foundation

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

    public convenience init(url: URL, session: URLSession = .shared) {
        self.init(task: session.webSocketTask(with: url))
    }

    init(task: URLSessionWebSocketTask) {
        self.task = task
        task.maximumMessageSize = 8 * 1024 * 1024
    }

    deinit { task.cancel() }

    public func start() async {
        task.resume()
    }

    public func send(_ frame: RelayWebSocketFrame) async throws {
        switch frame {
        case .text(let string): try await task.send(.string(string))
        case .binary(let data): try await task.send(.data(data))
        }
    }

    public func receive() async throws -> RelayWebSocketFrame {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let message = try await task.receive()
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

    public func close(code: Int) async {
        guard let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: code) else {
            task.cancel()
            return
        }
        task.cancel(with: closeCode, reason: nil)
    }
}
