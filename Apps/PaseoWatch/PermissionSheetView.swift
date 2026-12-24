import PaseoWatchCore
import SwiftUI

struct PermissionSheetView: View {
    let store: PaseoWatchStore
    let request: PermissionRequest
    @State private var submitting = false

    var body: some View {
        List {
            VStack(alignment: .leading, spacing: 5) {
                if let host = compactHostLabel(request.hostLabel) {
                    Text(host).font(.caption2).foregroundStyle(.secondary)
                }
                Text(request.title).font(.headline)
                if request.tool != request.title {
                    Text(request.tool).font(.caption).foregroundStyle(.secondary)
                }
                if let description = request.prompt {
                    Text(description).font(.footnote)
                }
            }
            Button("Allow") { submit(.allow) }
                .disabled(submitting || !store.isConnected)
            Button("Deny", role: .destructive) { submit(.deny) }
                .disabled(submitting || !store.isConnected)
        }
    }

    private func submit(_ behavior: PaseoWireMessages.PermissionBehavior) {
        submitting = true
        Task {
            defer { submitting = false }
            await store.respondPermission(agentId: request.id.agentID, requestId: request.id.requestID, serverId: request.serverId, behavior: behavior)
        }
    }
}
