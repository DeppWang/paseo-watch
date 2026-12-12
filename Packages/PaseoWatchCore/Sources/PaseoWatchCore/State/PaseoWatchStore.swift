import Foundation
import Observation

@MainActor
@Observable
public final class PaseoWatchStore {
    public enum ConnectionState: Equatable, Sendable {
        case unconfigured
        case connecting
        case connected(serverId: String)
        case failed(message: String)
    }

    public private(set) var state: ConnectionState = .unconfigured
    private var agentEntries: [AgentSummary] = []

    public var agents: [AgentSummary] {
        let waiting = Set(permissions.map { $0.id.agentID })
        return agentEntries.sorted { earlier, later in
            let earlierWaiting = waiting.contains(earlier.id)
            let laterWaiting = waiting.contains(later.id)
            if earlierWaiting != laterWaiting { return earlierWaiting }
            return (earlier.activityAt ?? .distantPast) > (later.activityAt ?? .distantPast)
        }
    }
    public private(set) var messages: [TimelinePreview] = []
    public private(set) var permissions: [PermissionRequest] = []
    public private(set) var workspaces: [WorkspaceSummary] = []
    public private(set) var isLoadingWorkspaces = false
    public private(set) var isCreatingAgent = false
    public private(set) var workspaceError: String?
    public private(set) var agentCreationError: String?
    public var actionError: String?
    public private(set) var usesGateway = false

    public var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    public var preferredProvider: String {
        agentEntries.filter { $0.provider?.isEmpty == false }
            .max { ($0.activityAt ?? .distantPast) < ($1.activityAt ?? .distantPast) }?
            .provider ?? "codex"
    }

    private typealias Object = PaseoWireMessages.Object

    private enum RequestKind {
        case agents, load, create
    }

    private struct PendingRequest {
        let kind: RequestKind
        let waiter: CheckedContinuation<Object?, Never>
        let sendTask: Task<Void, Never>
        let timeoutTask: Task<Void, Never>
    }

    @ObservationIgnored private let gatewayStorage: (any GatewayConfigurationStorage)?
    @ObservationIgnored private let gatewayFactory: @Sendable (GatewayConfig) -> any GatewayClient
    @ObservationIgnored private var gateway: (any GatewayClient)?
    @ObservationIgnored private var gatewayConnectTask: Task<Void, Never>?
    @ObservationIgnored private var gatewaySnapshotTask: Task<Void, Never>?
    @ObservationIgnored private var gatewayLoadingSnapshot = false
    @ObservationIgnored private let storage: any HostConfigStorage
    @ObservationIgnored private let factory: any PaseoWatchConnectionFactory
    @ObservationIgnored private let heartbeatInterval: Duration
    @ObservationIgnored private let foregroundProbeTimeout: Duration
    @ObservationIgnored private let workspaceRequestTimeout: Duration
    @ObservationIgnored private var pendingRequests: [String: PendingRequest] = [:]
    @ObservationIgnored private let clientID = UUID().uuidString
    @ObservationIgnored private var host: HostConfig?
    @ObservationIgnored private var connection: (any PaseoWatchConnection)?
    @ObservationIgnored private var connectionTask: Task<Void, Never>?
    @ObservationIgnored private var foregroundProbe: Task<Void, Never>?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var timelineTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var agentsRequestID: String?
    @ObservationIgnored private var isRefreshingAgents = false
    @ObservationIgnored private var agentChangesDuringFetch: Set<String>?
    @ObservationIgnored private var timelineRequestID: String?
    @ObservationIgnored private var timelineSelection = UUID()
    @ObservationIgnored private var activeAgentID: String?
    @ObservationIgnored private var timeline = WatchTimeline()
    @ObservationIgnored private var resolvedPermissions: Set<PermissionRequest.ID> = []
    @ObservationIgnored private var pendingDecisions: Set<PermissionRequest.ID> = []

