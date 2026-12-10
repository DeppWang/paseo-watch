public struct WorkspaceSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let project: String
    public let cwd: String
    public let branch: String?

    init?(_ entry: PaseoWireMessages.Object) {
        guard let id = entry["id"]?.string, !id.isEmpty,
              let name = entry["name"]?.string,
              let cwd = entry["workspaceDirectory"]?.string ?? entry["cwd"]?.string ?? entry["projectRootPath"]?.string,
              !cwd.isEmpty else { return nil }
        self.id = id
        self.name = name
        project = entry["projectDisplayName"]?.string ?? entry["project"]?.object?["projectName"]?.string ?? name
        self.cwd = cwd
        branch = entry["branch"]?.string
    }
}
