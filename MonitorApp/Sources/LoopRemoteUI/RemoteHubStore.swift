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
        case connecting
        case connected
        case degraded(String)
    }

    private static let endpointDefaultsKey = "loop.remote.hubEndpoint.v1"

    public var hubEndpoint: String
    public var connectionState: ConnectionState = .unpaired
    public var selectedNode: String = "all"
    public var nodesSnapshot: RemoteNodesSnapshot?
    public var activeTasks: [ObservedTask] = []
    public var recentTasks: [ObservedTask] = []
    public var lastSyncedAt: Date?
    public var lastActionError: String?
    public var isRefreshing: Bool = false

    private var client: RemoteHubClient?
    private var pollTask: Task<Void, Never>?

    public init(defaultEndpoint: String? = nil) {
        let saved = UserDefaults.standard.string(forKey: Self.endpointDefaultsKey)
        self.hubEndpoint = defaultEndpoint ?? saved ?? ""
        if !self.hubEndpoint.isEmpty,
           let url = URL(string: self.hubEndpoint),
           let token = try? RemoteKeychainStore.readToken(),
           let created = try? RemoteHubClient(baseURL: url, bearerToken: token) {
            self.client = created
            self.connectionState = .connecting
        }
    }

    public var isPaired: Bool { client != nil }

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

    // MARK: - Pairing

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

    public func unpair() {
        stopPolling()
        RemoteKeychainStore.deleteToken()
        UserDefaults.standard.removeObject(forKey: Self.endpointDefaultsKey)
        client = nil
        hubEndpoint = ""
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
        guard let client else { throw RemoteClientError.credentialUnavailable }
        return try await client.task(taskRef)
    }

    public func fetchPane(taskRef: String, lines: Int = 80, node: String? = nil) async throws -> RemotePaneSnapshot {
        guard let client else { throw RemoteClientError.credentialUnavailable }
        return try await client.pane(taskRef, lines: lines, node: node)
    }

    public func submitTask(_ request: RemoteSubmitTaskRequest) async throws -> RemoteSubmitTaskResponse {
        guard let client else { throw RemoteClientError.credentialUnavailable }
        let response = try await client.submitTask(request)
        await refreshNow()
        return response
    }

    public func sendInput(taskRef: String, input: String, node: String? = nil) async throws -> RemoteSendInputResponse {
        guard let client else { throw RemoteClientError.credentialUnavailable }
        let response = try await client.sendInput(taskRef: taskRef, input: input, node: node, approved: true)
        await refreshNow()
        return response
    }

    public func cancelTask(taskRef: String, node: String? = nil) async throws -> RemoteCancelTaskResponse {
        guard let client else { throw RemoteClientError.credentialUnavailable }
        let response = try await client.cancelTask(taskRef: taskRef, node: node, approved: true)
        await refreshNow()
        return response
    }
}