    public init(
        storage: any HostConfigStorage = HostConfigStore(),
        factory: any PaseoWatchConnectionFactory = RelayWatchConnectionFactory(),
        heartbeatInterval: Duration = .seconds(20),
        foregroundProbeTimeout: Duration = .seconds(5),
        workspaceRequestTimeout: Duration = .seconds(60),
        gatewayStorage: (any GatewayConfigurationStorage)? = nil,
        gatewayFactory: @escaping @Sendable (GatewayConfig) -> any GatewayClient = { GatewayHTTPClient(config: $0) }
    ) {
        #if os(watchOS)
        self.gatewayStorage = gatewayStorage ?? GatewayConfigStore()
        #else
        self.gatewayStorage = gatewayStorage
        #endif
        self.gatewayFactory = gatewayFactory
        self.storage = storage
        self.factory = factory
        self.heartbeatInterval = heartbeatInterval
        self.foregroundProbeTimeout = foregroundProbeTimeout
        self.workspaceRequestTimeout = workspaceRequestTimeout
    }

    public func becameActive() {
        if gateway != nil {
            refreshGatewayInBackground()
            return
        }
        guard isConnected, let connection else {
            if state != .connecting { reconnect() }
            return
        }
        guard foregroundProbe == nil else { return }
        let token = generation
        let timeout = foregroundProbeTimeout
        foregroundProbe = Task { [weak self] in
            do {
                try await connection.ping()
                try await Task.sleep(for: timeout)
            } catch {
                if Task.isCancelled { return }
            }
            guard !Task.isCancelled, let self, self.generation == token else { return }
            self.reconnect()
        }
    }

    public func reconnect() {
        disconnect()
        do {
            if let config = try gatewayStorage?.load() {
                usesGateway = true
                gateway = gatewayFactory(config)
                state = .connecting
                refreshGatewayInBackground()
                return
            }
        } catch {
            // A configured gateway must not leak requests to a different backend.
            state = .failed(message: "Could not load or save HTTPS Gateway settings.")
            return
        }
        do {
            guard let config = try storage.load() else { return }
            connect(config)
        } catch {
            state = .failed(message: "Could not load the Relay pairing link.")
        }
    }

    @discardableResult
    public func pair(with link: String) -> Bool {
        do {
            let config = try HostConfig(validating: link)
            if (try? storage.loadSaved())?.pairingLink != config.pairingLink {
                try storage.save(config)
            }
            // The link is saved even when a bad debug override blocks this connection.
            reconnectIfNeededAfterPairing()
            return true
        } catch {
            let message = "Could not save or read the Relay pairing link."
            if isConnected || state == .connecting {
                actionError = message
            } else {
                state = .failed(message: message)
            }
            return false
        }
    }

    private func reconnectIfNeededAfterPairing() {
        if gateway != nil { return }
        if gatewayStorage != nil {
            reconnect()
            return
        }
        do {
            guard let effective = try storage.load() else { return }
            if host == effective, isConnected || state == .connecting { return }
            disconnect()
            connect(effective)
        } catch {
            disconnect()
            state = .failed(message: "Could not load the active Relay pairing link.")
        }
    }

    public func disconnect() {
        generation = UUID()
        gatewayConnectTask?.cancel()
        gatewaySnapshotTask?.cancel()
        gatewayConnectTask = nil
        gatewaySnapshotTask = nil
        gatewayLoadingSnapshot = false
        if usesGateway {
            isLoadingWorkspaces = false
            isCreatingAgent = false
        }
        gateway = nil
        usesGateway = false
        connectionTask?.cancel()
        heartbeatTask?.cancel()
        foregroundProbe?.cancel()
        timelineTask?.cancel()
        connectionTask = nil
        heartbeatTask = nil
        foregroundProbe = nil
        timelineTask = nil
        let previous = connection
        connection = nil
        if let previous { Task { await previous.close() } }
        host = nil
        agentsRequestID = nil
        agentChangesDuringFetch = nil
        timelineRequestID = nil
        agentEntries = []
        workspaces = []
        for id in Array(pendingRequests.keys) {
            finishRequest(id, error: "The Relay connection closed.")
        }
        permissions = []
        resolvedPermissions = []
        pendingDecisions = []
        resetTimeline()
        state = .unconfigured
    }

