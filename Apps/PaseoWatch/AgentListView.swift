import PaseoWatchCore
import SwiftUI

struct AgentListView: View {
    let store: PaseoWatchStore
    let showPermission: () -> Void
    let showNewAgent: (AgentWorkspaceGroup?) -> Void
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

            let attention = store.attentionAgents
            if !attention.isEmpty {
                Section("需关注") {
                    ForEach(attention, id: \.hostID) { agent in
                        WatchAgentRow(store: store, agent: agent,
                                      subtitle: [agent.projectName, compactHostLabel(agent.hostLabel, branch: agent.branch)].compactMap { $0 }.joined(separator: " · "))
                    }
                }
            }

            ForEach(store.workspaceProjectGroups) { project in
                Section(header: Text(project.title)) {
                    ForEach(project.workspaces) { group in
                        workspaceRow(group)
                    }
                }
            }
        }
        .refreshable { await store.refreshAgents() }
        .navigationTitle("Agents")
        .toolbar {
            if store.isConnected {
                ToolbarItem(placement: .primaryAction) {
                    Button { showNewAgent(nil) } label: {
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

    private func workspaceRow(_ group: AgentWorkspaceGroup) -> some View {
        NavigationLink {
            WorkspaceAgentsView(store: store, groupID: group.id, title: group.title,
                                showNewAgent: showNewAgent)
        } label: {
            HStack(spacing: 7) {
                AgentStatusDot(attention: store.highestAttention(in: group))
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.workspaceTitle).lineLimit(1)
                    if let host = compactHostLabel(group.hostLabel, branch: group.branch) {
                        Text(host).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                }
                Spacer(minLength: 2)
                Text(group.agents.count, format: .number)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("\(group.agents.count) Agents")
            }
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

}
