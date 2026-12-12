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
    public private(set) var unreadCompletedAgentIDs: Set<String> = []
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
    @ObservationIgnored private var timelineCache: [String: CachedTimeline] = [:]
    @ObservationIgnored private var timelineRecency: [String] = []
    @ObservationIgnored private var activeAgentID: String?
    @ObservationIgnored private var archivedDuringSnapshot: Set<String> = []
    @ObservationIgnored private var archiving: Set<String> = []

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
        let waiting = Set(permissions.map { $0.id.agentID })
        return entries.sorted { a, b in
            if waiting.contains(a.id) != waiting.contains(b.id) { return waiting.contains(a.id) }
            return (a.activityAt ?? .distantPast) > (b.activityAt ?? .distantPast)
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

    public func loadWorkspaces() async {
        guard !isLoadingWorkspaces else { return }
        workspaceError = nil
        isLoadingWorkspaces = true
        let token = generation
        defer { if token == generation { isLoadingWorkspaces = false } }
        do {
            let result = try await request(.workspaces)
            guard let values = result["workspaces"]?.array else { throw GatewayHTTPClient.ClientError.invalidResponse }
            var seen = Set<String>()
            workspaces = values.compactMap(\.object).compactMap(WorkspaceSummary.init).filter { seen.insert($0.id).inserted }
        } catch {
            if token == generation, !Task.isCancelled { workspaceError = errorMessage(error) }
        }
    }

    public func createAgent(workspaceId: String, provider: String, prompt: String) async -> String? {
        guard !isCreatingAgent else { return nil }
        agentCreationError = nil
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let workspace = workspaces.first(where: { $0.id == workspaceId }) else {
            agentCreationError = "Select a workspace and provider, then enter a task."
            return nil
        }
        isCreatingAgent = true
        let token = generation
        defer { if token == generation { isCreatingAgent = false } }
        do {
            let result = try await request(.create(workspaceId: workspaceId, cwd: workspace.cwd, provider: provider, prompt: text))
            guard let id = result["agentId"]?.string, !id.isEmpty else { throw GatewayHTTPClient.ClientError.invalidResponse }
            if !entries.contains(where: { $0.id == id }) {
                var agent = result["agent"]?.object ?? [:]
                agent["id"] = .string(id)
                if agent["provider"] == nil { agent["provider"] = .string(provider) }
                if let summary = summary(agent, workspace: workspace.name, fallbackDate: Date()) {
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

    public func isUnreadCompleted(_ agentId: String) -> Bool {
        unreadCompletedAgentIDs.contains(agentId)
    }

    private func markAgentSeen(_ agentId: String, updatedAt: Date? = nil) {
        unreadCompletedAgentIDs.remove(agentId)
        let activity = updatedAt ?? entries.first(where: { $0.id == agentId })?.updatedAt
        lastSeenAt[agentId] = max(Date.now.timeIntervalSince1970, activity?.timeIntervalSince1970 ?? 0,
                                  lastSeenAt[agentId] ?? 0)
        preferences.set(lastSeenAt, forKey: Self.lastSeenKey)
    }

    public func openTimeline(agentId: String) {
        guard activeAgentID != agentId else { return }
        activeAgentID = agentId
        markAgentSeen(agentId)
        pauseSnapshots()
        timelineETag = nil
        olderRequest = nil
        isLoadingOlderMessages = false
        showTimeline(timelineCache[agentId])
        refreshVisiblePage()
    }

    public func closeTimeline(agentId: String) {
        guard activeAgentID == agentId else { return }
        markAgentSeen(agentId)
        activeAgentID = nil
        olderRequest = nil
        isLoadingOlderMessages = false
        showTimeline(nil)
        snapshotETag = nil
        timelineETag = nil
        startTimeline()
        refreshVisiblePage()
    }

    public func loadOlderMessages(agentId: String) async {
        guard isForeground, activeAgentID == agentId, !isLoadingOlderMessages, let gateway,
              let cached = timelineCache[agentId], cached.hasOlder, let cursor = cached.cursor else { return }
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
            let page = try await gateway.fetchTimeline(agentId: agentId, beforeCursor: cursor)
            guard !Task.isCancelled, generation == token, olderRequest == request,
                  var current = timelineCache[agentId], current.cursor == cursor else { return }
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
            saveTimeline(current, agentId: agentId)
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

    private func saveTimeline(_ cached: CachedTimeline, agentId: String) {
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

    private func mergeTail(_ page: GatewayTimelinePage, agentId: String) {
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
    public func sendMessage(agentId: String, text: String) async -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        return await perform(.message(agentId: agentId, text: text, messageId: UUID().uuidString))
    }

    @discardableResult
    public func stopAgent(agentId: String) async -> Bool {
        await perform(.cancel(agentId: agentId))
    }

    @discardableResult
    public func respondPermission(agentId: String, requestId: String, behavior: PaseoWireMessages.PermissionBehavior) async -> Bool {
        let token = generation
        do {
            _ = try await request(.permission(requestId: requestId, agentId: agentId, behavior: behavior))
            permissions.removeAll { $0.id == .init(agentID: agentId, requestID: requestId) }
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
    public func archiveAgent(agentId: String) async -> Bool {
        guard archiving.insert(agentId).inserted else { return false }
        let token = generation
        defer { if token == generation { archiving.remove(agentId) } }
        do {
            guard try await request(.archive(agentId: agentId))["archived"] == .bool(true) else {
                throw GatewayHTTPClient.ClientError.invalidResponse
            }
            if snapshotTask != nil { archivedDuringSnapshot.insert(agentId) }
            markAgentSeen(agentId)
            entries.removeAll { $0.id == agentId }
            timelineCache.removeValue(forKey: agentId)
            timelineRecency.removeAll { $0 == agentId }
            permissions.removeAll { $0.id.agentID == agentId }
            closeTimeline(agentId: agentId)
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
        let previouslyRunning = Set(entries.filter(\.isRunning).map(\.id))
        let updated: [AgentSummary] = agents.compactMap(\.object).compactMap { entry in
            guard let agent = entry["agent"]?.object, let id = agent["id"]?.string,
                  !archivedDuringSnapshot.contains(id) else { return nil }
            let project = entry["project"]?.object
            return summary(agent, workspace: project?["workspaceName"]?.string ?? project?["projectName"]?.string)
        }
        for agent in updated where !agent.isRunning {
            let id = agent.id
            let hasNewUpdate = if let seen = lastSeenAt[id], let timestamp = agent.updatedAt {
                timestamp.timeIntervalSince1970 > seen
            } else {
                false
            }
            guard previouslyRunning.contains(id) || hasNewUpdate else { continue }
            if activeAgentID == id { markAgentSeen(id, updatedAt: agent.updatedAt) }
            else { unreadCompletedAgentIDs.insert(id) }
        }
        entries = updated
        applyPermissions(requests)
        state = .connected(serverId: serverID)
        if activeAgentID != nil {
            pauseSnapshots()
            startTimeline()
        }
    }

    private func applyPermissions(_ requests: [PaseoWireMessages.Value]) {
        permissions = requests.compactMap(\.object).compactMap { payload in
            guard let agent = payload["agentId"]?.string, !archivedDuringSnapshot.contains(agent),
                  let request = payload["request"]?.object, let id = request["id"]?.string else { return nil }
            let name = request["name"]?.string ?? "Tool"
            return PermissionRequest(
                id: .init(agentID: agent, requestID: id), tool: WatchTimeline.summary(name, limit: 80),
                title: WatchTimeline.summary(request["title"]?.string ?? name, limit: 120),
                prompt: request["description"]?.string.map { WatchTimeline.summary($0, limit: 300) }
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
                    let response = try await gateway.fetchTimeline(agentId: id, ifNoneMatch: self?.timelineETag)
                    guard let self, self.generation == token, self.timelineSelection == selection,
                          !Task.isCancelled else { return }
                    if case .modified(let page, let etag) = response {
                        self.timelineETag = page.status == nil ? nil : etag
                        self.mergeTail(page, agentId: id)
                        if let requests = page.permissions { self.applyPermissions(requests) }
                        self.updateAgentStatus(page.status, agentId: id)
                    }
                    guard self.entries.contains(where: { $0.id == id && $0.isRunning }) else { break }
                } catch {
                    guard let self, self.generation == token, self.timelineSelection == selection,
                          !Task.isCancelled else { return }
                    if self.messages.isEmpty { self.actionError = self.errorMessage(error) }
                    if !self.entries.contains(where: { $0.id == id && $0.isRunning }) { break }
                }
                do { try await Task.sleep(for: interval) } catch { return }
            }
            if let self, self.generation == token, self.timelineSelection == selection { self.timelineTask = nil }
        }
    }

    private func updateAgentStatus(_ status: String?, agentId: String) {
        guard let status, let index = entries.firstIndex(where: { $0.id == agentId }),
              entries[index].status != status else { return }
        let agent = entries[index]
        entries[index] = AgentSummary(id: agent.id, title: agent.title, status: status, workspace: agent.workspace,
                                      provider: agent.provider, activityAt: agent.activityAt, updatedAt: agent.updatedAt)
        if agent.isRunning, !entries[index].isRunning { markAgentSeen(agentId) }
    }

    private func summary(_ agent: PaseoWireMessages.Object, workspace: String?, fallbackDate: Date? = nil) -> AgentSummary? {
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
            workspace: workspace ?? agent["cwd"]?.string?.split(separator: "/").last.map(String.init),
            provider: provider, activityAt: activity ?? fallbackDate, updatedAt: updated
        )
    }

    private func errorMessage(_ error: any Error) -> String {
        (error as? GatewayHTTPClient.ClientError)?.errorDescription ?? "HTTPS Gateway request failed."
    }
}
