import PaseoWatchCore
import SwiftUI

struct AgentListView: View {
    let store: PaseoWatchStore
    let showPermission: () -> Void
    let showNewAgent: () -> Void
    @Binding var chatDestination: HostResourceID?

    var body: some View {
        List {
            HStack(spacing: 5) {
                Circle().fill(connectionColor).frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text("HTTPS · " + connectionLabel)
                    .lineLimit(1)
                Spacer(minLength: 2)
                Button {
                    Task { await store.refreshAgents() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .accessibilityLabel("Refresh connection")
                }
                .buttonStyle(.borderless)
            }
            .font(.caption2)

            if !store.permissions.isEmpty {
                Button(action: showPermission) {
                    Label("待审批 (\(store.permissions.count))", systemImage: "hand.raised.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 3)
                }
                .listRowBackground(Color.orange.opacity(0.19))
                .accessibilityHint("打开下一项审批")
            }

            switch store.state {
            case .unconfigured:
                Text("Set PASEO_WATCH_GATEWAY_URL and PASEO_WATCH_GATEWAY_TOKEN in your local Xcode scheme.")
                    .font(.caption2)
            case .failed(let message):
                Text(message).font(.footnote)
            case .connecting, .connected:
                EmptyView()
            }

            ForEach(store.agentGroups) { group in
                Section(header: Text(group.title)) {
                    ForEach(group.agents, id: \.hostID) { agent in
                        agentRow(agent)
                    }
                }
            }
        }
        .refreshable { await store.refreshAgents() }
        .navigationTitle("Agents")
        .toolbar {
            if store.isConnected {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: showNewAgent) {
                        Label("New Agent", systemImage: "plus")
                    }
                    .labelStyle(.iconOnly)
                }
            }
        }
        .navigationDestination(item: $chatDestination) { id in
            AgentChatView(store: store, agentID: id.resourceId, serverId: id.serverId,
                          title: store.agents.first { $0.hostID == id }?.title ?? "Agent")
        }
    }

    private func agentRow(_ agent: AgentSummary) -> some View {
        NavigationLink {
            AgentChatView(store: store, agentID: agent.id, serverId: agent.serverId, title: agent.title)
        } label: {
            HStack(spacing: 8) {
                Circle().fill(statusColor(agent)).frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(agent.title).lineLimit(2)
                    Text([agent.hostLabel ?? agent.workspace, agent.status.capitalized].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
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

    private var connectionLabel: String {
        switch store.state {
        case .connected: store.onlineHostCount > 1 ? "\(store.onlineHostCount) Hosts" : "Online"
        case .connecting: "Connecting"
        case .failed: "Offline"
        case .unconfigured: "Not configured"
        }
    }

    private var connectionColor: Color {
        switch store.state {
        case .connected: .green
        case .connecting: .yellow
        case .failed: .red
        case .unconfigured: .gray
        }
    }

    private func statusColor(_ agent: AgentSummary) -> Color {
        if store.permissions.contains(where: { $0.id.hostID == agent.hostID }) { return .orange }
        if agent.isRunning { return .blue }
        if agent.status == "error" { return .red }
        if store.isUnreadCompleted(agent.id, serverId: agent.serverId) { return .green }
        return .secondary.opacity(0.35)
    }
}
