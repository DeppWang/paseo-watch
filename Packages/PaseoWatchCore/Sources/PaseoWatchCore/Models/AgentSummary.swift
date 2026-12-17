import Foundation

public struct HostResourceID: Hashable, Sendable {
    public let serverId: String?
    public let resourceId: String

    public init(serverId: String? = nil, resourceId: String) {
        self.serverId = serverId
        self.resourceId = resourceId
    }

    var storageKey: String {
        guard let serverId else { return resourceId }
        return "host:\(serverId.utf8.count):\(serverId):\(resourceId)"
    }
}

public struct AgentProjectGroup: Identifiable, Sendable {
    public let title: String
    public let agents: [AgentSummary]
    public var id: String { title }
}

public struct AgentSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let serverId: String?
    public let hostLabel: String?
    public let projectName: String?
    public var hostID: HostResourceID { .init(serverId: serverId, resourceId: id) }
    public let title: String
    public let status: String
    public let workspace: String?
    public let provider: String?
    public let activityAt: Date?
    public let updatedAt: Date?

    public var isRunning: Bool { status == "running" }

    public init(
        id: String, title: String, status: String = "idle", workspace: String? = nil,
        provider: String? = nil, activityAt: Date? = nil, updatedAt: Date? = nil,
        serverId: String? = nil, hostLabel: String? = nil, projectName: String? = nil
    ) {
        self.id = id
        self.serverId = serverId
        self.hostLabel = hostLabel
        self.projectName = projectName
        self.title = title
        self.status = status
        self.workspace = workspace
        self.provider = provider
        self.activityAt = activityAt
        self.updatedAt = updatedAt
    }
}
