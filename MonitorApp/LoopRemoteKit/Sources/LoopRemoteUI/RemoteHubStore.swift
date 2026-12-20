import Foundation
import LoopCore
import Observation

/// Central state store for `LoopRemote` (iOS).
/// Synchronizes `/v1/archives` 1-to-1 with Loop macOS, collapses multi-turn conversation threads,
/// and provides live SSE/HTTP execution activity streams.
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

    private struct ConversationThread {
        let id: String
        let turns: [ObservedTask]

        var latestTurn: ObservedTask {
            if let live = turns.last(where: \.isRemoteLiveTurn) { return live }
            return turns.last!
        }
    }

    private static let endpointDefaultsKey = "loop.remote.hubEndpoint.v1"
    private static let inboxReadDefaultsKey = "loop.remote.inboxReadRefs.v1"
    private static let inboxUnreadDefaultsKey = "loop.remote.inboxUnreadRefs.v1"
    private static let inboxDismissedDefaultsKey = "loop.remote.inboxDismissedRefs.v1"
    private static let inboxShowReadDefaultsKey = "loop.remote.inboxShowHandled.v2"
    private static let localArchivesDefaultsKey = "loop.remote.localArchiveRefs.v1"

    public var hubEndpoint: String
    public var connectionState: ConnectionState = .unpaired
    public var selectedNode: String = "all"
    public var nodesSnapshot: RemoteNodesSnapshot?
    public var activeTasks: [ObservedTask] = []
    public var recentTasks: [ObservedTask] = []
    public var optimisticTasks: [ObservedTask] = []
    public var remoteArchives: [RemoteArchiveEntry] = []
    public var localArchivedRefs: Set<String>
    public var showArchivedInTasks: Bool = false
    public var lastSyncedAt: Date?
    public var lastActionError: String?
    public var isRefreshing: Bool = false

    // Notifications (local + foreground Liquid Glass banner)
    public let notifications = RemoteNotificationManager()

    // Proactive Cruise & Memory Capsules
    public var capsules: [MemoryCapsule] = MemoryCapsule.builtinDefaults
    public var cruiseConfig: CruiseConfig = .defaultConfig
    public var cruiseProposals: [CruiseProposal] = []
    public var cruiseLastRuns: [String: CruiseRunStatus] = [:]
    public var isCruiseRunning: Bool = false
    public var cruiseError: String?
    private var cruiseMutationInFlight: Bool = false

    private var optimisticPromptByRef: [String: String] = [:]
    private var resolvedTempRefMap: [String: String] = [:]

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
        self.localArchivedRefs = Set(defaults.stringArray(forKey: Self.localArchivesDefaultsKey) ?? [])
        if defaults.object(forKey: Self.inboxShowReadDefaultsKey) != nil {
            self.showReadInInbox = defaults.bool(forKey: Self.inboxShowReadDefaultsKey)
        } else {
            self.showReadInInbox = false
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

    public var pendingCruiseProposals: [CruiseProposal] {
        cruiseProposals.filter { $0.status.lowercased() == "pending" }
    }

    public var isCruiseActive: Bool {
        cruiseConfig.autoIdleEnabled || isCruiseRunning
    }

    // MARK: - Archive Predicates & Multi-Turn Thread Collapsing (matches macOS MonitorStore)

    private var archivedIndex: (wildcardRefs: Set<String>, exactKeys: Set<String>) {
        var wildcards = localArchivedRefs
        var exact = Set<String>()
        for item in remoteArchives {
            if let exec = item.executionRef, !exec.isEmpty {
                exact.insert("\(item.taskRef)\u{1F}\(exec)")
                wildcards.insert(item.taskRef)
            } else {
                wildcards.insert(item.taskRef)
            }
        }
        return (wildcards, exact)
    }

    public func isArchived(_ task: ObservedTask) -> Bool {
        if task.isRemoteLiveTurn { return false }
        let idx = archivedIndex
        if idx.wildcardRefs.contains(task.taskRef) { return true }
        if let exec = task.executionRef, !exec.isEmpty {
            return idx.exactKeys.contains("\(task.taskRef)\u{1F}\(exec)")
        }
        return false
    }

    private func collapsedThreads(includeArchived: Bool) -> [ConversationThread] {
        var byRef: [String: ObservedTask] = [:]
        for row in recentTasks {
            byRef[row.taskRef] = row
        }
        for row in activeTasks {
            if let existing = byRef[row.taskRef] {
                if row.isRemoteLiveTurn != existing.isRemoteLiveTurn {
                    if row.isRemoteLiveTurn { byRef[row.taskRef] = row }
                } else if (row.remoteUpdatedDate ?? .distantPast) >= (existing.remoteUpdatedDate ?? .distantPast) {
                    byRef[row.taskRef] = row
                }
            } else {
                byRef[row.taskRef] = row
            }
        }
        for row in optimisticTasks where byRef[row.taskRef] == nil {
            byRef[row.taskRef] = row
        }

        let visiblePool = byRef.values.filter { includeArchived || !isArchived($0) }
        guard !visiblePool.isEmpty else { return [] }

        var singleThreads: [ConversationThread] = []
        var managed: [ObservedTask] = []
        var indexByRef: [String: Int] = [:]

        for task in visiblePool {
            let isExternal = task.executionMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "external"
            if isExternal || task.observationId != nil {
                singleThreads.append(ConversationThread(id: "ext:\(task.taskRef):\(task.executionRef ?? "")", turns: [task]))
            } else {
                indexByRef[task.taskRef] = managed.count
                managed.append(task)
            }
        }

        var parent = Array(0..<managed.count)
        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { r = parent[r] }
            var cur = x
            while cur != r {
                let next = parent[cur]
                parent[cur] = r
                cur = next
            }
            return r
        }
        func unite(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[rb] = ra }
        }

        var firstByTmux: [String: Int] = [:]
        for (idx, task) in managed.enumerated() {
            if let session = task.tmuxSession?.trimmingCharacters(in: .whitespacesAndNewlines),
               !session.isEmpty {
                let key = "\(task.normalizedNodeID)::\(session)"
                if let first = firstByTmux[key] {
                    unite(first, idx)
                } else {
                    firstByTmux[key] = idx
                }
            }
        }

        for (idx, task) in managed.enumerated() {
            if let parentRef = task.parentTaskId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !parentRef.isEmpty,
               let parentIdx = indexByRef[parentRef] {
                unite(parentIdx, idx)
            }
        }

        var groups: [Int: [ObservedTask]] = [:]
        for (idx, task) in managed.enumerated() {
            groups[find(idx), default: []].append(task)
        }

        var threads = singleThreads
        for (_, group) in groups {
            let sorted = group.sorted { lhs, rhs in
                if rhs.parentTaskId == lhs.taskRef { return true }
                if lhs.parentTaskId == rhs.taskRef { return false }
                let lDate = TimestampParser.date(from: lhs.timestamps.createdAt) ?? lhs.remoteUpdatedDate ?? .distantPast
                let rDate = TimestampParser.date(from: rhs.timestamps.createdAt) ?? rhs.remoteUpdatedDate ?? .distantPast
                if lDate != rDate { return lDate < rDate }
                return lhs.taskRef < rhs.taskRef
            }
            guard let root = sorted.first else { continue }
            threads.append(ConversationThread(id: "thr:\(root.taskRef)", turns: sorted))
        }
        return threads
    }

    public func conversationTurns(for task: ObservedTask, includeArchived: Bool = true) -> [ObservedTask] {
        let threads = collapsedThreads(includeArchived: includeArchived)
        if let match = threads.first(where: { $0.turns.contains(where: { $0.taskRef == task.taskRef }) }) {
            return match.turns
        }
        return [task]
    }

    public func threadTitle(for task: ObservedTask) -> String {
        let turns = conversationTurns(for: task, includeArchived: true)
        if let root = turns.first {
            return root.remoteDisplayTitle
        }
        return task.remoteDisplayTitle
    }

    public func liveSnapshot(for taskRef: String) -> ObservedTask? {
        let lookupRef = resolvedTempRefMap[taskRef] ?? taskRef
        if let active = activeTasks.first(where: { $0.taskRef == lookupRef }) {
            return active
        }
        if let recent = recentTasks.first(where: { $0.taskRef == lookupRef }) {
            return recent
        }
        return optimisticTasks.first(where: { $0.taskRef == lookupRef || $0.taskRef == taskRef })
    }

    public func optimisticPrompt(for taskRef: String) -> String? {
        if let direct = optimisticPromptByRef[taskRef] { return direct }
        if let mapped = resolvedTempRefMap[taskRef] { return optimisticPromptByRef[mapped] }
        return nil
    }

    public func resolvedTaskRef(for taskRef: String) -> String {
        resolvedTempRefMap[taskRef] ?? taskRef
    }

    public var filteredTasks: [ObservedTask] {
        let threads = collapsedThreads(includeArchived: showArchivedInTasks)
        let representatives = threads.map(\.latestTurn).filter { task in
            selectedNode == "all" || task.normalizedNodeID == selectedNode
        }
        return representatives.sorted { lhs, rhs in
            let lWait = lhs.remoteStatus == .waitingInput
            let rWait = rhs.remoteStatus == .waitingInput
            if lWait != rWait { return lWait }
            let lLive = lhs.remoteStatus.isLive
            let rLive = rhs.remoteStatus.isLive
            if lLive != rLive { return lLive }
            return (lhs.remoteUpdatedDate ?? .distantPast) > (rhs.remoteUpdatedDate ?? .distantPast)
        }
    }

    public var runtimeTasks: [ObservedTask] {
        filteredTasks.filter { !isArchived($0) && ($0.remoteStatus.needsAttention || $0.remoteStatus.isLive) }
    }

    public var recentCompletedTasks: [ObservedTask] {
        filteredTasks.filter { !isArchived($0) && !$0.remoteStatus.needsAttention && !$0.remoteStatus.isLive }
    }

    public var attentionTasks: [ObservedTask] {
        filteredTasks.filter { !isArchived($0) && $0.remoteStatus.needsAttention }
    }

    public var liveTasks: [ObservedTask] {
        filteredTasks.filter { $0.remoteStatus == .running }
    }

    public var completedTasks: [ObservedTask] {
        recentCompletedTasks
    }

    public var archivedTasksForNode: [ObservedTask] {
        let threads = collapsedThreads(includeArchived: true)
        return threads.map(\.latestTurn)
            .filter { isArchived($0) && (selectedNode == "all" || $0.normalizedNodeID == selectedNode) }
            .sorted { ($0.remoteUpdatedDate ?? .distantPast) > ($1.remoteUpdatedDate ?? .distantPast) }
    }

    // MARK: - Unified Archive / Unarchive (Synced with Loop macOS)

    public func archiveTask(_ task: ObservedTask) {
        let turns = conversationTurns(for: task, includeArchived: true).filter(\.canRemoteArchive)
        guard !turns.isEmpty else { return }

        let iso = ISO8601DateFormatter().string(from: Date())
        let title = threadTitle(for: task)
        var entries: [RemoteArchiveEntry] = []
        for turn in turns {
            localArchivedRefs.insert(turn.taskRef)
            inboxDismissedRefs.insert(turn.taskRef)
            inboxUnreadRefs.remove(turn.taskRef)
            let entry = RemoteArchiveEntry(
                taskRef: turn.taskRef,
                executionRef: turn.executionRef,
                title: title,
                archivedAt: iso
            )
            entries.append(entry)
            if !remoteArchives.contains(where: { $0.taskRef == turn.taskRef }) {
                remoteArchives.insert(entry, at: 0)
            }
        }
        persistLocalArchives()
        persistInboxState()

        if !isDemoMode, let client {
            Task { [weak self] in
                if let page = try? await client.archiveTasks(entries) {
                    self?.remoteArchives = page.items
                }
            }
        }
    }

    public func unarchiveTask(_ task: ObservedTask) {
        let turns = conversationTurns(for: task, includeArchived: true)
        let refs = Set(turns.map(\.taskRef)).union([task.taskRef])
        for ref in refs {
            localArchivedRefs.remove(ref)
            inboxDismissedRefs.remove(ref)
            remoteArchives.removeAll { $0.taskRef == ref }
        }
        persistLocalArchives()
        persistInboxState()

        if !isDemoMode, let client {
            Task { [weak self] in
                var latestPage: ArchiveListPage?
                for ref in refs {
                    if let page = try? await client.unarchiveTask(ref) {
                        latestPage = page
                    }
                }
                if let latestPage {
                    self?.remoteArchives = latestPage.items
                }
            }
        }
    }

    private func persistLocalArchives() {
        UserDefaults.standard.set(Array(localArchivedRefs.prefix(500)), forKey: Self.localArchivesDefaultsKey)
    }

    // MARK: - Inbox Read / Unread / Dismiss State (Unhandled Tasks, Alerts & Cruise Proposals)

    public func isInboxUnread(_ task: ObservedTask) -> Bool {
        if inboxUnreadRefs.contains(task.taskRef) { return true }
        if inboxReadRefs.contains(task.taskRef) { return false }
        // Any unarchived task requiring attention, or completed/failed and not yet handled across devices,
        // starts as unread/unhandled in Inbox.
        switch task.remoteStatus {
        case .waitingInput, .blocked, .completed, .failed:
            return true
        case .running, .cancelled, .unknown:
            return false
        }
    }

    private var unarchivedThreadsForNode: [ObservedTask] {
        collapsedThreads(includeArchived: false)
            .map(\.latestTurn)
            .filter { selectedNode == "all" || $0.normalizedNodeID == selectedNode }
            .sorted { lhs, rhs in
                let lWait = lhs.remoteStatus.needsAttention
                let rWait = rhs.remoteStatus.needsAttention
                if lWait != rWait { return lWait }
                let lFail = lhs.remoteStatus == .failed
                let rFail = rhs.remoteStatus == .failed
                if lFail != rFail { return lFail }
                return (lhs.remoteUpdatedDate ?? .distantPast) > (rhs.remoteUpdatedDate ?? .distantPast)
            }
    }

    /// Inbox surfaces unhandled tasks & alerts (waiting/blocked, or completed/failed tasks not yet
    /// archived or handled on any device). Quietly running tasks stay in `Tasks -> Runtime`.
    public var inboxTasks: [ObservedTask] {
        let pool = unarchivedThreadsForNode
        let attention = pool.filter { $0.remoteStatus.needsAttention }
        let terminalUnhandled = pool
            .filter { !$0.remoteStatus.needsAttention && !$0.remoteStatus.isLive }
            .prefix(30)
        let base = attention + Array(terminalUnhandled)
        return base.filter { task in
            guard !inboxDismissedRefs.contains(task.taskRef) else { return false }
            return showReadInInbox || isInboxUnread(task)
        }
    }

    public var inboxUnreadTaskCount: Int {
        let pool = unarchivedThreadsForNode
        let attention = pool.filter { $0.remoteStatus.needsAttention }
        let terminalUnhandled = pool
            .filter { !$0.remoteStatus.needsAttention && !$0.remoteStatus.isLive }
            .prefix(30)
        let base = attention + Array(terminalUnhandled)
        return base.filter { !inboxDismissedRefs.contains($0.taskRef) && isInboxUnread($0) }.count
    }

    public var inboxUnreadCount: Int {
        inboxUnreadTaskCount + pendingCruiseProposals.count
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
        if task.canRemoteArchive {
            archiveTask(task)
        } else {
            inboxDismissedRefs.insert(task.taskRef)
            inboxUnreadRefs.remove(task.taskRef)
            persistInboxState()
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
        notifications.syncBadgeCount(inboxUnreadCount)
    }

    // MARK: - Proactive Cruise Control (`/v1/cruise`)

    public func applyCruiseSnapshot(_ snap: CruiseStateSnapshot, allowConfigOverride: Bool = true) {
        if allowConfigOverride && cruiseConfig != snap.config {
            cruiseConfig = snap.config
        }
        if cruiseProposals != snap.proposals {
            cruiseProposals = snap.proposals
        }
        if cruiseLastRuns != snap.lastRuns {
            cruiseLastRuns = snap.lastRuns
        }
        if !isDemoMode {
            notifications.processCruiseProposals(snap.proposals)
            notifications.syncBadgeCount(inboxUnreadCount)
        }
    }

    public func toggleAutoCruise(capsuleId: String = "auto", runImmediately: Bool = false) {
        var updated = cruiseConfig
        let turningOn = !isCruiseActive
        if !turningOn {
            isCruiseRunning = false
            updated.autoIdleEnabled = false
        } else {
            updated.autoIdleEnabled = true
            if updated.frequency.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "manual" {
                updated.frequency = "hourly"
            }
        }
        // Flip optimistically at 0ms so the Cruise orb responds instantaneously.
        cruiseConfig = updated
        cruiseError = nil
        Task { [weak self] in
            guard let self else { return }
            await self.updateCruiseConfig(updated)
            if turningOn && runImmediately {
                await self.runCruise(capsuleId: capsuleId)
            }
        }
    }

    public func updateCruiseConfig(_ config: CruiseConfig) async {
        let previous = cruiseConfig
        cruiseConfig = config
        cruiseError = nil
        if isDemoMode { return }
        guard let client else { return }
        cruiseMutationInFlight = true
        defer { cruiseMutationInFlight = false }
        do {
            let snap = try await client.updateCruiseConfig(config)
            applyCruiseSnapshot(snap)
        } catch {
            cruiseConfig = previous
            cruiseError = "巡航配置更新失败：\(error.localizedDescription)"
        }
    }

    public func runCruise(capsuleId: String = "auto") async {
        guard !isCruiseRunning else { return }
        isCruiseRunning = true
        cruiseError = nil
        defer { isCruiseRunning = false }

        if isDemoMode {
            try? await Task.sleep(nanoseconds: 650_000_000)
            let snap = RemoteDemoData.sampleCruiseSnapshot()
            applyCruiseSnapshot(snap)
            return
        }
        guard let client else { return }
        do {
            let snap = try await client.runCruise(capsuleId: capsuleId)
            applyCruiseSnapshot(snap)
        } catch {
            cruiseError = "巡航执行失败：\(error.localizedDescription)"
        }
    }

    public func decideCruiseProposal(id: String, decision: String, reason: String? = nil) async {
        cruiseError = nil
        // Optimistically remove from pending list immediately
        if let idx = cruiseProposals.firstIndex(where: { $0.id == id }) {
            let old = cruiseProposals[idx]
            let iso = ISO8601DateFormatter().string(from: Date())
            cruiseProposals[idx] = CruiseProposal(
                id: old.id,
                capsuleId: old.capsuleId,
                capsuleName: old.capsuleName,
                title: old.title,
                proposalType: old.proposalType,
                impact: old.impact,
                whyNow: old.whyNow,
                actionPrompt: old.actionPrompt,
                demoHint: old.demoHint,
                sourceUrl: old.sourceUrl,
                sourceLabel: old.sourceLabel,
                readOnly: old.readOnly,
                status: decision == "adopt" ? "adopted" : "dismissed",
                createdAt: old.createdAt,
                decidedAt: iso,
                dismissReason: reason
            )
        }
        if isDemoMode { return }
        guard let client else { return }
        do {
            let snap = try await client.decideCruiseProposal(id: id, decision: decision, reason: reason)
            applyCruiseSnapshot(snap)
        } catch {
            cruiseError = "提案操作失败：\(error.localizedDescription)"
            await refreshNow()
        }
    }

    public func adoptCruiseProposal(_ proposal: CruiseProposal) {
        let trimmedPrompt = proposal.actionPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = trimmedPrompt.isEmpty ? proposal.title : trimmedPrompt
        let capsuleId = proposal.capsuleId.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = RemoteSubmitTaskRequest(
            title: proposal.title,
            prompt: prompt,
            node: selectedNode == "all" ? nil : selectedNode,
            capsuleId: capsuleId.isEmpty ? nil : capsuleId,
            readOnly: proposal.readOnly ? true : nil
        )
        _ = dispatchTaskOptimistically(req)
        Task { [weak self] in
            await self?.decideCruiseProposal(id: proposal.id, decision: "adopt")
        }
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
        self.notifications.resetTracker()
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
        notifications.resetTracker()
        client = nil
        let sample = RemoteDemoData.initialTasks()
        activeTasks = sample.active
        recentTasks = sample.recent
        remoteArchives = []
        capsules = MemoryCapsule.builtinDefaults
        applyCruiseSnapshot(RemoteDemoData.sampleCruiseSnapshot())
        nodesSnapshot = RemoteDemoData.nodesSnapshot(activeCount: sample.active.count)
        connectionState = .demo
        lastSyncedAt = Date()
        lastActionError = nil
    }

    public func unpair() {
        stopPolling()
        notifications.resetTracker()
        notifications.syncBadgeCount(0)
        if !isDemoMode {
            RemoteKeychainStore.deleteToken()
            UserDefaults.standard.removeObject(forKey: Self.endpointDefaultsKey)
            hubEndpoint = ""
        }
        client = nil
        nodesSnapshot = nil
        activeTasks = []
        recentTasks = []
        remoteArchives = []
        cruiseConfig = .defaultConfig
        cruiseProposals = []
        cruiseLastRuns = [:]
        cruiseError = nil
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
            async let archivesReq: ArchiveListPage? = try? await client.archives()
            async let cruiseReq: CruiseStateSnapshot? = try? await client.cruiseState()
            async let capsulesReq: [MemoryCapsule]? = try? await client.capsules()

            let (nodes, active, recent, archivesPage, cruiseSnap, fetchedCapsules) = try await (
                nodesReq,
                activeReq,
                recentReq,
                archivesReq,
                cruiseReq,
                capsulesReq
            )
            self.nodesSnapshot = nodes
            self.activeTasks = active.items
            self.recentTasks = recent.items
            let serverRefs = Set(active.items.map(\.taskRef)).union(recent.items.map(\.taskRef))
            if !self.optimisticTasks.isEmpty {
                self.optimisticTasks.removeAll { serverRefs.contains($0.taskRef) }
            }
            if let archivesPage {
                self.remoteArchives = archivesPage.items
                let serverSet = Set(archivesPage.items.map(\.taskRef))
                let nextLocal = self.localArchivedRefs.subtracting(serverSet)
                if nextLocal != self.localArchivedRefs {
                    self.localArchivedRefs = nextLocal
                    self.persistLocalArchives()
                }
            }
            if let cruiseSnap {
                self.applyCruiseSnapshot(cruiseSnap, allowConfigOverride: !self.cruiseMutationInFlight)
            }
            if let fetchedCapsules, !fetchedCapsules.isEmpty {
                self.capsules = fetchedCapsules
            }
            self.notifications.processTasks(active.items + recent.items) { [weak self] task in
                self?.threadTitle(for: task) ?? task.remoteDisplayTitle
            }
            self.notifications.syncBadgeCount(self.inboxUnreadCount)
            self.connectionState = .connected
            self.lastSyncedAt = Date()
        } catch {
            self.connectionState = .degraded(error.localizedDescription)
        }
    }

    // MARK: - Task Detail, Live Activity Stream & Control

    public func fetchTaskDetail(_ taskRef: String) async throws -> ObservedTask {
        let resolvedRef = resolvedTempRefMap[taskRef] ?? taskRef
        if isDemoMode {
            if let match = (activeTasks + recentTasks + optimisticTasks).first(where: { $0.taskRef == resolvedRef }) {
                return match
            }
            throw RemoteClientError.notFound("demo_task_not_found")
        }
        guard let client else { throw RemoteClientError.credentialUnavailable }
        return try await client.task(resolvedRef)
    }

    public func fetchActivity(
        taskRef: String,
        executionRef: String,
        after: String? = nil,
        limit: Int = 200
    ) async throws -> RemoteActivityPage {
        let resolvedRef = resolvedTempRefMap[taskRef] ?? taskRef
        if isDemoMode {
            return RemoteDemoData.sampleActivity(for: resolvedRef, executionRef: executionRef)
        }
        guard let client else { throw RemoteClientError.credentialUnavailable }
        return try await client.activity(resolvedRef, executionRef: executionRef, after: after, limit: limit)
    }

    public func streamActivity(
        taskRef: String,
        executionRef: String,
        after: String? = nil,
        limit: Int = 200
    ) async -> AsyncThrowingStream<RemoteActivityPage, Error>? {
        let resolvedRef = resolvedTempRefMap[taskRef] ?? taskRef
        if isDemoMode { return nil }
        guard let client else { return nil }
        return await client.activityStream(resolvedRef, executionRef: executionRef, after: after, limit: limit)
    }

    public func fetchPane(taskRef: String, lines: Int = 80, node: String? = nil) async throws -> RemotePaneSnapshot {
        let resolvedRef = resolvedTempRefMap[taskRef] ?? taskRef
        if isDemoMode {
            return RemoteDemoData.samplePane(for: resolvedRef)
        }
        guard let client else { throw RemoteClientError.credentialUnavailable }
        return try await client.pane(resolvedRef, lines: lines, node: node)
    }

    public func makeOptimisticTask(
        taskRef: String,
        title: String,
        node: String,
        provider: String?,
        project: String?,
        parentTaskId: String?,
        activity: String,
        readOnly: Bool? = nil
    ) -> ObservedTask {
        let now = ISO8601DateFormatter().string(from: Date())
        let resolvedProvider = provider?.trimmingCharacters(in: .whitespacesAndNewlines)
        let providerID = (resolvedProvider?.isEmpty == false) ? resolvedProvider! : "auto"
        let hostName = node == "p620" ? "workstation-p620" : node
        return ObservedTask(
            schemaVersion: "1",
            taskRef: taskRef,
            executionRef: nil,
            project: project?.isEmpty == false ? project! : "loop",
            title: title,
            host: hostName,
            state: "ACTIVE",
            stage: "RUNNING",
            executionState: "ACTIVE",
            executionStage: "RUNNING",
            model: ModelIdentity(logical: providerID, resolved: providerID),
            reasoning: nil,
            currentActivity: CurrentActivity(kind: "running", label: activity, observedAt: now),
            blocker: nil,
            timestamps: TaskTimestamps(
                createdAt: now,
                updatedAt: now,
                lastProgressAt: now,
                startedAt: now,
                completedAt: nil,
                observedAt: now
            ),
            elapsedSeconds: 0,
            codexRunning: true,
            retryRequired: false,
            mutationBoundary: MutationBoundary(
                observerReadOnly: readOnly == true,
                allowedActions: readOnly == true ? [] : ["send_input", "cancel"],
                executionOperationClasses: nil,
                executionSurface: "tmux",
                authorityStatus: "ok"
            ),
            routing: Routing(
                host: RouteComponent(identifier: hostName, status: "resolved"),
                surface: RouteComponent(identifier: "tmux", status: "resolved"),
                provider: RouteComponent(identifier: providerID, status: "resolved"),
                transport: RouteComponent(identifier: "https", status: "resolved")
            ),
            phases: [],
            progressPercent: nil,
            progressBasis: "reported",
            recentEvents: EventPage(
                schemaVersion: nil,
                taskRef: taskRef,
                observedAt: now,
                items: [],
                nextCursor: "",
                hasMore: false,
                coverage: "recent"
            ),
            hostOperations: [],
            hostOperationsHasMore: false,
            finalResult: nil,
            artifacts: [],
            artifactsStatus: "none",
            menuState: "running",
            parentTaskId: parentTaskId,
            jobs: [],
            readOnly: readOnly
        )
    }

    /// 0ms optimistic task dispatch: inserts a live placeholder into `Runtime` immediately
    /// and completes the Hub/P620 network round-trip + fast convergence in the background.
    @discardableResult
    public func dispatchTaskOptimistically(_ request: RemoteSubmitTaskRequest) -> ObservedTask {
        let tempRef = "tsk_pending_\(UUID().uuidString.prefix(8).lowercased())"
        let cleanTitle = request.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = request.prompt
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? request.prompt
        let resolvedTitle = (cleanTitle?.isEmpty == false) ? cleanTitle! : String(firstLine.prefix(48))
        let targetNode = (request.node == nil || request.node == "auto" || request.node?.isEmpty == true)
            ? (selectedNode == "all" ? "p620" : selectedNode)
            : request.node!

        let placeholder = makeOptimisticTask(
            taskRef: tempRef,
            title: resolvedTitle,
            node: targetNode,
            provider: request.provider,
            project: request.project ?? request.workspace,
            parentTaskId: request.parentTaskId,
            activity: "正在连接 \(targetNode) 派发任务…",
            readOnly: request.readOnly
        )
        optimisticTasks.insert(placeholder, at: 0)
        optimisticPromptByRef[tempRef] = request.prompt
        lastActionError = nil
        lastSyncedAt = Date()

        Task { [weak self] in
            guard let self else { return }
            do {
                let response = try await self.submitTaskWithoutRefresh(request)
                self.promoteOptimisticTask(tempRef: tempRef, response: response, prompt: request.prompt)
                await self.convergeDispatchedTask(taskRef: response.taskRef)
            } catch {
                self.optimisticTasks.removeAll { $0.taskRef == tempRef }
                self.optimisticPromptByRef.removeValue(forKey: tempRef)
                self.lastActionError = "派发失败：\(error.localizedDescription)"
            }
        }
        return placeholder
    }

    /// 0ms optimistic follow-up turn for a completed/terminal conversation thread.
    public func submitFollowUpOptimistically(
        parentTask: ObservedTask,
        prompt: String,
        threadTitle: String
    ) -> (optimisticTask: ObservedTask, resolution: Task<Result<RemoteSubmitTaskResponse, Error>, Never>) {
        let tempRef = "tsk_pending_\(UUID().uuidString.prefix(8).lowercased())"
        let targetNode = parentTask.normalizedNodeID
        let providerID = parentTask.routing.provider.identifier
        let workspacePath = (parentTask.project?.hasPrefix("/") == true) ? parentTask.project : nil

        let placeholder = makeOptimisticTask(
            taskRef: tempRef,
            title: threadTitle,
            node: targetNode,
            provider: providerID,
            project: parentTask.project,
            parentTaskId: parentTask.taskRef,
            activity: "正在连接 \(targetNode) 继续对话…",
            readOnly: false
        )
        optimisticTasks.insert(placeholder, at: 0)
        optimisticPromptByRef[tempRef] = prompt
        lastActionError = nil
        lastSyncedAt = Date()

        let request = RemoteSubmitTaskRequest(
            title: threadTitle,
            prompt: prompt,
            node: targetNode,
            workspace: workspacePath,
            project: parentTask.project,
            capsuleId: parentTask.capsuleId,
            provider: providerID,
            parentTaskId: parentTask.taskRef,
            continueSession: true,
            readOnly: nil
        )

        let task = Task<Result<RemoteSubmitTaskResponse, Error>, Never> { [weak self] in
            guard let self else { return .failure(RemoteClientError.invalidResponse) }
            do {
                let response: RemoteSubmitTaskResponse
                do {
                    response = try await self.submitTaskWithoutRefresh(request)
                } catch {
                    if error.localizedDescription.contains("PARENT_TASK_NOT_TERMINAL") {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        response = try await self.submitTaskWithoutRefresh(request)
                    } else {
                        throw error
                    }
                }
                self.promoteOptimisticTask(tempRef: tempRef, response: response, prompt: prompt)
                Task { [weak self] in
                    await self?.convergeDispatchedTask(taskRef: response.taskRef)
                }
                return .success(response)
            } catch {
                self.optimisticTasks.removeAll { $0.taskRef == tempRef }
                self.optimisticPromptByRef.removeValue(forKey: tempRef)
                self.lastActionError = "续聊发送失败：\(error.localizedDescription)"
                return .failure(error)
            }
        }
        return (placeholder, task)
    }

    private func promoteOptimisticTask(tempRef: String, response: RemoteSubmitTaskResponse, prompt: String) {
        resolvedTempRefMap[tempRef] = response.taskRef
        optimisticPromptByRef[response.taskRef] = prompt
        if let idx = optimisticTasks.firstIndex(where: { $0.taskRef == tempRef }) {
            let old = optimisticTasks[idx]
            let realNode = response.node ?? response.host ?? old.normalizedNodeID
            optimisticTasks[idx] = makeOptimisticTask(
                taskRef: response.taskRef,
                title: old.remoteDisplayTitle,
                node: realNode,
                provider: response.provider ?? old.routing.provider.identifier,
                project: response.workspace ?? old.project,
                parentTaskId: old.parentTaskId,
                activity: "已提交至 \(realNode)，等待执行…",
                readOnly: old.readOnly
            )
        }
        lastSyncedAt = Date()
    }

    private func convergeDispatchedTask(taskRef: String) async {
        for attempt in 0..<8 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 550_000_000)
            }
            await refreshNow()
            if activeTasks.contains(where: { $0.taskRef == taskRef })
                || recentTasks.contains(where: { $0.taskRef == taskRef }) {
                optimisticTasks.removeAll { $0.taskRef == taskRef }
                return
            }
        }
    }

    private func submitTaskWithoutRefresh(_ request: RemoteSubmitTaskRequest) async throws -> RemoteSubmitTaskResponse {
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
        return try await client.submitTask(request)
    }

    public func submitTask(_ request: RemoteSubmitTaskRequest) async throws -> RemoteSubmitTaskResponse {
        let response = try await submitTaskWithoutRefresh(request)
        if !isDemoMode {
            await refreshNow()
        }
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
