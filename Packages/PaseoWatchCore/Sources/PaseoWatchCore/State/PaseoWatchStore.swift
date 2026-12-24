import Foundation
import Observation

@MainActor @Observable
public final class PaseoWatchStore {
    public enum ConnectionState: Equatable, Sendable {
        case unconfigured, connecting, connected(serverId: String), failed(message: String)
    }

    public private(set) var state: ConnectionState = .unconfigured
    public private(set) var messages: [TimelinePreview] = []
    public private(set) var hasOlderMessages = false
    public private(set) var isLoadingOlderMessages = false

    private struct CachedTimeline {
        var messages: [TimelinePreview]
        var hasOlder: Bool
        var cursor: TimelineCursor?
    }
    public private(set) var unreadCompletedAgentIDs: Set<HostResourceID> = []
    public private(set) var onlineHostCount = 0
    public private(set) var permissions: [PermissionRequest] = []
    public private(set) var workspaces: [WorkspaceSummary] = []
    public private(set) var isLoadingWorkspaces = false
    public private(set) var isCreatingAgent = false
    public private(set) var workspaceError: String?
    public private(set) var agentCreationError: String?
    public var actionError: String?

    private static let lastSeenKey = "PaseoWatch.agentLastSeenAt"
    @ObservationIgnored private let preferences: UserDefaults
    @ObservationIgnored private var lastSeenAt: [String: TimeInterval]
    private var entries: [AgentSummary] = []
    @ObservationIgnored private let storage: any GatewayConfigurationStorage
    @ObservationIgnored private let factory: @Sendable (GatewayConfig) -> any GatewayClient
    @ObservationIgnored private var gateway: (any GatewayClient)?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored private let idleSnapshotInterval: Duration
    @ObservationIgnored private let runningSnapshotInterval: Duration
    @ObservationIgnored private let timelineInterval: Duration
    @ObservationIgnored private var snapshotETag: String?
    @ObservationIgnored private var timelineETag: String?
    @ObservationIgnored private var isForeground = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var timelineTask: Task<Void, Never>?
    @ObservationIgnored private var timelineSelection = UUID()
    @ObservationIgnored private var olderRequest: UUID?
    @ObservationIgnored private var timelineCache: [HostResourceID: CachedTimeline] = [:]
    @ObservationIgnored private var timelineRecency: [HostResourceID] = []
    @ObservationIgnored private var activeAgentID: HostResourceID?
    @ObservationIgnored private var archivedDuringSnapshot: Set<HostResourceID> = []
    @ObservationIgnored private var archiving: Set<HostResourceID> = []

    public init(
        gatewayStorage: any GatewayConfigurationStorage = GatewayConfigStore(),
        gatewayFactory: @escaping @Sendable (GatewayConfig) -> any GatewayClient = { GatewayHTTPClient(config: $0) },
        idleSnapshotInterval: Duration = .seconds(15),
        runningSnapshotInterval: Duration = .seconds(8),
        timelineInterval: Duration = .seconds(4),
        preferences: UserDefaults = .standard
    ) {
        self.preferences = preferences
        lastSeenAt = preferences.dictionary(forKey: Self.lastSeenKey) as? [String: TimeInterval] ?? [:]
        storage = gatewayStorage
        factory = gatewayFactory
        self.idleSnapshotInterval = idleSnapshotInterval
        self.runningSnapshotInterval = runningSnapshotInterval
        self.timelineInterval = timelineInterval
    }

    public var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    public var agents: [AgentSummary] {
        let waiting = Set(permissions.map { $0.id.hostID })
        return entries.sorted { a, b in
            if waiting.contains(a.hostID) != waiting.contains(b.hostID) { return waiting.contains(a.hostID) }
            return (a.activityAt ?? .distantPast) > (b.activityAt ?? .distantPast)
        }
    }

