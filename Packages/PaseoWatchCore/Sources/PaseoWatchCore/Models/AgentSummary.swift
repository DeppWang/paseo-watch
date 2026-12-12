import Foundation

public struct AgentSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let status: String
    public let workspace: String?
    public let provider: String?
    public let activityAt: Date?
    public let updatedAt: Date?

    public var isRunning: Bool { status == "running" }

    public init(
        id: String, title: String, status: String = "idle", workspace: String? = nil,
        provider: String? = nil, activityAt: Date? = nil, updatedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.workspace = workspace
        self.provider = provider
        self.activityAt = activityAt
        self.updatedAt = updatedAt
    }
}
