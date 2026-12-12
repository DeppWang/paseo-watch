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
    public private(set) var permissions: [PermissionRequest] = []
    public private(set) var workspaces: [WorkspaceSummary] = []
    public private(set) var isLoadingWorkspaces = false
    public private(set) var isCreatingAgent = false
    public private(set) var workspaceError: String?
    public private(set) var agentCreationError: String?
    public var actionError: String?

    private var entries: [AgentSummary] = []
    @ObservationIgnored private let storage: any GatewayConfigurationStorage
    @ObservationIgnored private let factory: @Sendable (GatewayConfig) -> any GatewayClient
    @ObservationIgnored private var gateway: (any GatewayClient)?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored private let snapshotInterval: Duration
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
        snapshotInterval: Duration = .seconds(4)
    ) {
        storage = gatewayStorage
        factory = gatewayFactory
        self.snapshotInterval = snapshotInterval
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
        isForeground = true
        if gateway == nil {
            reconnect()
        } else {
            startSnapshot()
            schedulePolling()
            if activeAgentID != nil { startTimeline() }
        }
    }

    public func becameInactive() {
        isForeground = false
        pollTask?.cancel()
        snapshotTask?.cancel()
        timelineTask?.cancel()
        pollTask = nil
        snapshotTask = nil
        timelineTask = nil
        timelineSelection = UUID()
    }

    public func reconnect() {
        disconnect()
        do {
            guard let config = try storage.load() else { return }
            gateway = factory(config)
            state = .connecting
            startSnapshot()
            schedulePolling()
        } catch {
            state = .failed(message: "Could not load or save HTTPS Gateway settings.")
        }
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
        archivedDuringSnapshot = []
        archiving = []
        entries = []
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

    public func openTimeline(agentId: String) {
        guard activeAgentID != agentId else { return }
        activeAgentID = agentId
        olderRequest = nil
        isLoadingOlderMessages = false
        showTimeline(timelineCache[agentId])
        startTimeline()
    }

    public func closeTimeline(agentId: String) {
        guard activeAgentID == agentId else { return }
        activeAgentID = nil
        olderRequest = nil
        isLoadingOlderMessages = false
        showTimeline(nil)
        startTimeline()
    }

    public func loadOlderMessages(agentId: String) async {
        guard activeAgentID == agentId, !isLoadingOlderMessages, let gateway,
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
        guard await perform(.permission(requestId: requestId, agentId: agentId, behavior: behavior)) else { return false }
        permissions.removeAll { $0.id == .init(agentID: agentId, requestID: requestId) }
        return true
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
            startSnapshot()
            if activeAgentID != nil { startTimeline() }
            return true
        } catch {
            if token == generation, !Task.isCancelled { actionError = errorMessage(error) }
            return false
        }
    }

    private func startSnapshot() {
        guard isForeground, snapshotTask == nil, let gateway else { return }
        let token = generation
        archivedDuringSnapshot = []
        snapshotTask = Task { [weak self] in
            do {
                let snapshot = try await gateway.request(.snapshot)
                guard let self, token == self.generation, !Task.isCancelled else { return }
                self.applySnapshot(snapshot)
            } catch {
                guard let self, token == self.generation, !Task.isCancelled else { return }
                self.state = .failed(message: self.errorMessage(error))
            }
            if self?.generation == token { self?.snapshotTask = nil }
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
        let reopening = !isConnected
        entries = agents.compactMap(\.object).compactMap { entry in
            guard let agent = entry["agent"]?.object, let id = agent["id"]?.string,
                  !archivedDuringSnapshot.contains(id) else { return nil }
            let project = entry["project"]?.object
            return summary(agent, workspace: project?["workspaceName"]?.string ?? project?["projectName"]?.string)
        }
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
        state = .connected(serverId: serverID)
        if let id = activeAgentID, timelineTask == nil,
           reopening || entries.contains(where: { $0.id == id && $0.isRunning }) { startTimeline() }
    }

    private func schedulePolling() {
        guard isForeground, pollTask == nil, gateway != nil else { return }
        let token = generation
        let interval = snapshotInterval
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, !Task.isCancelled, self.generation == token, self.isForeground else { return }
                self.startSnapshot()
            }
        }
    }

    private func startTimeline() {
        timelineTask?.cancel()
        timelineTask = nil
        timelineSelection = UUID()
        guard isForeground, let id = activeAgentID, let gateway, isConnected else { return }
        let token = generation
        let selection = timelineSelection
        timelineTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let page = try await gateway.fetchTimeline(agentId: id)
                    guard let self, self.generation == token, self.timelineSelection == selection,
                          !Task.isCancelled else { return }
                    self.mergeTail(page, agentId: id)
                    guard page.status == "running" else { break }
                    try await Task.sleep(for: .seconds(2))
                } catch {
                    if let self, self.generation == token, self.timelineSelection == selection, !Task.isCancelled,
                       self.messages.isEmpty { self.actionError = self.errorMessage(error) }
                    break
                }
            }
            if let self, self.generation == token, self.timelineSelection == selection { self.timelineTask = nil }
        }
    }

    private func summary(_ agent: PaseoWireMessages.Object, workspace: String?, fallbackDate: Date? = nil) -> AgentSummary? {
        guard let id = agent["id"]?.string, !id.isEmpty else { return nil }
        let provider = agent["provider"]?.string
        let activity = ["updatedAt", "lastUserMessageAt", "createdAt"].compactMap { agent[$0]?.string }
            .compactMap { value in
                (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
                    ?? (try? Date.ISO8601FormatStyle().parse(value))
            }.max()
        return AgentSummary(
            id: id, title: agent["title"]?.string ?? provider ?? "Agent",
            status: agent["status"]?.string ?? "unknown",
            workspace: workspace ?? agent["cwd"]?.string?.split(separator: "/").last.map(String.init),
            provider: provider, activityAt: activity ?? fallbackDate
        )
    }

    private func errorMessage(_ error: any Error) -> String {
        (error as? GatewayHTTPClient.ClientError)?.errorDescription ?? "HTTPS Gateway request failed."
    }
}
