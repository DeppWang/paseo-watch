import Foundation

enum WatchTimeline {
    static func project(_ payload: PaseoWireMessages.Object) -> [TimelinePreview] {
        let entries = payload["entries"]?.array ?? []
        return Array(entries.enumerated().compactMap { index, entry -> TimelinePreview? in
            guard let entry = entry.object, let item = entry["item"]?.object else { return nil }
            let role: TimelinePreview.Role
            let text: String?
            switch item["type"]?.string {
            case "user_message": role = .user; text = item["text"]?.string
            case "assistant_message": role = .assistant; text = item["text"]?.string
            case "error": role = .error; text = summary(item["message"]?.string ?? "Agent error")
            case "tool_call" where item["status"]?.string == "running":
                role = .tool; text = "Running " + summary(item["name"]?.string ?? "tool")
            default: return nil
            }
            guard let text, !text.isEmpty else { return nil }
            let sequence = entry["seqEnd"]?.integer
            let id = sequence.map { "history-\($0)" } ?? "page-\(index)"
            let prefix = String(text.prefix(12_000))
            return TimelinePreview(id: id, role: role, text: prefix == text ? text : prefix + "\n…", sequence: sequence)
        })
    }

    static func summary(_ source: String, limit: Int = 700) -> String {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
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