    public func refreshAgents() async {
        if let gateway {
            await refreshGateway(gateway)
            return
        }
        guard isConnected, agentsRequestID == nil, !isRefreshingAgents else { return }
        let id = UUID().uuidString
        _ = await requestReply(.fetchActiveAgents(requestID: id, subscribe: false), id: id, kind: .agents)
    }

    public func loadWorkspaces() async {
        guard !isLoadingWorkspaces else { return }
        workspaceError = nil
        let id = UUID().uuidString
        let token = generation
        guard let payload = await requestReply(.fetchWorkspaces(requestID: id, limit: 20), id: id, kind: .load),
              generation == token else { return }
        guard let entries = payload["entries"]?.array else {
            workspaceError = "The host sent an invalid workspace list."
            return
        }
        var seen = Set<String>()
        workspaces = entries.compactMap(\.object).compactMap(WorkspaceSummary.init)
            .filter { seen.insert($0.id).inserted }
    }

    public func createAgent(workspaceId: String, provider: String, prompt: String) async -> String? {
        guard !isCreatingAgent else { return nil }
        agentCreationError = nil
        let prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let provider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !provider.isEmpty else {
            agentCreationError = "Select a provider and enter a task."
            return nil
        }
        guard let workspace = workspaces.first(where: { $0.id == workspaceId }) else {
            agentCreationError = "Select a workspace from the current host."
            return nil
        }

        let id = UUID().uuidString
        let token = generation
        // The daemon schema requires cwd even when workspaceId supplies placement.
        let request = PaseoWireMessages.Request.createAgent(
            requestID: id, workspaceID: workspaceId, initialPrompt: prompt,
            config: ["provider": .string(provider), "cwd": .string(workspace.cwd)]
        )
        guard let payload = await requestReply(request, id: id, kind: .create),
              generation == token else { return nil }
        guard let agentID = recordCreatedAgent(payload, workspace: workspace.name, provider: provider) else {
            agentCreationError = "The host did not return the new agent ID."
            return nil
        }
        return agentID
    }

    public func openTimeline(agentId: String) {
        guard activeAgentID != agentId else { return }
        activeAgentID = agentId
        resetTimeline()
        updateTimelineSubscription()
    }

    public func closeTimeline(agentId: String) {
        guard activeAgentID == agentId else { return }
        activeAgentID = nil
        resetTimeline()
        updateTimelineSubscription()
    }

