public struct PermissionRequest: Identifiable, Equatable, Sendable {
    public struct ID: Hashable, Sendable {
        public let agentID: String
        public let requestID: String

        public init(agentID: String, requestID: String) {
            self.agentID = agentID
            self.requestID = requestID
        }
    }

    public let id: ID
    public let tool: String
    public let title: String
    public let prompt: String?

    public init(id: ID, tool: String, title: String, prompt: String?) {
        self.id = id
        self.tool = tool
        self.title = title
        self.prompt = prompt
    }
}
