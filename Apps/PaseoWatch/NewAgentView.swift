import PaseoWatchCore
import SwiftUI

struct NewAgentView: View {
    let store: PaseoWatchStore
    let workspace: AgentWorkspaceGroup?
    let didCreate: (HostResourceID) -> Void

    @State private var workspaceID: HostResourceID?
    private let defaultProvider: String
    @State private var provider: String
    @State private var prompt = ""
    @State private var loadAttempt = 0
    @State private var submission: Submission?

    private struct Submission: Equatable {
        let id = UUID()
        let workspaceID: HostResourceID
        let provider: String
        let prompt: String
    }

    init(store: PaseoWatchStore, workspace: AgentWorkspaceGroup? = nil, didCreate: @escaping (HostResourceID) -> Void) {
        self.store = store
        self.workspace = workspace
        if let workspace, let id = workspace.workspaceId {
            _workspaceID = State(initialValue: .init(serverId: workspace.serverId, resourceId: id))
        }
        self.didCreate = didCreate
        let preferred = store.preferredProvider
        defaultProvider = preferred
        _provider = State(initialValue: preferred)
    }

    private var providerOptions: [String] {
        let common = ["codex", "claude", "antigravity", "opencode", "copilot", "pi"]
        return [defaultProvider] + common.filter { $0 != defaultProvider }
    }

    private var availableWorkspaces: [WorkspaceSummary] {
        guard let workspace else { return store.workspaces }
        return store.workspaces.filter { item in
            guard item.serverId == workspace.serverId else { return false }
            if let id = workspace.workspaceId { return item.id == id }
            return item.cwd == workspace.cwd
        }
    }

    private var canSend: Bool {
        store.isConnected && !store.isLoadingWorkspaces && !store.isCreatingAgent &&
            availableWorkspaces.contains { $0.hostID == workspaceID } && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        List {
            Section("Workspace") {
                if store.isLoadingWorkspaces {
                    ProgressView("Loading workspaces…")
                } else {
                    if let error = store.workspaceError {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    } else if availableWorkspaces.isEmpty {
                        Text("No workspaces found.").font(.footnote)
                    }
                    if store.workspaceError != nil || availableWorkspaces.isEmpty {
                        Button("Retry", systemImage: "arrow.clockwise") { loadAttempt += 1 }
                            .disabled(!store.isConnected || store.isCreatingAgent)
                    }
                }
                if !availableWorkspaces.isEmpty {
                    Picker("Workspace", selection: $workspaceID) {
                        ForEach(availableWorkspaces, id: \.hostID) { workspace in
                            Text([workspace.project, workspace.project == workspace.name ? nil : workspace.name,
                                  compactHostLabel(workspace.hostLabel, branch: workspace.branch)].compactMap { $0 }.joined(separator: " · "))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .tag(Optional(workspace.hostID))
                        }
                    }
                    .disabled(store.isCreatingAgent)
                }
            }

            Picker("Provider", selection: $provider) {
                ForEach(providerOptions, id: \.self) { option in
                    Text(option).tag(option)
                }
            }
            .disabled(store.isCreatingAgent)

            Section("First message") {
                TextField("Ask a question", text: $prompt)
                    .disabled(store.isCreatingAgent)
                    .onSubmit(submit)
                if submission != nil, let error = store.agentCreationError, !store.isCreatingAgent {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                if store.isCreatingAgent {
                    ProgressView("Creating agent…")
                } else {
                    Button("Create and send", systemImage: "arrow.up.circle.fill", action: submit)
                        .disabled(!canSend)
                }
            }
        }
        .navigationTitle("New Agent")
        .task(id: loadAttempt) { await store.loadWorkspaces(for: workspace) }
        .onChange(of: availableWorkspaces, initial: true) { _, workspaces in
            if !workspaces.contains(where: { $0.hostID == workspaceID }) {
                workspaceID = workspaces.first?.hostID
            }
        }
        .task(id: submission) {
            guard let submission else { return }
            if let id = await store.createAgent(
                workspaceId: submission.workspaceID.resourceId, serverId: submission.workspaceID.serverId, provider: submission.provider, prompt: submission.prompt
            ), !Task.isCancelled {
                didCreate(.init(serverId: submission.workspaceID.serverId, resourceId: id))
            }
        }
    }

    private func submit() {
        guard canSend, let workspaceID else { return }
        submission = Submission(workspaceID: workspaceID, provider: provider, prompt: prompt)
    }
}
