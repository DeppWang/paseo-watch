import PaseoWatchCore
import SwiftUI

struct AgentChatView: View {
    let store: PaseoWatchStore
    let agentID: String
    let serverId: String?
    let title: String

    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @State private var draft = ""
    @State private var isSending = false

    private var isRunning: Bool {
        store.agents.first(where: { $0.hostID == .init(serverId: serverId, resourceId: agentID) })?.isRunning == true
    }

    private var chatMessages: [TimelinePreview] {
        store.messages.filter { $0.role != .tool }
    }

    private var replyStatus: String? {
        if isSending { return "发送中…" }
        guard isRunning else { return nil }
        if let tool = store.messages.last(where: { $0.role == .tool }) {
            let prefix = "Running "
            let name = tool.text.hasPrefix(prefix) ? String(tool.text.dropFirst(prefix.count)) : tool.text
            return "正在执行 " + name + "…"
        }
        return "正在回答…"
    }

    var body: some View {
        ScrollViewReader { scroll in
            List {
                if store.hasOlderMessages {
                    Button {
                        Task { await store.loadOlderMessages(agentId: agentID, serverId: serverId) }
                    } label: {
                        if store.isLoadingOlderMessages {
                            Text("加载中…").font(.caption2)
                        } else {
                            Label("加载更早消息", systemImage: "arrow.up")
                                .font(.caption2)
                        }
                    }
                    .disabled(store.isLoadingOlderMessages)
                }
                ForEach(chatMessages) { message in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(label(for: message.role))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if message.role == .assistant || message.role == .user {
                            MarkdownMessage(text: message.text)
                        } else {
                            Text(verbatim: message.text).font(.footnote)
                        }
                    }
                }

                if let replyStatus {
                    HStack(alignment: .center, spacing: 6) {
                        if !isLuminanceReduced {
                            ProgressView()
                                .controlSize(.mini)
                                .accessibilityHidden(true)
                        }
                        Text(verbatim: replyStatus)
                            .font(.footnote.weight(.semibold))
                    }
                    .padding(8)
                    .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor.opacity(0.65))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                } else if chatMessages.isEmpty {
                    Text("No recent messages.").foregroundStyle(.secondary)
                }

                Color.clear.frame(height: 1).id("latest")
                    .accessibilityHidden(true)

                Section {
                    TextField("输入或听写…", text: $draft)
                        .onSubmit { send(draft, clearDraft: true) }
                    Button("继续") { send("继续") }
                    Button("commit") { send("commit") }
                }
                .disabled(!store.isConnected || isSending)

                if isRunning {
                    Button(role: .destructive) {
                        Task { await store.stopAgent(agentId: agentID, serverId: serverId) }
                    } label: {
                        Label("停止", systemImage: "stop.fill")
                    }
                    .tint(.red)
                    .disabled(!store.isConnected)
                }
            }
            .onChange(of: isSending) { _, sending in
                if sending { scroll.scrollTo("latest", anchor: .bottom) }
            }
            .onChange(of: chatMessages) { previous, messages in
                if let first = previous.first, first.id != messages.first?.id,
                   previous.last?.id == messages.last?.id {
                    scroll.scrollTo(first.id, anchor: .top)
                } else if !messages.isEmpty {
                    scroll.scrollTo("latest", anchor: .bottom)
                }
            }
        }
        .navigationTitle(title)
        .toolbar {
            if isRunning {
                ToolbarItem(placement: .primaryAction) {
                    Circle()
                        .fill(.green)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("正在回答")
                }
            }
        }
        .task { store.openTimeline(agentId: agentID, serverId: serverId) }
        .onDisappear { store.closeTimeline(agentId: agentID, serverId: serverId) }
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
            if await store.sendMessage(agentId: agentID, serverId: serverId, text: text), clearDraft, draft == text { draft = "" }
        }
    }
}

private struct MarkdownMessage: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(WatchMarkdown.blocks(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .paragraph(let line):
                    inline(line)
                case .heading(let line, let level):
                    inline(line).font(level <= 2 ? .headline : .footnote).bold()
                case .listItem(let line, let marker):
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(verbatim: marker).foregroundStyle(.secondary)
                        inline(line)
                    }
                case .code(let line):
                    Text(verbatim: line)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                        .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
        .font(.footnote)
        .environment(\.openURL, OpenURLAction { url in
            ["https", "http"].contains(url.scheme?.lowercased() ?? "") ? .systemAction : .discarded
        })
    }

    private func inline(_ line: String) -> Text {
        if let rendered = WatchMarkdown.inline(line) { return Text(rendered) }
        return Text(verbatim: line)
    }
}
