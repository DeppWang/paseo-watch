import PaseoWatchCore
import SwiftUI

struct AgentListView: View {
    let store: PaseoWatchStore
    let showPermission: () -> Void

    @State private var showNewAgent = false
    @State private var createdAgentID: String?
    @State private var chatDestination: String?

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

            switch store.state {
            case .unconfigured:
                Text("Set PASEO_WATCH_GATEWAY_URL and PASEO_WATCH_GATEWAY_TOKEN in your local Xcode scheme.")
                    .font(.caption2)
            case .failed(let message):
                Text(message).font(.footnote)
            case .connecting, .connected:
                EmptyView()
            }

            if let request = store.permissions.first {
                Button(action: showPermission) {
                    Label(request.title, systemImage: "hand.raised.fill")
                        .foregroundStyle(.orange)
                }
                .accessibilityHint("Review the next permission request.")
            }

            ForEach(store.agents) { agent in
                NavigationLink {
                    AgentChatView(store: store, agentID: agent.id, title: agent.title)
                } label: {
                    HStack(spacing: 8) {
                        Circle().fill(statusColor(agent.status)).frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.title).lineLimit(2)
                            Text([agent.workspace, agent.status.capitalized].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        Task { await store.archiveAgent(agentId: agent.id) }
                    } label: {
                        Label("Archive", systemImage: "trash")
                    }
                    .disabled(!store.isConnected)
                }
            }
        }
        .refreshable { await store.refreshAgents() }
        .navigationTitle("Agents")
        .toolbar {
            if store.isConnected {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showNewAgent = true
                    } label: {
                        Label("New Agent", systemImage: "plus")
                    }
                    .labelStyle(.iconOnly)
                }
            }
        }
        .sheet(isPresented: $showNewAgent, onDismiss: openCreatedAgent) {
            NavigationStack {
                NewAgentView(store: store) { agentID in
                    createdAgentID = agentID
                    showNewAgent = false
                }
            }
        }
        .navigationDestination(item: $chatDestination) { id in
            AgentChatView(store: store, agentID: id, title: store.agents.first { $0.id == id }?.title ?? "Agent")
        }
    }

    private func openCreatedAgent() {
        chatDestination = createdAgentID
        createdAgentID = nil
    }

    private var connectionLabel: String {
        switch store.state {
        case .connected: "Online"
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

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "running": .green
        case "initializing": .yellow
        case "error": .red
        default: .gray
        }
    }
}
