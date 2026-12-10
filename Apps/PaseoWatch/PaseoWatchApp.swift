import PaseoWatchCore
import SwiftUI

@main
struct PaseoWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var sync = PairingSync()
    @State private var store = PaseoWatchStore()
    @State private var showPermission = false

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                AgentListView(store: store) { showPermission = true }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { store.becameActive() }
            }
            .onChange(of: sync.incomingPairing, initial: true) { _, link in
                #if os(watchOS)
                if let link { sync.finishPairing(link, saved: store.pair(with: link.text)) }
                #endif
            }
            .onChange(of: store.permissions.first?.id) { _, id in
                showPermission = id != nil
            }
            .sheet(isPresented: $showPermission) {
                if let request = store.permissions.first {
                    PermissionSheetView(store: store, request: request)
                        .id(request.id)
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
}
