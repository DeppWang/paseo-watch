public struct PermissionRequest: Identifiable, Equatable, Sendable {
    public struct ID: Hashable, Sendable {
        public let agentID: String
        public let serverId: String?
        public var hostID: HostResourceID { .init(serverId: serverId, resourceId: agentID) }
        public let requestID: String

        public init(agentID: String, requestID: String, serverId: String? = nil) {
            self.agentID = agentID
            self.serverId = serverId
            self.requestID = requestID
        }
    }

    public let id: ID
    public var serverId: String? { id.serverId }
    public let hostLabel: String?
    public let tool: String
    public let title: String
    public let prompt: String?

    public init(id: ID, tool: String, title: String, prompt: String?, hostLabel: String? = nil) {
        self.id = id
        self.hostLabel = hostLabel
        self.tool = tool
        self.title = title
        self.prompt = prompt
    }
}
