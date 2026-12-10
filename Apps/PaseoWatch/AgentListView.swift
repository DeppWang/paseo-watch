import PaseoWatchCore
import SwiftUI

struct AgentListView: View {
    let store: PaseoWatchStore
    let showPermission: () -> Void

    var body: some View {
        List {
            switch store.state {
            case .unconfigured:
                Text("Paste a pairing link in Paseo on your iPhone.")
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
        .navigationTitle("Agents")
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
