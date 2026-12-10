public struct TimelinePreview: Identifiable, Equatable, Sendable {
    public enum Role: String, Sendable {
        case user, assistant, tool, error
    }

    public let id: String
    public let role: Role
    public let text: String

    init(id: String, role: Role, text: String) {
        self.id = id
        self.role = role
        self.text = text
    }
}
