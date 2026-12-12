public struct TimelinePreview: Identifiable, Equatable, Sendable {
    public enum Role: String, Sendable {
        case user, assistant, tool, error
    }

    public let id: String
    public let role: Role
    public let text: String
    let sequence: Int64?

    init(id: String, role: Role, text: String, sequence: Int64? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.sequence = sequence
    }
}