    public var agentGroups: [AgentProjectGroup] {
        let waiting = Set(permissions.map { $0.id.hostID })
        let groups = Dictionary(grouping: agents) { agent -> String in
            let project = agent.projectName?.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
            return project.isEmpty ? "其他" : project
        }
        return groups.map { AgentProjectGroup(title: $0.key, agents: $0.value) }.sorted { a, b in
            let aWaiting = a.agents.contains { waiting.contains($0.hostID) }
            let bWaiting = b.agents.contains { waiting.contains($0.hostID) }
            if aWaiting != bWaiting { return aWaiting }
            let aTime = a.agents.compactMap(\.activityAt).max() ?? .distantPast
            let bTime = b.agents.compactMap(\.activityAt).max() ?? .distantPast
            return aTime == bTime ? a.title < b.title : aTime > bTime
        }
    }

    public func attention(for agent: AgentSummary) -> AgentAttention {
        attention(for: agent, waiting: Set(permissions.map(\.id.hostID)))
    }

    public func highestAttention(in group: AgentWorkspaceGroup) -> AgentAttention {
        let waiting = Set(permissions.map(\.id.hostID))
        return group.agents.map { attention(for: $0, waiting: waiting) }.max() ?? .idle
    }

    public var attentionAgents: [AgentSummary] {
        let waiting = Set(permissions.map(\.id.hostID))
        return rankedAgents(waiting: waiting).filter { attention(for: $0, waiting: waiting) != .idle }
    }

