import Foundation

public func compactHostLabel(_ label: String?, branch: String? = nil) -> String? {
    let host: String? = switch label?.lowercased() {
    case "macbook air": "Air"
    case "mac mini": "mini"
    default: label
    }
    let parts = [host, branch?.trimmingCharacters(in: .whitespacesAndNewlines)].compactMap { $0 }.filter { !$0.isEmpty }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
}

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

public enum AgentAttention: Int, Comparable, Sendable {
    case idle, error, unreadCompleted, running, permission

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct WorkspaceProjectGroup: Identifiable, Sendable {
    public let title: String
    public let workspaces: [AgentWorkspaceGroup]
    public var id: String { title }
}

public struct AgentWorkspaceGroup: Identifiable, Sendable {
    public let id: String
    public let serverId: String?
    public let hostLabel: String?
    public let workspaceId: String?
    public let cwd: String?
    public let branch: String?
    public let workspaceStatus: String?
    public let pinnedAt: Date?
    public var isPinned: Bool { pinnedAt != nil }
    public let title: String
    public let projectName: String?
    public let workspaceTitle: String
    public var subtitle: String {
        [compactHostLabel(hostLabel), projectName, branch]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
    public let agents: [AgentSummary]

    init(id: String, agents: [AgentSummary]) {
        let first = agents[0]
        self.id = id
        serverId = first.serverId
        hostLabel = agents.compactMap(\.hostLabel).first
        workspaceId = first.workspaceId
        cwd = agents.compactMap(\.cwd).first
        workspaceStatus = agents.compactMap(\.workspaceStatus).first
        pinnedAt = agents.compactMap(\.pinnedAt).max()
        branch = agents.compactMap(\.branch).first { !$0.isEmpty }
        let project = agents.compactMap { agent in
            agent.projectName?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }.first { !$0.isEmpty }
        let workspace = agents.compactMap { $0.workspace?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        projectName = project
        workspaceTitle = workspace ?? project ?? cwd?.split(separator: "/").last.map(String.init) ?? "其他"
        if let project, !project.isEmpty {
            title = if let workspace, !workspace.isEmpty, workspace != project {
                "\(project) · \(workspace)"
            } else { project }
        } else if let workspace, !workspace.isEmpty {
            title = workspace
        } else {
            title = cwd?.split(separator: "/").last.map(String.init) ?? "其他"
        }
        self.agents = agents
    }
}

public struct AgentSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let serverId: String?
    public let hostLabel: String?
    public let projectName: String?
    public var hostID: HostResourceID { .init(serverId: serverId, resourceId: id) }
    public let requiresAttention: Bool
    public let attentionReason: String?
    public let title: String
    public let status: String
    public let workspace: String?
    public let workspaceId: String?
    public let cwd: String?
    public let branch: String?
    public let workspaceStatus: String?
    public let pinnedAt: Date?
    public var isPinned: Bool { pinnedAt != nil }
    public let provider: String?
    public let activityAt: Date?
    public let updatedAt: Date?

    public var isRunning: Bool { status == "running" }

    public init(
        id: String, title: String, status: String = "idle", workspace: String? = nil,
        provider: String? = nil, activityAt: Date? = nil, updatedAt: Date? = nil,
        serverId: String? = nil, hostLabel: String? = nil, projectName: String? = nil,
        workspaceId: String? = nil, cwd: String? = nil, branch: String? = nil,
        pinnedAt: Date? = nil, workspaceStatus: String? = nil, requiresAttention: Bool = false, attentionReason: String? = nil
    ) {
        self.id = id
        self.workspaceStatus = workspaceStatus
        self.pinnedAt = pinnedAt
        self.requiresAttention = requiresAttention
        self.attentionReason = attentionReason
        self.serverId = serverId
        self.hostLabel = hostLabel
        self.projectName = projectName
        self.title = title
        self.status = status
        self.workspace = workspace
        self.workspaceId = workspaceId
        self.cwd = cwd
        let trimmedBranch = branch?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.branch = trimmedBranch?.isEmpty == false ? trimmedBranch : nil
        self.provider = provider
        self.activityAt = activityAt
        self.updatedAt = updatedAt
    }
}