    @discardableResult
    public func sendMessage(agentId: String, text: String) async -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        return await send(.sendAgentMessage(
            requestID: UUID().uuidString, agentID: agentId, text: text, messageID: UUID().uuidString
        ))
    }

    @discardableResult
    public func stopAgent(agentId: String) async -> Bool {
        await send(.cancelAgent(requestID: UUID().uuidString, agentID: agentId))
    }

    @discardableResult
    public func respondPermission(
        agentId: String, requestId: String, behavior: PaseoWireMessages.PermissionBehavior
    ) async -> Bool {
        let id = PermissionRequest.ID(agentID: agentId, requestID: requestId)
        guard permissions.contains(where: { $0.id == id }), pendingDecisions.insert(id).inserted else {
            return false
        }
        let token = generation
        let sent = await send(.agentPermissionResponse(agentID: agentId, requestID: requestId, behavior: behavior))
        guard generation == token else { return false }
        pendingDecisions.remove(id)
        if sent { resolvePermission(id) }
        return sent
    }

    private func connect(_ config: HostConfig) {
        host = config
        state = .connecting
        let token = generation
        let session = factory.makeConnection(to: config.relay, clientID: clientID)
        connection = session
        connectionTask = Task { [weak self] in
            do {
                try await session.connect()
                while !Task.isCancelled {
                    let event = try await session.receive()
                    guard let self, self.generation == token else { break }
                    try await self.handle(event, session: session, token: token)
                }
            } catch {
                if !Task.isCancelled {
                    self?.connectionLost(error, token: token)
                }
            }
            await session.close()
        }
    }

    private func handle(
        _ event: PaseoWireMessages.Incoming, session: any PaseoWatchConnection, token: UUID
    ) async throws {
        switch event {
        case .serverInfo(let info) where state == .connecting:
            state = .connected(serverId: info.serverID)
            startHeartbeat(session, token: token)
            let requestID = UUID().uuidString
            agentsRequestID = requestID
            agentChangesDuringFetch = []
            try await session.send(.fetchActiveAgents(requestID: requestID))
            if generation == token, activeAgentID != nil { updateTimelineSubscription() }
        case .pong:
            foregroundProbe?.cancel()
            foregroundProbe = nil
        case .helloRejected(let reason, _):
            let message = switch reason {
            case "password_required": "This host requires a password. Pair again with a new link."
            case "incorrect_password": "The host rejected the password. Pair again with a new link."
            case "incompatible_protocol": "The host and watch use different protocol versions."
            default: "The host rejected this connection."
            }
            fail(message, token: token)
        case .response(.fetchAgents, let payload):
            guard let id = payload["requestId"]?.string else { break }
            if id == agentsRequestID {
                agentsRequestID = nil
                mergeAgentList(payload)
            } else if pendingRequests[id]?.kind == .agents {
                mergeAgentList(payload)
                finishRequest(id, payload: payload)
            }
        case .response(.sendAgentMessage, let payload):
            if payload["accepted"] == .bool(false) || payload["error"]?.string != nil {
                showActionError(payload, fallback: "The agent rejected the message.")
            }
        case .response(.cancelAgent, let payload):
            if payload["error"]?.string != nil {
                showActionError(payload, fallback: "Could not stop the agent.")
            } else if let agent = payload["agent"]?.object {
                upsert(agent, project: nil)
            }
        case .response(.fetchWorkspaces, let payload):
            if let id = payload["requestId"]?.string, pendingRequests[id]?.kind == .load {
                finishRequest(id, payload: payload)
            }
        case .response(.agentCreated, let payload):
            if let id = payload["requestId"]?.string, pendingRequests[id]?.kind == .create {
                finishRequest(id, payload: payload)
            } else {
                _ = recordCreatedAgent(payload)
            }
        case .response(.agentCreateFailed, let payload):
            if let id = payload["requestId"]?.string, pendingRequests[id]?.kind == .create {
                finishRequest(id, error: errorMessage(payload, fallback: "Could not create the agent."))
            }
        case .response(.rpcError, let payload):
            let message = errorMessage(payload, fallback: "The host rejected the request.")
            if let id = payload["requestId"]?.string, pendingRequests[id] != nil {
                finishRequest(id, error: message)
            } else {
                if let id = payload["requestId"]?.string, id == agentsRequestID {
                    agentsRequestID = nil
                    agentChangesDuringFetch = nil
                }
                actionError = message
            }
        case .agentUpdate(.upsert(let agent, let project)):
            upsert(agent, project: project)
        case .agentUpdate(.remove(let id)):
            agentChangesDuringFetch?.insert(id)
            agentEntries.removeAll { $0.id == id }
            permissions.removeAll { $0.id.agentID == id }
        case .response(.fetchTimeline, let payload)
            where activeAgentID != nil && payload["agentId"]?.string == activeAgentID &&
                  payload["requestId"]?.string == timelineRequestID:
            timelineRequestID = nil
            if payload["error"]?.string != nil {
                actionError = "Could not load recent messages."
            } else {
                timeline.applyPage(payload)
                messages = timeline.messages
            }
        case .agentStream(let payload) where activeAgentID != nil && payload["agentId"]?.string == activeAgentID:
            timeline.applyStream(payload)
            messages = timeline.messages
        case .agentPermissionRequest(let payload):
            if let id = payload["agentId"]?.string, let request = payload["request"]?.object {
                enqueuePermission(request, agentID: id)
            }
        case .agentPermissionResolved(let payload):
            if let id = payload["agentId"]?.string, let requestID = payload["requestId"]?.string {
                resolvePermission(.init(agentID: id, requestID: requestID))
            }
        default: break
        }
    }

    private func startHeartbeat(_ session: any PaseoWatchConnection, token: UUID) {
        let interval = heartbeatInterval
        heartbeatTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: interval)
                    guard self?.generation == token, self?.isConnected == true else { return }
                    try await session.ping()
                }
            } catch {
                if !Task.isCancelled { self?.connectionLost(error, token: token) }
            }
        }
    }

    private func updateTimelineSubscription() {
        if let gateway {
            startGatewayTimeline(gateway)
            return
        }
        guard isConnected, let session = connection else { return }
        let selected = activeAgentID
        let selection = timelineSelection
        let token = generation
        let previous = timelineTask
        timelineTask = Task { [weak self] in
            await previous?.value
            guard let self, self.generation == token, self.timelineSelection == selection,
                  !Task.isCancelled else { return }
            do {
                // Subscribe first so live updates can fill the gap while the tail is fetched.
                try await session.send(.setTimelineSubscription(
                    requestID: UUID().uuidString, agentIDs: selected.map { [$0] } ?? []
                ))
                guard let selected, self.timelineSelection == selection,
                      self.generation == token, !Task.isCancelled else { return }
                let requestID = UUID().uuidString
                self.timelineRequestID = requestID
                try await session.send(.fetchTimeline(requestID: requestID, agentID: selected, limit: 60, wholeTurns: true))
            } catch {
                if self.generation == token, self.timelineSelection == selection {
                    self.actionError = "Could not update the chat subscription."
                }
            }
        }
    }

    private func resetTimeline() {
        timelineRequestID = nil
        timelineSelection = UUID()
        timeline = WatchTimeline()
        messages = []
    }

    private func mergeAgentList(_ payload: Object) {
        let changed = agentChangesDuringFetch ?? []
        agentChangesDuringFetch = nil
        for entry in (payload["entries"]?.array ?? []).compactMap(\.object) {
            guard let snapshot = entry["agent"]?.object,
                  let id = snapshot["id"]?.string, !changed.contains(id) else { continue }
            upsert(snapshot, project: entry["project"]?.object, fromList: true)
        }
    }

    private func recordCreatedAgent(_ payload: Object, workspace: String? = nil, provider: String? = nil) -> String? {
        var snapshot = payload["agent"]?.object ?? [:]
        guard let id = payload["agentId"]?.string ?? snapshot["id"]?.string, !id.isEmpty else { return nil }
        // The daemon may stream a newer snapshot before it acknowledges creation.
        if !agentEntries.contains(where: { $0.id == id }) {
            snapshot["id"] = .string(id)
            if snapshot["provider"] == nil, let provider { snapshot["provider"] = .string(provider) }
            let project = workspace.map { ["workspaceName": PaseoWireMessages.Value.string($0)] }
            upsert(snapshot, project: project, defaultActivity: Date())
        }
        return id
    }

    private func upsert(
        _ snapshot: Object, project: Object?, fromList: Bool = false, defaultActivity: Date? = nil
    ) {
        guard let id = snapshot["id"]?.string else { return }
        let index = agentEntries.firstIndex { $0.id == id }
        let previous = index.map { agentEntries[$0] }
        let workspace = project?["workspaceName"]?.string ?? project?["projectName"]?.string ??
            previous?.workspace ?? snapshot["cwd"]?.string?.split(separator: "/").last.map(String.init)
        let activity = ["updatedAt", "lastUserMessageAt", "createdAt"].map { snapshot[$0]?.string }
            .compactMap { $0 }
            .compactMap { timestamp in
                (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(timestamp)) ??
                    (try? Date.ISO8601FormatStyle().parse(timestamp))
            }
            .max()
        if fromList, let activity, let previousActivity = previous?.activityAt, activity < previousActivity {
            return
        }
        if !fromList { agentChangesDuringFetch?.insert(id) }
        let agent = AgentSummary(
            id: id, title: snapshot["title"]?.string ?? snapshot["provider"]?.string ?? "Agent",
            status: snapshot["status"]?.string ?? "unknown", workspace: workspace,
            provider: snapshot["provider"]?.string ?? previous?.provider,
            activityAt: activity ?? previous?.activityAt ?? defaultActivity
        )
        if let index { agentEntries[index] = agent } else { agentEntries.append(agent) }
        if let requests = snapshot["pendingPermissions"]?.array {
            let values = requests.compactMap(\.object)
            let ids = Set(values.compactMap { $0["id"]?.string })
            permissions.removeAll { $0.id.agentID == id && !ids.contains($0.id.requestID) }
            for request in values { enqueuePermission(request, agentID: id) }
        }
    }

    private func enqueuePermission(_ request: PaseoWireMessages.Object, agentID: String) {
        guard let requestID = request["id"]?.string else { return }
        let id = PermissionRequest.ID(agentID: agentID, requestID: requestID)
        guard !resolvedPermissions.contains(id), !permissions.contains(where: { $0.id == id }) else { return }
        let tool = request["name"]?.string ?? "Tool"
        permissions.append(.init(
            id: id, tool: WatchTimeline.summary(tool, limit: 80),
            title: WatchTimeline.summary(request["title"]?.string ?? tool, limit: 120),
            prompt: request["description"]?.string.map { WatchTimeline.summary($0, limit: 300) }
        ))
    }

    private func resolvePermission(_ id: PermissionRequest.ID) {
        resolvedPermissions.insert(id)
        permissions.removeAll { $0.id == id }
    }

    private func requestReply(
        _ request: PaseoWireMessages.Request, id: String, kind: RequestKind
    ) async -> Object? {
        guard !Task.isCancelled else { return nil }
        if let gateway { return await gatewayReply(gateway, request, kind: kind) }
        guard isConnected, let connection else {
            setRequestError("Connect to Relay first.", kind: kind)
            return nil
        }
        switch kind {
        case .agents:
            isRefreshingAgents = true
            agentChangesDuringFetch = []
        case .load: isLoadingWorkspaces = true
        case .create: isCreatingAgent = true
        }
        let timeout = workspaceRequestTimeout
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                let sendTask = Task { [weak self] in
                    guard !Task.isCancelled else { return }
                    do {
                        try await connection.send(request)
                    } catch {
                        self?.finishRequest(id, error: "Could not send the request.")
                    }
                }
                let timeoutTask = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) }
                    catch { return }
                    let message = switch kind {
                    case .agents: "The agent list request timed out. Try again."
                    case .load: "The workspace list request timed out. Try again."
                    case .create: "The host did not confirm creation. Check the agent list before trying again."
                    }
                    self?.finishRequest(id, error: message)
                }
                pendingRequests[id] = PendingRequest(
                    kind: kind, waiter: waiter, sendTask: sendTask, timeoutTask: timeoutTask
                )
            }
        } onCancel: {
            Task { @MainActor in self.finishRequest(id) }
        }
    }

    private func finishRequest(_ id: String, payload: Object? = nil, error: String? = nil) {
        guard let pending = pendingRequests.removeValue(forKey: id) else { return }
        pending.sendTask.cancel()
        pending.timeoutTask.cancel()
        switch pending.kind {
        case .agents:
            isRefreshingAgents = false
            agentChangesDuringFetch = nil
        case .load: isLoadingWorkspaces = false
        case .create: isCreatingAgent = false
        }
        if let error { setRequestError(error, kind: pending.kind) }
        pending.waiter.resume(returning: payload)
    }

    private func setRequestError(_ error: String, kind: RequestKind) {
        switch kind {
        case .agents: actionError = error
        case .load: workspaceError = error
        case .create: agentCreationError = error
        }
    }

    private func send(_ request: PaseoWireMessages.Request) async -> Bool {
        if let gateway { return await sendGateway(gateway, request) }
        guard isConnected, let connection else {
            actionError = "Connect to Relay first."
            return false
        }
        let token = generation
        do {
            try await connection.send(request)
            return generation == token
        } catch {
            if generation == token { actionError = "Could not send the request." }
            return false
        }
    }

    private func showActionError(_ payload: PaseoWireMessages.Object, fallback: String) {
        actionError = errorMessage(payload, fallback: fallback)
    }

    private func errorMessage(_ payload: Object, fallback: String) -> String {
        let reason = payload["error"]?.string.map { WatchTimeline.summary($0, limit: 300) }
        return reason.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
    }

    private func refreshGatewayInBackground() {
        guard gatewayConnectTask == nil, let gateway else { return }
        let token = generation
        gatewayConnectTask = Task { [weak self] in
            await self?.refreshGateway(gateway)
            guard let self, self.generation == token else { return }
            self.gatewayConnectTask = nil
        }
    }

    private func refreshGateway(_ gateway: any GatewayClient) async {
        guard !gatewayLoadingSnapshot else { return }
        gatewayLoadingSnapshot = true
        let token = generation
        defer { if generation == token { gatewayLoadingSnapshot = false } }
        do {
            let snapshot = try await gateway.request(.snapshot)
            guard generation == token, !Task.isCancelled else { return }
            guard snapshot["connected"] == .bool(true), let serverID = snapshot["serverId"]?.string else {
                state = .failed(message: "HTTPS Gateway is online. The Paseo daemon is offline.")
                return
            }
            guard let entries = snapshot["agents"]?.array, let requests = snapshot["permissions"]?.array else {
                throw GatewayHTTPClient.ClientError.invalidResponse
            }
            let reopening = !isConnected
            agentEntries = []
            permissions = []
            mergeAgentList(["entries": .array(entries)])
            for payload in requests.compactMap(\.object) {
                if let id = payload["agentId"]?.string, let request = payload["request"]?.object {
                    enqueuePermission(request, agentID: id)
                }
            }
            state = .connected(serverId: serverID)
            scheduleGatewayPolling(gateway, token: token)
            if let id = activeAgentID, timelineTask == nil,
               reopening || agentEntries.contains(where: { $0.id == id && $0.isRunning }) {
                startGatewayTimeline(gateway)
            }
        } catch {
            guard generation == token, !Task.isCancelled else { return }
            state = .failed(message: gatewayError(error))
        }
    }

    private func scheduleGatewayPolling(_ gateway: any GatewayClient, token: UUID) {
        guard gatewaySnapshotTask == nil, agentEntries.contains(where: \.isRunning) else { return }
        gatewaySnapshotTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { break }
                guard let self, self.generation == token, self.isConnected,
                      self.agentEntries.contains(where: \.isRunning) else { break }
                await self.refreshGateway(gateway)
            }
            if self?.generation == token { self?.gatewaySnapshotTask = nil }
        }
    }

    private func startGatewayTimeline(_ gateway: any GatewayClient) {
        timelineTask?.cancel()
        timelineTask = nil
        guard let id = activeAgentID else { return }
        let token = generation
        let selection = timelineSelection
        timelineTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let page = try await gateway.request(.timeline(agentId: id))
                    guard let self, self.generation == token, self.timelineSelection == selection,
                          !Task.isCancelled else { return }
                    guard page["agentId"]?.string == id, page["entries"]?.array != nil else {
                        throw GatewayHTTPClient.ClientError.invalidResponse
                    }
                    self.timeline.applyPage(page)
                    self.messages = self.timeline.messages
                    let running = page["status"]?.string.map { $0 == "running" }
                        ?? self.agentEntries.contains { $0.id == id && $0.isRunning }
                    if !running { break }
                    try await Task.sleep(for: .seconds(2))
                } catch {
                    if !Task.isCancelled, let self, self.generation == token,
                       self.timelineSelection == selection { self.actionError = self.gatewayError(error) }
                    break
                }
            }
            if let self, self.generation == token, self.timelineSelection == selection, !Task.isCancelled {
                self.timelineTask = nil
            }
        }
    }

    private func gatewayReply(
        _ gateway: any GatewayClient, _ request: PaseoWireMessages.Request, kind: RequestKind
    ) async -> Object? {
        guard isConnected else {
            setRequestError("HTTPS Gateway is offline.", kind: kind)
            return nil
        }
        let operation: GatewayRequest
        switch request {
        case .fetchWorkspaces:
            operation = .workspaces
            isLoadingWorkspaces = true
        case .createAgent(_, let id, let prompt, let config):
            guard let cwd = config["cwd"]?.string, let provider = config["provider"]?.string else { return nil }
            operation = .create(workspaceId: id, cwd: cwd, provider: provider, prompt: prompt)
            isCreatingAgent = true
        default: return nil
        }
        let token = generation
        defer {
            if generation == token {
                if kind == .load { isLoadingWorkspaces = false }
                if kind == .create { isCreatingAgent = false }
            }
        }
        do {
            var result = try await gateway.request(operation)
            guard generation == token, !Task.isCancelled else { return nil }
            if case .workspaces = operation { result["entries"] = result["workspaces"] }
            if case .create = operation {
                // The new agent may already be running by the time the POST returns.
                refreshGatewayInBackground()
            }
            return result
        } catch {
            if generation == token, !Task.isCancelled { setRequestError(gatewayError(error), kind: kind) }
            return nil
        }
    }

    private func sendGateway(_ gateway: any GatewayClient, _ request: PaseoWireMessages.Request) async -> Bool {
        guard isConnected else {
            actionError = "HTTPS Gateway is offline."
            return false
        }
        let operation: GatewayRequest
        switch request {
        case .sendAgentMessage(_, let id, let text, let message):
            operation = .message(agentId: id, text: text, messageId: message)
        case .cancelAgent(_, let id): operation = .cancel(agentId: id)
        case .agentPermissionResponse(let id, let requestID, let behavior, _):
            operation = .permission(requestId: requestID, agentId: id, behavior: behavior)
        default: return false
        }
        let token = generation
        do {
            _ = try await gateway.request(operation)
            guard generation == token, !Task.isCancelled else { return false }
            refreshGatewayInBackground()
            if activeAgentID != nil { startGatewayTimeline(gateway) }
            return true
        } catch {
            if generation == token, !Task.isCancelled { actionError = gatewayError(error) }
            return false
        }
    }

    private func gatewayError(_ error: any Error) -> String {
        (error as? GatewayHTTPClient.ClientError)?.errorDescription ?? "HTTPS Gateway request failed."
    }

    private func connectionLost(_ error: any Error, token: UUID) {
        guard generation == token else { return }
        let endpoint = RelayConnectionDiagnostic.authority(host?.relay.webSocketURL)
        let details = endpoint + " · " + RelayConnectionDiagnostic.describe(error)
        RelayConnectionDiagnostic.logger.error("Relay connection ended · \(details, privacy: .public)")
        if foregroundProbe != nil {
            reconnect()
        } else {
            fail("Relay connection ended. Try reconnecting.\n" + details, token: token)
        }
    }

    private func fail(_ message: String, token: UUID) {
        guard generation == token else { return }
        disconnect()
        state = .failed(message: message)
    }
}
