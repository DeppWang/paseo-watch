import PaseoWatchCore
import SwiftUI

struct PairingView: View {
    @ObservedObject var sync: PairingSync
    @State private var link = ""
    @State private var saved: HostConfig?
    @State private var errorMessage: String?

    private let storage = HostConfigStore(environment: [:])
    private var candidate: HostConfig? { HostConfig(pairingLink: link) }

    var body: some View {
        Form {
            Section("Pairing link") {
                SecureField("Paste a pairing link", text: $link)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                if let candidate {
                    hostDetails(candidate)
                } else if !link.isEmpty {
                    Text("Enter a valid relay:// link or a link with #connect=.")
                        .foregroundStyle(.secondary)
                }
                Button("Save and sync to Apple Watch") { saveAndSync() }
                    .disabled(candidate == nil)
            }
            if let saved {
                Section("Saved host") {
                    hostDetails(saved)
                    Button("Sync saved host") { sync.send(saved) }
                        .disabled(!sync.isReady)
                }
            }
            Section("Sync status") {
                Text(sync.status)
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Pairing")
        .task {
            do { saved = try storage.load() }
            catch { errorMessage = "Could not load the saved host." }
        }
    }

    private func hostDetails(_ host: HostConfig) -> some View {
        Group {
            LabeledContent("Server ID", value: host.relay.serverID)
            LabeledContent("Endpoint", value: host.relay.endpoint)
        }
    }

    private func saveAndSync() {
        guard let candidate else { return }
        do {
            try storage.save(candidate)
            saved = candidate
            errorMessage = nil
            link = ""
            sync.send(candidate)
        } catch {
            errorMessage = "Could not save the host in Keychain."
        }
    }
}
