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
            if store.usesGateway {
                Label("HTTPS Gateway", systemImage: "lock.shield")
                    .font(.caption2)
            }
            switch store.state {
            case .unconfigured:
                Text("Set PASEO_WATCH_GATEWAY_URL and PASEO_WATCH_GATEWAY_TOKEN in your local Xcode scheme.")
                    .font(.caption2)
                #if targetEnvironment(simulator)
                Text("For direct testing, set PASEO_WATCH_RELAY_URI in the Xcode scheme.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                #endif
            case .connecting:
                ProgressView("Connecting…")
                Button("Reconnect") { store.reconnect() }
            case .connected:
                Label("Online", systemImage: "checkmark.circle")
                    .foregroundStyle(.green)
            case .failed(let message):
                Text(message).font(.footnote)
                Button("Reconnect", systemImage: "arrow.clockwise") { store.reconnect() }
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

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "running": .green
        case "initializing": .yellow
        case "error": .red
        default: .gray
        }
    }
}
