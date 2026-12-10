import Foundation

struct WatchTimeline {
    typealias Object = PaseoWireMessages.Object

    private struct Row {
        let preview: TimelinePreview
        let assistantText: String?
        let messageID: String?
        let toolID: String?
        let end: Int64?

        init(id: String, role: TimelinePreview.Role, text: String, messageID: String?, toolID: String?, end: Int64?) {
            let bounded = WatchTimeline.bounded(text)
            preview = TimelinePreview(id: id, role: role, text: WatchTimeline.summary(bounded))
            assistantText = role == .assistant ? bounded : nil
            self.messageID = messageID
            self.toolID = toolID
            self.end = end
        }
    }

    private struct Entry {
        let item: Object
        let seq: Int64?
        let id: String
    }

    private var rows: [Row] = []
    private var pendingPage: [Entry]? = []
    private var epoch: String?
    private var latestSeq: Int64?
    private var toolSinceLastRow = false

    var messages: [TimelinePreview] { rows.map(\.preview) }

    mutating func applyPage(_ payload: Object) {
        let newEpoch = payload["epoch"]?.string
        let live = epoch == nil || newEpoch == nil || epoch == newEpoch ? pendingPage ?? [] : []
        epoch = newEpoch ?? epoch
        pendingPage = nil
        let entries = (payload["entries"]?.array ?? []).compactMap(\.object)
        latestSeq = payload["window"]?.object?["maxSeq"]?.integer ?? entries.compactMap { $0["seqEnd"]?.integer }.max()
        rows = []
        toolSinceLastRow = false
        for (index, entry) in entries.enumerated() {
            guard let item = entry["item"]?.object else { continue }
            let seq = entry["seqEnd"]?.integer
            let id = seq.map { "history-\($0)" } ?? "page-\(index)"
            append(Entry(item: item, seq: seq, id: id), live: false)
        }
        for entry in live where isNew(entry.seq) { applyLive(entry) }
    }

    mutating func applyStream(_ payload: Object) {
        guard let event = payload["event"]?.object, event["type"]?.string == "timeline",
              let item = event["item"]?.object else { return }
        if let newEpoch = payload["epoch"]?.string, epoch != newEpoch {
            if epoch != nil {
                rows.removeAll()
                pendingPage?.removeAll()
                latestSeq = nil
                toolSinceLastRow = false
            }
            epoch = newEpoch
        }
        let seq = payload["seq"]?.integer
        guard isNew(seq) else { return }
        // Keep only the fields used by the watch while waiting for the page.
        var previewItem: Object = [:]
        for key in ["type", "messageId", "callId", "status", "name", "text", "message"] {
            if let text = item[key]?.string { previewItem[key] = .string(Self.bounded(text)) }
        }
        let entry = Entry(item: previewItem, seq: seq, id: seq.map { "live-\($0)" } ?? UUID().uuidString)
        pendingPage?.append(entry)
        if let count = pendingPage?.count, count > 100 { pendingPage?.removeFirst(count - 100) }
        applyLive(entry)
    }

    private mutating func applyLive(_ entry: Entry) {
        if let seq = entry.seq { latestSeq = seq }
        append(entry, live: true)
    }

    private func isNew(_ seq: Int64?) -> Bool {
        guard let seq, let latestSeq else { return true }
        return seq > latestSeq
    }

    private mutating func append(_ entry: Entry, live: Bool) {
        let role: TimelinePreview.Role
        let text: String?
        let item = entry.item
        let messageID = item["messageId"]?.string
        var toolID: String?
        switch item["type"]?.string {
        case "user_message":
            role = .user
            text = item["text"]?.string
        case "assistant_message":
            role = .assistant
            text = item["text"]?.string
        case "error":
            role = .error
            text = Self.singleLine(item["message"]?.string ?? "Agent error")
        case "tool_call":
            toolSinceLastRow = true
            toolID = item["callId"]?.string
            if live, let toolID { rows.removeAll { $0.toolID == toolID } }
            guard item["status"]?.string == "running" else { return }
            role = .tool
            text = "Running " + Self.singleLine(item["name"]?.string ?? "tool")
        default: return
        }
        guard let text, !text.isEmpty else { return }

        // A projected row is already complete. Only live assistant fragments can join.
        if live, role == .assistant, !toolSinceLastRow, let previous = rows.last,
           let priorText = previous.assistantText, canJoin(previous, messageID: messageID, seq: entry.seq) {
            rows[rows.count - 1] = Row(
                id: previous.preview.id, role: role, text: priorText + text,
                messageID: messageID ?? previous.messageID, toolID: nil, end: entry.seq
            )
        } else {
            rows.append(Row(id: entry.id, role: role, text: text, messageID: messageID, toolID: toolID, end: entry.seq))
        }
        toolSinceLastRow = role == .tool
        if rows.count > 60 { rows.removeFirst(rows.count - 60) }
    }

    private func canJoin(_ previous: Row, messageID: String?, seq: Int64?) -> Bool {
        if let messageID, messageID == previous.messageID { return true }
        guard let end = previous.end, let seq, seq > 0 else { return false }
        return end == seq - 1
    }

    private static func singleLine(_ source: String) -> String {
        source.prefix(300).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func bounded(_ source: String) -> String {
        let prefix = source.prefix(4_000)
        return prefix.endIndex == source.endIndex ? String(prefix) : String(prefix) + "…"
    }

    static func summary(_ source: String, limit: Int = 700) -> String {
        let withoutCode = bounded(source).replacingOccurrences(
            of: "(?s)```[^\\n]*\\n.*?(?:```|$)", with: "[Code block]", options: .regularExpression
        )
        let text = withoutCode.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }
}

extension PaseoWireMessages.Value {
    var array: [Self]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var integer: Int64? {
        if case .integer(let value) = self { return value }
        return nil
    }
}
