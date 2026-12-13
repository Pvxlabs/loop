import Foundation
import LoopCore
import Observation

/// Central state store for `LoopRemote` (iOS).
/// Connects exclusively to the paired Tailnet Hub (`p620` Tailscale Serve HTTPS) via `RemoteHubClient`.
@MainActor
@Observable
public final class RemoteHubStore {
    public enum ConnectionState: Equatable {
        case unpaired
        case demo
        case connecting
        case connected
        case degraded(String)
    }

    private static let endpointDefaultsKey = "loop.remote.hubEndpoint.v1"
    private static let inboxReadDefaultsKey = "loop.remote.inboxReadRefs.v1"
    private static let inboxUnreadDefaultsKey = "loop.remote.inboxUnreadRefs.v1"
    private static let inboxDismissedDefaultsKey = "loop.remote.inboxDismissedRefs.v1"
    private static let inboxShowReadDefaultsKey = "loop.remote.inboxShowRead.v1"

    public var hubEndpoint: String
    public var connectionState: ConnectionState = .unpaired
    public var selectedNode: String = "all"
    public var nodesSnapshot: RemoteNodesSnapshot?
    public var activeTasks: [ObservedTask] = []
    public var recentTasks: [ObservedTask] = []
    public var lastSyncedAt: Date?
    public var lastActionError: String?
    public var isRefreshing: Bool = false

    // Linear-style Inbox read / unread / dismissed state (persisted locally)
    public var inboxReadRefs: Set<String>
    public var inboxUnreadRefs: Set<String>
    public var inboxDismissedRefs: Set<String>
    public var showReadInInbox: Bool {
        didSet {
            UserDefaults.standard.set(showReadInInbox, forKey: Self.inboxShowReadDefaultsKey)
        }
    }

    private var client: RemoteHubClient?
    private var pollTask: Task<Void, Never>?

    public init(defaultEndpoint: String? = nil) {
        let defaults = UserDefaults.standard
        let saved = defaults.string(forKey: Self.endpointDefaultsKey)
        self.hubEndpoint = defaultEndpoint ?? saved ?? ""
        self.inboxReadRefs = Set(defaults.stringArray(forKey: Self.inboxReadDefaultsKey) ?? [])
        self.inboxUnreadRefs = Set(defaults.stringArray(forKey: Self.inboxUnreadDefaultsKey) ?? [])
        self.inboxDismissedRefs = Set(defaults.stringArray(forKey: Self.inboxDismissedDefaultsKey) ?? [])
        if defaults.object(forKey: Self.inboxShowReadDefaultsKey) != nil {
            self.showReadInInbox = defaults.bool(forKey: Self.inboxShowReadDefaultsKey)
        } else {
            self.showReadInInbox = true
        }
        if !self.hubEndpoint.isEmpty,
           let url = URL(string: self.hubEndpoint),
           let token = try? RemoteKeychainStore.readToken(),
           let created = try? RemoteHubClient(baseURL: url, bearerToken: token) {
            self.client = created
            self.connectionState = .connecting
        }
    }

    public var isDemoMode: Bool { connectionState == .demo }

    public var isPaired: Bool { client != nil || isDemoMode }

    /// Deduplicated combined task list, filtered by `selectedNode` and sorted with attention-needed tasks first.
    public var filteredTasks: [ObservedTask] {
        var byRef: [String: ObservedTask] = [:]
        for task in recentTasks { byRef[task.taskRef] = task }
        for task in activeTasks { byRef[task.taskRef] = task }

        let matching = byRef.values.filter { task in
            selectedNode == "all" || task.normalizedNodeID == selectedNode
        }
        return matching.sorted { lhs, rhs in
            let lWait = lhs.remoteStatus == .waitingInput
            let rWait = rhs.remoteStatus == .waitingInput
            if lWait != rWait { return lWait }
            let lLive = lhs.remoteStatus.isLive
            let rLive = rhs.remoteStatus.isLive
            if lLive != rLive { return lLive }
            return (lhs.remoteUpdatedDate ?? .distantPast) > (rhs.remoteUpdatedDate ?? .distantPast)
        }
    }

    public var attentionTasks: [ObservedTask] {
        filteredTasks.filter { $0.remoteStatus.needsAttention }
    }

    public var liveTasks: [ObservedTask] {
        filteredTasks.filter { $0.remoteStatus == .running }
    }

    public var completedTasks: [ObservedTask] {
        filteredTasks.filter { !$0.remoteStatus.needsAttention && $0.remoteStatus != .running }
    }

    // MARK: - Inbox Read / Unread / Dismiss State

    public func isInboxUnread(_ task: ObservedTask) -> Bool {
        if inboxUnreadRefs.contains(task.taskRef) { return true }
        if inboxReadRefs.contains(task.taskRef) { return false }
        return task.remoteStatus.needsAttention || task.remoteStatus == .running
    }

    public var inboxTasks: [ObservedTask] {
        let base = attentionTasks + liveTasks + Array(completedTasks.prefix(20))
        return base.filter { task in
            guard !inboxDismissedRefs.contains(task.taskRef) else { return false }
            return showReadInInbox || isInboxUnread(task)
        }
    }

