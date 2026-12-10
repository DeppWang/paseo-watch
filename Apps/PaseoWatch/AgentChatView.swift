import PaseoWatchCore
import SwiftUI

struct AgentChatView: View {
    let store: PaseoWatchStore
    let agentID: String
    let title: String

    @State private var draft = ""
    @State private var isSending = false
    private let phrases = ["继续", "总结当前进展", "跑下测试"]

    var body: some View {
        ScrollViewReader { scroll in
            List {
                ForEach(store.messages) { message in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(label(for: message.role))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(message.text)
                            .font(.footnote)
                    }
                }

                if store.messages.isEmpty {
                    Text("No recent messages.").foregroundStyle(.secondary)
                }

                Color.clear.frame(height: 1).id("latest")
                    .accessibilityHidden(true)

                Section {
                    TextField("Message", text: $draft)
                        .onSubmit { send(draft, clearDraft: true) }
                    Button("Send", systemImage: "arrow.up.circle.fill") { send(draft, clearDraft: true) }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    ForEach(phrases, id: \.self) { phrase in
                        Button(phrase) { send(phrase) }
                    }
                }
                .disabled(!store.isConnected || isSending)

                if store.agents.first(where: { $0.id == agentID })?.isRunning == true {
                    Button(role: .destructive) {
                        Task { await store.stopAgent(agentId: agentID) }
                    } label: {
                        Label("停止", systemImage: "stop.fill")
                    }
                    .tint(.red)
                    .disabled(!store.isConnected)
                }
            }
            .onChange(of: store.messages) { _, messages in
                if !messages.isEmpty { scroll.scrollTo("latest", anchor: .bottom) }
            }
        }
        .navigationTitle(title)
        .task { store.openTimeline(agentId: agentID) }
        .onDisappear { store.closeTimeline(agentId: agentID) }
    }

    private func label(for role: TimelinePreview.Role) -> String {
        switch role {
        case .user: "You"
        case .assistant: "Assistant"
        case .tool: "Tool"
        case .error: "Error"
        }
    }

    private func send(_ text: String, clearDraft: Bool = false) {
        guard !isSending, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isSending = true
        Task {
            defer { isSending = false }
            if await store.sendMessage(agentId: agentID, text: text), clearDraft, draft == text { draft = "" }
        }
    }
}
