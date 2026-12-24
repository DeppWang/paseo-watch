import PaseoWatchCore
import SwiftUI

struct WorkspaceAgentsView: View {
    let store: PaseoWatchStore
    let groupID: String
    let title: String
    let showNewAgent: (AgentWorkspaceGroup?) -> Void

    var body: some View {
        let group = store.workspaceGroup(id: groupID)
        List {
            if let group {
                ForEach(group.agents, id: \.hostID) { agent in
                    WatchAgentRow(store: store, agent: agent,
                                  subtitle: compactHostLabel(agent.hostLabel ?? group.hostLabel,
                                                             branch: agent.branch ?? group.branch)
                                    ?? agent.status.capitalized)
                }
            } else {
                Text("此工作区暂无 Agent").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(group?.title ?? title)
        .refreshable { await store.refreshAgents() }
        .toolbar {
            if let group, store.isConnected, group.workspaceId != nil || group.cwd != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { showNewAgent(group) } label: {
                        Label("New Agent", systemImage: "plus")
                    }
                    .labelStyle(.iconOnly)
                }
            }
        }
    }
}

struct WatchAgentRow: View {
    let store: PaseoWatchStore
    let agent: AgentSummary
    let subtitle: String

    var body: some View {
        NavigationLink {
            AgentChatView(store: store, agentID: agent.id, serverId: agent.serverId, title: agent.title)
        } label: {
            HStack(spacing: 8) {
                AgentStatusDot(attention: store.attention(for: agent))
                VStack(alignment: .leading, spacing: 2) {
                    Text(agent.title).lineLimit(2)
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                Task { await store.archiveAgent(agentId: agent.id, serverId: agent.serverId) }
            } label: {
                Label("Archive", systemImage: "trash")
            }
            .disabled(!store.isConnected)
        }
    }
}

struct AgentStatusDot: View {
    let attention: AgentAttention

    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
    }

    private var color: Color {
        switch attention {
        case .permission: .orange
        case .running: .blue
        case .unreadCompleted: .green
        case .error: .red
        case .idle: .secondary.opacity(0.35)
        }
    }
}