    public var inboxUnreadCount: Int {
        let base = attentionTasks + liveTasks + Array(completedTasks.prefix(20))
        return base.filter { !inboxDismissedRefs.contains($0.taskRef) && isInboxUnread($0) }.count
    }

    public func markInboxRead(_ task: ObservedTask) {
        inboxUnreadRefs.remove(task.taskRef)
        inboxReadRefs.insert(task.taskRef)
        persistInboxState()
    }

    public func toggleInboxRead(_ task: ObservedTask) {
        if isInboxUnread(task) {
            inboxUnreadRefs.remove(task.taskRef)
            inboxReadRefs.insert(task.taskRef)
        } else {
            inboxReadRefs.remove(task.taskRef)
            inboxUnreadRefs.insert(task.taskRef)
        }
        persistInboxState()
    }

    public func markAllInboxRead() {
        for task in inboxTasks {
            inboxUnreadRefs.remove(task.taskRef)
            inboxReadRefs.insert(task.taskRef)
        }
        persistInboxState()
    }

    public func dismissFromInbox(_ task: ObservedTask) {
        inboxDismissedRefs.insert(task.taskRef)
        inboxUnreadRefs.remove(task.taskRef)
        persistInboxState()

        if !isDemoMode, !task.remoteStatus.isLive, let client {
            let taskRef = task.taskRef
            let executionRef = task.executionRef
            let title = task.remoteDisplayTitle
            Task {
                try? await client.archiveTask(taskRef: taskRef, executionRef: executionRef, title: title)
            }
        }
    }

    public func restoreDismissedInbox() {
        inboxDismissedRefs.removeAll()
        persistInboxState()
    }

    private func persistInboxState() {
        let defaults = UserDefaults.standard
        defaults.set(Array(inboxReadRefs.prefix(400)), forKey: Self.inboxReadDefaultsKey)
        defaults.set(Array(inboxUnreadRefs.prefix(400)), forKey: Self.inboxUnreadDefaultsKey)
        defaults.set(Array(inboxDismissedRefs.prefix(400)), forKey: Self.inboxDismissedDefaultsKey)
    }

    // MARK: - Pairing & Demo Preview

    public func pair(endpoint: String, token: String) async throws {
        let trimmedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedEndpoint), RemoteEndpointPolicy.validates(url) else {
            throw RemoteClientError.invalidEndpoint
        }
        let cleanToken = RemotePairingPayload.normalizeToken(token)
        let candidate = try RemoteHubClient(baseURL: url, bearerToken: cleanToken)

        connectionState = .connecting
        _ = try await candidate.health()
        let nodes = try await candidate.nodes(node: "all")

        try RemoteKeychainStore.saveToken(cleanToken)
        UserDefaults.standard.set(trimmedEndpoint, forKey: Self.endpointDefaultsKey)

