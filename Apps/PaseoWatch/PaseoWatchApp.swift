import PaseoWatchCore
import SwiftUI

@main
struct PaseoWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @State private var store = PaseoWatchStore()
    @State private var sheet: PresentedSheet?
    @State private var newAgentWorkspace: AgentWorkspaceGroup?
    @State private var deferredPermission = false
    @State private var createdAgentID: HostResourceID?
    @State private var chatDestination: HostResourceID?

    private enum PresentedSheet: String, Identifiable {
        case permission, newAgent
        var id: Self { self }
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                AgentListView(
                    store: store,
                    showPermission: { if !store.permissions.isEmpty { sheet = .permission } },
                    showNewAgent: { workspace in
                        newAgentWorkspace = workspace
                        sheet = .newAgent
                    },
                    chatDestination: $chatDestination
                )
            }
            .onChange(of: scenePhase == .active && !isLuminanceReduced, initial: true) { _, isActive in
                if isActive { store.becameActive() }
                else { store.becameInactive() }
            }
            .onChange(of: store.permissions.first?.id, initial: true) { _, id in
                if id == nil {
                    deferredPermission = false
                    if sheet == .permission { sheet = nil }
                } else if sheet == .newAgent {
                    deferredPermission = true
                } else if sheet == nil {
                    sheet = .permission
                }
            }
            .sheet(item: $sheet, onDismiss: sheetDidDismiss) { presented in
                switch presented {
                case .permission:
                    if let request = store.permissions.first {
                        PermissionSheetView(store: store, request: request)
                            .id(request.id)
                    }
                case .newAgent:
                    NavigationStack {
                        NewAgentView(store: store, workspace: newAgentWorkspace) { agentID in
                            createdAgentID = agentID
                            sheet = nil
                        }
                    }
                }
            }
            .alert("Paseo", isPresented: Binding(
                get: { store.actionError != nil },
                set: { if !$0 { store.actionError = nil } }
            )) {
                Button("OK") { store.actionError = nil }
            } message: {
                Text(store.actionError ?? "")
            }
        }
    }

    private func sheetDidDismiss() {
        if let id = createdAgentID {
            chatDestination = id
            createdAgentID = nil
        }
        if deferredPermission {
            deferredPermission = false
            if !store.permissions.isEmpty { sheet = .permission }
        }
    }
}
