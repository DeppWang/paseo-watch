import SwiftUI

@main
struct PaseoWatchCompanionApp: App {
    @StateObject private var sync = PairingSync()

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                PairingView(sync: sync)
            }
        }
    }
}