        self.hubEndpoint = trimmedEndpoint
        self.client = candidate
        self.nodesSnapshot = nodes
        self.connectionState = .connected
        self.lastSyncedAt = Date()
        self.lastActionError = nil
        await refreshNow()
        startPolling()
    }

    public func pair(payloadString: String) async throws {
        guard let payload = RemotePairingPayload.parse(payloadString) else {
            throw RemoteClientError.invalidEndpoint
        }
        try await pair(endpoint: payload.endpoint, token: payload.token)
    }

    public func enterDemoMode() {
        stopPolling()
        client = nil
        let sample = RemoteDemoData.initialTasks()
        activeTasks = sample.active
        recentTasks = sample.recent
        nodesSnapshot = RemoteDemoData.nodesSnapshot(activeCount: sample.active.count)
        connectionState = .demo
        lastSyncedAt = Date()
        lastActionError = nil
    }

    public func unpair() {
        stopPolling()
        if !isDemoMode {
            RemoteKeychainStore.deleteToken()
            UserDefaults.standard.removeObject(forKey: Self.endpointDefaultsKey)
            hubEndpoint = ""
        }
        client = nil
        nodesSnapshot = nil
        activeTasks = []
        recentTasks = []
        connectionState = .unpaired
        lastActionError = nil
    }

    // MARK: - Polling & Refresh

    public func startPolling() {
        guard client != nil, pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshNow()
                let hasActive = !self.activeTasks.isEmpty || (self.nodesSnapshot?.totalActiveCount ?? 0) > 0
                let delay = MonitorPollingPolicy.interval(
                    hasActiveTasks: hasActive,
                    lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
                )
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    public func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    public func refreshNow() async {
        if isDemoMode {
            nodesSnapshot = RemoteDemoData.nodesSnapshot(activeCount: activeTasks.count)
            lastSyncedAt = Date()
            return
        }
        guard let client else {
            connectionState = .unpaired
            return
        }
        if isRefreshing { return }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            async let nodesReq = client.nodes(node: "all")
            async let activeReq = client.tasks(active: true, offset: 0)
            async let recentReq = client.tasks(active: false, offset: 0)

            let (nodes, active, recent) = try await (nodesReq, activeReq, recentReq)
            self.nodesSnapshot = nodes
            self.activeTasks = active.items
            self.recentTasks = recent.items
            self.connectionState = .connected
            self.lastSyncedAt = Date()
            self.lastActionError = nil
        } catch {
            self.connectionState = .degraded(error.localizedDescription)
        }
    }

    // MARK: - Task Control

    public func fetchTaskDetail(_ taskRef: String) async throws -> ObservedTask {
        if isDemoMode {
            if let match = (activeTasks + recentTasks).first(where: { $0.taskRef == taskRef }) {
                return match
            }
            throw RemoteClientError.notFound("demo_task_not_found")
        }
        guard let client else { throw RemoteClientError.credentialUnavailable }
        return try await client.task(taskRef)
    }

    public func fetchPane(taskRef: String, lines: Int = 80, node: String? = nil) async throws -> RemotePaneSnapshot {
        if isDemoMode {
            return RemoteDemoData.samplePane(for: taskRef)
        }
        guard let client else { throw RemoteClientError.credentialUnavailable }
        return try await client.pane(taskRef, lines: lines, node: node)
    }

    public func submitTask(_ request: RemoteSubmitTaskRequest) async throws -> RemoteSubmitTaskResponse {
        if isDemoMode {
            let ref = "tsk_demo_\(Int.random(in: 1000...9999))"
            let targetNode = (request.node == nil || request.node == "auto") ? "p620" : request.node!
            let host = targetNode == "p620" ? "workstation-p620" : targetNode
            let title = request.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = (title?.isEmpty == false) ? title! : String(request.prompt.prefix(48))
            let created = RemoteDemoData.makeTask(
                taskRef: ref,
                title: resolvedTitle,
                host: host,
                provider: request.provider ?? "claude",
                state: "ACTIVE",
                stage: "RUNNING",
                activity: "Dispatched to \(targetNode) — starting execution",
                updatedAt: Date(),
                progressPercent: 12
            )
            activeTasks.insert(created, at: 0)
            nodesSnapshot = RemoteDemoData.nodesSnapshot(activeCount: activeTasks.count)
            lastSyncedAt = Date()
            return RemoteSubmitTaskResponse(
                taskRef: ref,
                state: "ACTIVE",
                node: targetNode,
                host: host,
                workspace: request.workspace,
                provider: request.provider,
                model: request.model,
                tmuxSession: "loop-\(ref)"
            )
        }
        guard let client else { throw RemoteClientError.credentialUnavailable }
        let response = try await client.submitTask(request)
        await refreshNow()
        return response
    }

    public func sendInput(taskRef: String, input: String, node: String? = nil) async throws -> RemoteSendInputResponse {
        if isDemoMode {
            if let idx = activeTasks.firstIndex(where: { $0.taskRef == taskRef }) {
                let current = activeTasks[idx]
                activeTasks[idx] = RemoteDemoData.makeTask(
                    taskRef: current.taskRef,
                    title: current.remoteDisplayTitle,
                    host: current.host ?? current.normalizedNodeID,
                    provider: current.routing.provider.identifier ?? "claude",
                    state: "ACTIVE",
                    stage: "RUNNING",
                    activity: "Resumed with operator input: \(input)",
                    updatedAt: Date(),
                    progressPercent: max(current.progressPercent ?? 50, 82)
                )
                lastSyncedAt = Date()
            }
            return RemoteSendInputResponse(
                taskRef: taskRef,
                sent: true,
                state: "ACTIVE",
                stage: "RUNNING",
                node: node ?? "p620"
            )
        }
        guard let client else { throw RemoteClientError.credentialUnavailable }
        let response = try await client.sendInput(taskRef: taskRef, input: input, node: node, approved: true)
        await refreshNow()
        return response
    }

    public func cancelTask(taskRef: String, node: String? = nil) async throws -> RemoteCancelTaskResponse {
        if isDemoMode {
            if let idx = activeTasks.firstIndex(where: { $0.taskRef == taskRef }) {
                let current = activeTasks.remove(at: idx)
                let cancelled = RemoteDemoData.makeTask(
                    taskRef: current.taskRef,
                    title: current.remoteDisplayTitle,
                    host: current.host ?? current.normalizedNodeID,
                    provider: current.routing.provider.identifier ?? "claude",
                    state: "CANCELLED",
                    stage: "CANCELLED",
                    activity: "Cancelled by operator",
                    updatedAt: Date(),
                    progressPercent: current.progressPercent,
                    summary: "Cancelled remotely from LoopRemote."
                )
                recentTasks.insert(cancelled, at: 0)
                nodesSnapshot = RemoteDemoData.nodesSnapshot(activeCount: activeTasks.count)
                lastSyncedAt = Date()
            }
            return RemoteCancelTaskResponse(
                taskRef: taskRef,
                state: "CANCELLED",
                cancelRequested: true,
                node: node ?? "p620"
            )
        }
        guard let client else { throw RemoteClientError.credentialUnavailable }
        let response = try await client.cancelTask(taskRef: taskRef, node: node, approved: true)
        await refreshNow()
        return response
    }
}
