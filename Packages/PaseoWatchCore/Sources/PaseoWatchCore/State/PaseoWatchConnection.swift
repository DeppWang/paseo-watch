public protocol PaseoWatchConnection: Sendable {
    func connect() async throws
    func receive() async throws -> PaseoWireMessages.Incoming
    func send(_ request: PaseoWireMessages.Request) async throws
    func ping() async throws
    func close() async
}

extension PaseoSessionClient: PaseoWatchConnection {}

public protocol PaseoWatchConnectionFactory: Sendable {
    func makeConnection(to uri: RelayConnectionURI, clientID: String) -> any PaseoWatchConnection
}

public struct RelayWatchConnectionFactory: PaseoWatchConnectionFactory {
    public init() {}

    public func makeConnection(to uri: RelayConnectionURI, clientID: String) -> any PaseoWatchConnection {
        PaseoSessionClient(uri: uri, clientID: clientID)
    }
}