    public var workspaceGroups: [AgentWorkspaceGroup] {
        let waiting = Set(permissions.map(\.id.hostID))
        let grouped = Dictionary(grouping: rankedAgents(waiting: waiting)) { agent in
            let host = agent.serverId.map { "\($0.utf8.count):\($0)" } ?? "-"
            let key = agent.workspaceId.map { "id:\($0)" }
                ?? "fallback:\(agent.cwd ?? agent.workspace ?? agent.projectName ?? "other")"
            return "\(host):\(key)"
        }
        let ranked = grouped.map { id, agents in
            (group: AgentWorkspaceGroup(id: id, agents: agents),
             priority: attention(for: agents[0], waiting: waiting),
             date: agents.compactMap(\.activityAt).max() ?? .distantPast)
        }
        return ranked.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            if lhs.group.title != rhs.group.title { return lhs.group.title < rhs.group.title }
            return lhs.group.id < rhs.group.id
        }.map(\.group)
    }

    public var workspaceProjectGroups: [WorkspaceProjectGroup] {
        let waiting = Set(permissions.map(\.id.hostID))
        let projects = Dictionary(grouping: workspaceGroups) { $0.projectName ?? "其他" }
        let ranked = projects.map { title, workspaces in
            let agents = workspaces.flatMap(\.agents)
            return (group: WorkspaceProjectGroup(title: title, workspaces: workspaces),
                    priority: agents.map { attention(for: $0, waiting: waiting) }.max() ?? .idle,
                    date: agents.compactMap(\.activityAt).max() ?? .distantPast)
        }
        return ranked.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.group.title < rhs.group.title
        }.map(\.group)
    }

    public func workspaceGroup(id: String) -> AgentWorkspaceGroup? {
        workspaceGroups.first { $0.id == id }
    }

    private func attention(for agent: AgentSummary, waiting: Set<HostResourceID>) -> AgentAttention {
        if waiting.contains(agent.hostID) { return .permission }
        if agent.isRunning { return .running }
        if unreadCompletedAgentIDs.contains(agent.hostID) { return .unreadCompleted }
        return agent.status == "error" ? .error : .idle
    }

    private func rankedAgents(waiting: Set<HostResourceID>) -> [AgentSummary] {
        entries.sorted { lhs, rhs in
            let a = attention(for: lhs, waiting: waiting)
            let b = attention(for: rhs, waiting: waiting)
            if a != b { return a > b }
            let aDate = lhs.activityAt ?? .distantPast
            let bDate = rhs.activityAt ?? .distantPast
            if aDate != bDate { return aDate > bDate }
            return lhs.hostID.storageKey < rhs.hostID.storageKey
        }
    }

    public var preferredProvider: String {
        entries.filter { $0.provider?.isEmpty == false }
            .max { ($0.activityAt ?? .distantPast) < ($1.activityAt ?? .distantPast) }?.provider ?? "codex"
    }

    public func becameActive() {
        guard !isForeground else { return }
        isForeground = true
        if gateway == nil { reconnect() }
        else { refreshVisiblePage() }
    }

    public func becameInactive() {
        isForeground = false
        pauseSnapshots()
        timelineTask?.cancel()
        timelineTask = nil
        timelineSelection = UUID()
        olderRequest = nil
        isLoadingOlderMessages = false
    }

    public func reconnect() {
        disconnect()
        do {
            guard let config = try storage.load() else { return }
            gateway = factory(config)
            state = .connecting
            refreshVisiblePage()
        } catch {
            state = .failed(message: "Could not load or save HTTPS Gateway settings.")
        }
    }

    private func refreshVisiblePage() {
        if activeAgentID != nil, isConnected {
            startTimeline()
        } else {
            startSnapshot()
            schedulePolling()
        }
    }

    private func pauseSnapshots() {
        pollTask?.cancel()
        snapshotTask?.cancel()
        pollTask = nil
        snapshotTask = nil
    }

    public func disconnect() {
        generation = UUID()
        snapshotTask?.cancel()
        pollTask?.cancel()
        timelineTask?.cancel()
        snapshotTask = nil
        pollTask = nil
        timelineTask = nil
        gateway = nil
        snapshotETag = nil
        timelineETag = nil
        archivedDuringSnapshot = []
        archiving = []
        entries = []
        onlineHostCount = 0
        unreadCompletedAgentIDs = []
        permissions = []
        workspaces = []
        timelineCache = [:]
        timelineRecency = []
        olderRequest = nil
        isLoadingOlderMessages = false
        showTimeline(nil)
        isLoadingWorkspaces = false
        isCreatingAgent = false
        workspaceError = nil
        agentCreationError = nil
        state = .unconfigured
    }

    public func refreshAgents() async {
        if gateway == nil { reconnect() }
        else { startSnapshot() }
        await snapshotTask?.value
    }

    public func loadWorkspaces(for group: AgentWorkspaceGroup? = nil) async {
        guard !isLoadingWorkspaces else { return }
        workspaceError = nil
        isLoadingWorkspaces = true
        let token = generation
        defer { if token == generation { isLoadingWorkspaces = false } }
        do {
            let result = try await request(.workspaces(serverId: group?.serverId))
            guard let values = result["workspaces"]?.array else { throw GatewayHTTPClient.ClientError.invalidResponse }
            var seen = Set<HostResourceID>()
            workspaces = values.compactMap(\.object).compactMap(WorkspaceSummary.init).filter { seen.insert($0.hostID).inserted }
            // The workspace list is paged. An Agent can belong to a workspace beyond the first page.
            if let group, let id = group.workspaceId, let cwd = group.cwd,
               !seen.contains(.init(serverId: group.serverId, resourceId: id)) {
                var entry: PaseoWireMessages.Object = [
                    "id": .string(id), "name": .string(group.agents[0].workspace ?? group.title),
                    "projectDisplayName": .string(group.agents[0].projectName ?? group.title),
                    "workspaceDirectory": .string(cwd),
                ]
                if let serverId = group.serverId { entry["serverId"] = .string(serverId) }
                if let host = group.hostLabel { entry["hostLabel"] = .string(host) }
                if let branch = group.branch { entry["branch"] = .string(branch) }
                if let workspace = WorkspaceSummary(entry) { workspaces.append(workspace) }
            }
        } catch {
            if token == generation, !Task.isCancelled { workspaceError = errorMessage(error) }
        }
    }

    public func createAgent(workspaceId: String, serverId: String? = nil, provider: String, prompt: String) async -> String? {
        guard !isCreatingAgent else { return nil }
        agentCreationError = nil
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let workspace = workspaces.first(where: { $0.hostID == .init(serverId: serverId, resourceId: workspaceId) }) else {
            agentCreationError = "Select a workspace and provider, then enter a task."
            return nil
        }
        isCreatingAgent = true
        let token = generation
        defer { if token == generation { isCreatingAgent = false } }
        do {
            let result = try await request(.create(workspaceId: workspaceId, cwd: workspace.cwd, provider: provider, prompt: text, serverId: serverId))
            guard let id = result["agentId"]?.string, !id.isEmpty else { throw GatewayHTTPClient.ClientError.invalidResponse }
            if !entries.contains(where: { $0.hostID == .init(serverId: serverId, resourceId: id) }) {
                var agent = result["agent"]?.object ?? [:]
                agent["id"] = .string(id)
                agent["workspaceId"] = .string(workspaceId)
                if agent["cwd"] == nil { agent["cwd"] = .string(workspace.cwd) }
                if agent["provider"] == nil { agent["provider"] = .string(provider) }
                if let summary = summary(agent, workspace: workspace.name, fallbackDate: Date(), serverId: serverId,
                                         hostLabel: workspace.hostLabel, projectName: workspace.project, branch: workspace.branch) {
                    entries.append(summary)
                }
            }
            startSnapshot()
            return id
        } catch {
            if token == generation, !Task.isCancelled { agentCreationError = errorMessage(error) }
            return nil
        }
    }

    public func isUnreadCompleted(_ agentId: String, serverId: String? = nil) -> Bool {
        unreadCompletedAgentIDs.contains(.init(serverId: serverId, resourceId: agentId))
    }

    private func markAgentSeen(_ agentId: HostResourceID, updatedAt: Date? = nil) {
        unreadCompletedAgentIDs.remove(agentId)
        let activity = updatedAt ?? entries.first(where: { $0.hostID == agentId })?.updatedAt
        lastSeenAt[agentId.storageKey] = max(Date.now.timeIntervalSince1970, activity?.timeIntervalSince1970 ?? 0,
                                  lastSeenAt[agentId.storageKey] ?? 0)
        preferences.set(lastSeenAt, forKey: Self.lastSeenKey)
    }

    public func openTimeline(agentId: String, serverId: String? = nil) {
        let identity = HostResourceID(serverId: serverId, resourceId: agentId)
        guard activeAgentID != identity else { return }
        activeAgentID = identity
        markAgentSeen(identity)
        pauseSnapshots()
        timelineETag = nil
        olderRequest = nil
        isLoadingOlderMessages = false
        showTimeline(timelineCache[identity])
        refreshVisiblePage()
    }

    public func closeTimeline(agentId: String, serverId: String? = nil) {
        let identity = HostResourceID(serverId: serverId, resourceId: agentId)
        guard activeAgentID == identity else { return }
        markAgentSeen(identity)
        activeAgentID = nil
        olderRequest = nil
        isLoadingOlderMessages = false
        showTimeline(nil)
        snapshotETag = nil
        timelineETag = nil
        startTimeline()
        refreshVisiblePage()
    }

    public func loadOlderMessages(agentId: String, serverId: String? = nil) async {
        let identity = HostResourceID(serverId: serverId, resourceId: agentId)
        guard isForeground, activeAgentID == identity, !isLoadingOlderMessages, let gateway,
              let cached = timelineCache[identity], cached.hasOlder, let cursor = cached.cursor else { return }
        let token = generation
        let request = UUID()
        olderRequest = request
        isLoadingOlderMessages = true
        defer {
            if olderRequest == request {
                olderRequest = nil
                isLoadingOlderMessages = false
            }
        }
        do {
            let page = try await gateway.fetchTimeline(agentId: agentId, beforeCursor: cursor, serverId: serverId)
            guard !Task.isCancelled, generation == token, olderRequest == request,
                  var current = timelineCache[identity], current.cursor == cursor else { return }
            if let next = page.oldestCursor, next.epoch != cursor.epoch {
                startTimeline()
                return
            }
            let older = WatchTimeline.project(["entries": .array(page.entries)])
            current.messages = mergeTimeline(older, current.messages)
            if let next = page.oldestCursor, next.epoch == cursor.epoch, next.seq < cursor.seq {
                current.cursor = next
                current.hasOlder = page.hasOlder
            } else {
                current.hasOlder = false
            }
            saveTimeline(current, agentId: identity)
        } catch {
            guard !Task.isCancelled, generation == token, olderRequest == request else { return }
            if (error as? GatewayHTTPClient.ClientError) == .http(409) { startTimeline() }
            else { actionError = errorMessage(error) }
        }
    }

    private func showTimeline(_ cached: CachedTimeline?) {
        messages = cached?.messages ?? []
        hasOlderMessages = cached?.hasOlder ?? false
    }

    private func saveTimeline(_ cached: CachedTimeline, agentId: HostResourceID) {
        timelineCache[agentId] = cached
        timelineRecency.removeAll { $0 == agentId }
        timelineRecency.append(agentId)
        if timelineRecency.count > 12 { timelineCache.removeValue(forKey: timelineRecency.removeFirst()) }
        if activeAgentID == agentId { showTimeline(cached) }
    }

    private func mergeTimeline(_ earlier: [TimelinePreview], _ later: [TimelinePreview]) -> [TimelinePreview] {
        let laterIDs = Set(later.map(\.id))
        return (earlier.filter { !laterIDs.contains($0.id) } + later).sorted {
            ($0.sequence ?? .min) < ($1.sequence ?? .min)
        }
    }

    private func mergeTail(_ page: GatewayTimelinePage, agentId: HostResourceID) {
        let latest = WatchTimeline.project(["entries": .array(page.entries)])
        var updated = CachedTimeline(messages: latest, hasOlder: page.hasOlder, cursor: page.oldestCursor)
        if let cached = timelineCache[agentId],
           cached.cursor == nil || page.oldestCursor == nil || cached.cursor?.epoch == page.oldestCursor?.epoch {
            if let first = latest.compactMap(\.sequence).min() {
                let prefix = cached.messages.filter { ($0.sequence ?? .min) < first }
                updated.messages = mergeTimeline(prefix, latest)
                if let previousEnd = cached.messages.compactMap(\.sequence).max(), first <= previousEnd,
                   !prefix.isEmpty {
                    updated.cursor = cached.cursor
                    updated.hasOlder = cached.hasOlder
                }
            } else if latest.isEmpty {
                updated.messages = cached.messages
            }
        }
        saveTimeline(updated, agentId: agentId)
    }

    @discardableResult
    public func sendMessage(agentId: String, serverId: String? = nil, text: String) async -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        return await perform(.message(agentId: agentId, text: text, messageId: UUID().uuidString, serverId: serverId))
    }

    @discardableResult
    public func stopAgent(agentId: String, serverId: String? = nil) async -> Bool {
        await perform(.cancel(agentId: agentId, serverId: serverId))
    }

    @discardableResult
    public func respondPermission(agentId: String, requestId: String, serverId: String? = nil, behavior: PaseoWireMessages.PermissionBehavior) async -> Bool {
        let token = generation
        do {
            _ = try await request(.permission(requestId: requestId, agentId: agentId, behavior: behavior, serverId: serverId))
            permissions.removeAll { $0.id == .init(agentID: agentId, requestID: requestId, serverId: serverId) }
            pauseSnapshots()
            snapshotETag = nil
            timelineETag = nil
            refreshVisiblePage()
            return true
        } catch {
            if token == generation, !Task.isCancelled { actionError = errorMessage(error) }
            return false
        }
    }

    @discardableResult
    public func archiveAgent(agentId: String, serverId: String? = nil) async -> Bool {
        let identity = HostResourceID(serverId: serverId, resourceId: agentId)
        guard archiving.insert(identity).inserted else { return false }
        let token = generation
        defer { if token == generation { archiving.remove(identity) } }
        do {
            guard try await request(.archive(agentId: agentId, serverId: serverId))["archived"] == .bool(true) else {
                throw GatewayHTTPClient.ClientError.invalidResponse
            }
            if snapshotTask != nil { archivedDuringSnapshot.insert(identity) }
            markAgentSeen(identity)
            entries.removeAll { $0.hostID == identity }
            timelineCache.removeValue(forKey: identity)
            timelineRecency.removeAll { $0 == identity }
            permissions.removeAll { $0.id.hostID == identity }
            closeTimeline(agentId: agentId, serverId: serverId)
            return true
        } catch {
            if token == generation, !Task.isCancelled { actionError = errorMessage(error) }
            return false
        }
    }

    private func request(_ operation: GatewayRequest) async throws -> PaseoWireMessages.Object {
        guard isConnected, let gateway else { throw GatewayHTTPClient.ClientError.http(503) }
        let token = generation
        let response = try await gateway.request(operation)
        try Task.checkCancellation()
        guard token == generation else { throw CancellationError() }
        return response
    }

    private func perform(_ operation: GatewayRequest) async -> Bool {
        let token = generation
        do {
            _ = try await request(operation)
            refreshVisiblePage()
            return true
        } catch {
            if token == generation, !Task.isCancelled { actionError = errorMessage(error) }
            return false
        }
    }

    private func startSnapshot() {
        guard isForeground, snapshotTask == nil, activeAgentID == nil || !isConnected, let gateway else { return }
        let token = generation
        let validator = snapshotETag
        archivedDuringSnapshot = []
        snapshotTask = Task { [weak self] in
            do {
                let response = try await gateway.fetchSnapshot(ifNoneMatch: validator)
                guard let self, token == self.generation, !Task.isCancelled else { return }
                if case .modified(let snapshot, let etag) = response {
                    self.applySnapshot(snapshot)
                    self.snapshotETag = self.isConnected ? etag : nil
                }
            } catch {
                guard let self, token == self.generation, !Task.isCancelled else { return }
                self.snapshotETag = nil
                self.state = .failed(message: self.errorMessage(error))
            }
            if self?.generation == token, !Task.isCancelled { self?.snapshotTask = nil }
        }
    }

    private func applySnapshot(_ payload: PaseoWireMessages.Object) {
        guard payload["connected"] == .bool(true), let serverID = payload["serverId"]?.string else {
            state = .failed(message: "HTTPS Gateway is online. The Paseo daemon is offline.")
            return
        }
        guard let agents = payload["agents"]?.array, let requests = payload["permissions"]?.array else {
            state = .failed(message: "Gateway returned an invalid snapshot.")
            return
        }
        let previouslyRunning = Set(entries.filter(\.isRunning).map(\.hostID))
        let updated: [AgentSummary] = agents.compactMap(\.object).compactMap { entry in
            guard let agent = entry["agent"]?.object, let id = agent["id"]?.string else { return nil }
            let host = entry["serverId"]?.string
            guard !archivedDuringSnapshot.contains(.init(serverId: host, resourceId: id)) else { return nil }
            let project = entry["project"]?.object
            return summary(agent, workspace: project?["workspaceName"]?.string,
                           serverId: host, hostLabel: entry["hostLabel"]?.string, projectName: project?["projectName"]?.string,
                           branch: project?["branch"]?.string)
        }
        for agent in updated where !agent.isRunning {
            let id = agent.hostID
            let hasNewUpdate = if let seen = lastSeenAt[id.storageKey] ?? (id.serverId == serverID ? lastSeenAt[id.resourceId] : nil),
                                  let timestamp = agent.updatedAt {
                timestamp.timeIntervalSince1970 > seen
            } else {
                false
            }
            guard previouslyRunning.contains(id) || hasNewUpdate else { continue }
            if activeAgentID == id { markAgentSeen(id, updatedAt: agent.updatedAt) }
            else { unreadCompletedAgentIDs.insert(id) }
        }
        entries = updated
        onlineHostCount = payload["hosts"]?.array?.filter { $0.object?["online"] == .bool(true) }.count ?? 1
        applyPermissions(requests)
        state = .connected(serverId: serverID)
        if activeAgentID != nil {
            pauseSnapshots()
            startTimeline()
        }
    }

    private func applyPermissions(_ requests: [PaseoWireMessages.Value]) {
        permissions = requests.compactMap(\.object).compactMap { payload in
            guard let agent = payload["agentId"]?.string,
                  let request = payload["request"]?.object, let id = request["id"]?.string else { return nil }
            let host = payload["serverId"]?.string
            guard !archivedDuringSnapshot.contains(.init(serverId: host, resourceId: agent)) else { return nil }
            let name = request["name"]?.string ?? "Tool"
            return PermissionRequest(
                id: .init(agentID: agent, requestID: id, serverId: host), tool: WatchTimeline.summary(name, limit: 80),
                title: WatchTimeline.summary(request["title"]?.string ?? name, limit: 120),
                prompt: request["description"]?.string.map { WatchTimeline.summary($0, limit: 300) },
                hostLabel: payload["hostLabel"]?.string
            )
        }
    }

    private func schedulePolling() {
        guard isForeground, pollTask == nil, gateway != nil, activeAgentID == nil || !isConnected else { return }
        let token = generation
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.snapshotTask?.value
                guard let interval = self?.nextSnapshotInterval else { return }
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, !Task.isCancelled, self.generation == token, self.isForeground else { return }
                self.startSnapshot()
            }
        }
    }

    private var nextSnapshotInterval: Duration {
        entries.contains(where: \.isRunning) ? runningSnapshotInterval : idleSnapshotInterval
    }

    private func startTimeline() {
        timelineTask?.cancel()
        timelineTask = nil
        timelineSelection = UUID()
        guard isForeground, let id = activeAgentID, let gateway, isConnected else { return }
        let token = generation
        let selection = timelineSelection
        let interval = timelineInterval
        timelineTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let response = try await gateway.fetchTimeline(agentId: id.resourceId, serverId: id.serverId, ifNoneMatch: self?.timelineETag)
                    guard let self, self.generation == token, self.timelineSelection == selection,
                          !Task.isCancelled else { return }
                    if case .modified(let page, let etag) = response {
                        self.timelineETag = page.status == nil ? nil : etag
                        self.mergeTail(page, agentId: id)
                        if let requests = page.permissions { self.applyPermissions(requests) }
                        self.updateAgentStatus(page.status, agentId: id)
                    }
                    guard self.entries.contains(where: { $0.hostID == id && $0.isRunning }) else { break }
                } catch {
                    guard let self, self.generation == token, self.timelineSelection == selection,
                          !Task.isCancelled else { return }
                    if self.messages.isEmpty { self.actionError = self.errorMessage(error) }
                    if !self.entries.contains(where: { $0.hostID == id && $0.isRunning }) { break }
                }
                do { try await Task.sleep(for: interval) } catch { return }
            }
            if let self, self.generation == token, self.timelineSelection == selection { self.timelineTask = nil }
        }
    }

    private func updateAgentStatus(_ status: String?, agentId: HostResourceID) {
        guard let status, let index = entries.firstIndex(where: { $0.hostID == agentId }),
              entries[index].status != status else { return }
        let agent = entries[index]
        entries[index] = AgentSummary(id: agent.id, title: agent.title, status: status, workspace: agent.workspace,
                                      provider: agent.provider, activityAt: agent.activityAt, updatedAt: agent.updatedAt,
                                      serverId: agent.serverId, hostLabel: agent.hostLabel, projectName: agent.projectName,
                                      workspaceId: agent.workspaceId, cwd: agent.cwd, branch: agent.branch)
        if agent.isRunning, !entries[index].isRunning { markAgentSeen(agentId) }
    }

    private func summary(_ agent: PaseoWireMessages.Object, workspace: String?, fallbackDate: Date? = nil,
                         serverId: String? = nil, hostLabel: String? = nil, projectName: String? = nil,
                         branch: String? = nil) -> AgentSummary? {
        guard let id = agent["id"]?.string, !id.isEmpty else { return nil }
        let provider = agent["provider"]?.string
        func date(_ key: String) -> Date? {
            guard let value = agent[key]?.string else { return nil }
            return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
                ?? (try? Date.ISO8601FormatStyle().parse(value))
        }
        let updated = date("updatedAt")
        let activity = [updated, date("lastUserMessageAt"), date("createdAt")].compactMap { $0 }.max()
        return AgentSummary(
            id: id, title: agent["title"]?.string ?? provider ?? "Agent",
            status: agent["status"]?.string ?? "unknown",
            workspace: workspace,
            provider: provider, activityAt: activity ?? fallbackDate, updatedAt: updated,
            serverId: serverId, hostLabel: hostLabel, projectName: projectName,
            workspaceId: agent["workspaceId"]?.string, cwd: agent["cwd"]?.string, branch: branch
        )
    }

    private func errorMessage(_ error: any Error) -> String {
        (error as? GatewayHTTPClient.ClientError)?.errorDescription ?? "HTTPS Gateway request failed."
    }
}
