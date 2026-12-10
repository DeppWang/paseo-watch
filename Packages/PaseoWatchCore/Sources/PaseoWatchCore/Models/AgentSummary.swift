public struct AgentSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let status: String
    public let workspace: String?

    public var isRunning: Bool { status == "running" }

    public init(id: String, title: String, status: String = "idle", workspace: String? = nil) {
        self.id = id
        self.title = title
        self.status = status
        self.workspace = workspace
    }
}
