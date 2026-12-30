import Foundation
import LoopCore
import Network
import Observation

/// Central state store for `LoopRemote` (iOS).
/// Synchronizes `/v1/archives` 1-to-1 with Loop macOS, collapses multi-turn conversation threads,
/// caches last-known snapshots for 0ms launch hydration, decouples fast SQLite task sync from slow
/// federated SSH probes, and maintains an `O(1)` derived view index for 120Hz navigation.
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

    /// Disk-cached non-sensitive UI snapshot for 0ms cold-launch rendering (never stores Bearer tokens).
    private struct PersistedHubSnapshot: Codable, Sendable {
        let schemaVersion: Int
        let endpoint: String
        let savedAt: Date
        let nodesSnapshot: RemoteNodesSnapshot?
        let activeTasks: [ObservedTask]
        let recentTasks: [ObservedTask]
        let remoteArchives: [RemoteArchiveEntry]
        let capsules: [MemoryCapsule]
        let cruiseConfig: CruiseConfig
        let cruiseProposals: [CruiseProposal]
        let cruiseLastRuns: [String: CruiseRunStatus]
    }

    /// Layer-1 thread & archive index derived once per `dataGeneration`.
    private struct ThreadIndexCache {
        var generation: UInt64 = 0
        var archivedWildcards: Set<String> = []
        var archivedExactKeys: Set<String> = []
        var allThreads: [ConversationThread] = []
        var unarchivedThreads: [ConversationThread] = []
        var turnsIncludingArchivedByRef: [String: [ObservedTask]] = [:]
        var turnsExcludingArchivedByRef: [String: [ObservedTask]] = [:]
        var threadTitleByRef: [String: String] = [:]
    }

    /// Layer-2 node/filter slice cache derived once per `(dataGeneration, filterGeneration)`.
    private struct SliceIndexCache {
        var dataGeneration: UInt64 = 0
        var filterGeneration: UInt64 = 0
        var filteredTasks: [ObservedTask] = []
        var runtimeTasks: [ObservedTask] = []
        var recentCompletedTasks: [ObservedTask] = []
        var attentionTasks: [ObservedTask] = []
        var liveTasks: [ObservedTask] = []
        var archivedTasksForNode: [ObservedTask] = []
        var inboxTasks: [ObservedTask] = []
        var inboxUnreadTaskCount: Int = 0
        var pendingCruiseProposals: [CruiseProposal] = []
    }

    private static let endpointDefaultsKey = "loop.remote.hubEndpoint.v1"
    private static let inboxReadDefaultsKey = "loop.remote.inboxReadRefs.v1"
    private static let inboxUnreadDefaultsKey = "loop.remote.inboxUnreadRefs.v1"
    private static let inboxDismissedDefaultsKey = "loop.remote.inboxDismissedRefs.v1"
    private static let inboxShowReadDefaultsKey = "loop.remote.inboxShowHandled.v2"
    private static let localArchivesDefaultsKey = "loop.remote.localArchiveRefs.v1"

    // Auxiliary endpoint throttle intervals during high-frequency (2s) automatic polling.
    private static let nodesAutoPollInterval: TimeInterval = 12
    private static let archivesAutoPollInterval: TimeInterval = 10
    private static let cruiseAutoPollInterval: TimeInterval = 10
    private static let capsulesAutoPollInterval: TimeInterval = 45

    public var hubEndpoint: String
    public var connectionState: ConnectionState = .unpaired
    public var selectedNode: String = "all" {
        didSet {
            if selectedNode != oldValue { bumpFilterGeneration() }
        }
    }
    public var nodesSnapshot: RemoteNodesSnapshot?
    public var activeTasks: [ObservedTask] = [] {
        didSet { bumpDataGeneration() }
    }
    public var recentTasks: [ObservedTask] = [] {
        didSet { bumpDataGeneration() }
    }
    public var optimisticTasks: [ObservedTask] = [] {
        didSet { bumpDataGeneration() }
    }
    public var remoteArchives: [RemoteArchiveEntry] = [] {
        didSet { bumpDataGeneration() }
    }
    public var localArchivedRefs: Set<String> {
        didSet {
            if localArchivedRefs != oldValue { bumpDataGeneration() }
        }
    }
    public var showArchivedInTasks: Bool = false {
        didSet {
            if showArchivedInTasks != oldValue { bumpFilterGeneration() }
        }
    }
    public var lastSyncedAt: Date?
    public var lastActionError: String?
    public var isRefreshing: Bool = false

    // Notifications (local + foreground Liquid Glass banner)
    public let notifications = RemoteNotificationManager()

    // Proactive Cruise & Memory Capsules
    public var capsules: [MemoryCapsule] = MemoryCapsule.builtinDefaults
    public var cruiseConfig: CruiseConfig = .defaultConfig
    public var cruiseProposals: [CruiseProposal] = [] {
        didSet { bumpFilterGeneration() }
    }
    public var cruiseLastRuns: [String: CruiseRunStatus] = [:]
    public var isCruiseRunning: Bool = false
    public var cruiseError: String?

    // Linear-style Inbox read / unread / dismissed state (persisted locally)
    public var inboxReadRefs: Set<String> {
        didSet {
            if inboxReadRefs != oldValue { bumpFilterGeneration() }
        }
    }
    public var inboxUnreadRefs: Set<String> {
        didSet {
            if inboxUnreadRefs != oldValue { bumpFilterGeneration() }
        }
    }
    public var inboxDismissedRefs: Set<String> {
        didSet {
            if inboxDismissedRefs != oldValue { bumpFilterGeneration() }
        }
    }
    public var showReadInInbox: Bool {
        didSet {
            if showReadInInbox != oldValue { bumpFilterGeneration() }
            UserDefaults.standard.set(showReadInInbox, forKey: Self.inboxShowReadDefaultsKey)
        }
    }

    // MARK: - Internal Non-Observed Runtime & Cache State

    @ObservationIgnored private var cruiseMutationInFlight: Bool = false
    @ObservationIgnored private var optimisticPromptByRef: [String: String] = [:]
    @ObservationIgnored private var resolvedTempRefMap: [String: String] = [:]
    @ObservationIgnored private var activeByRefCache: [String: ObservedTask] = [:]
    @ObservationIgnored private var recentByRefCache: [String: ObservedTask] = [:]
    @ObservationIgnored private var lookupGeneration: UInt64 = 0

    @ObservationIgnored private var dataGeneration: UInt64 = 1
    @ObservationIgnored private var filterGeneration: UInt64 = 1
    @ObservationIgnored private var threadCache = ThreadIndexCache()
    @ObservationIgnored private var sliceCache = SliceIndexCache()

    @ObservationIgnored private var client: RemoteHubClient?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var activeRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var activeRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var nodesTaskInFlight: Task<Void, Never>?
    @ObservationIgnored private var cruiseTaskInFlight: Task<Void, Never>?
    @ObservationIgnored private var archivesTaskInFlight: Task<Void, Never>?
    @ObservationIgnored private var capsulesTaskInFlight: Task<Void, Never>?
    @ObservationIgnored private var snapshotSaveTask: Task<Void, Never>?

    @ObservationIgnored private var lastNodesFetchedAt: Date = .distantPast
    @ObservationIgnored private var lastArchivesFetchedAt: Date = .distantPast
    @ObservationIgnored private var lastCruiseFetchedAt: Date = .distantPast
    @ObservationIgnored private var lastCapsulesFetchedAt: Date = .distantPast
    @ObservationIgnored private var lastSnapshotSavedAt: Date = .distantPast
    @ObservationIgnored private var consecutiveFailures: Int = 0
    @ObservationIgnored private var hasCompletedLiveSyncInSession: Bool = false
    @ObservationIgnored private var isSceneActive: Bool = true

    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastPathStatus: NWPath.Status = .requiresConnection
    @ObservationIgnored private var lastPathSignature: String = ""
    @ObservationIgnored private let snapshotCacheURL: URL?

    public init(defaultEndpoint: String? = nil, snapshotCacheURL: URL? = nil) {
        let defaults = UserDefaults.standard
        let saved = defaults.string(forKey: Self.endpointDefaultsKey)
        let resolvedEndpoint = defaultEndpoint ?? saved ?? ""
        self.hubEndpoint = resolvedEndpoint
        self.snapshotCacheURL = snapshotCacheURL ?? Self.defaultSnapshotCacheURL()
        self.inboxReadRefs = Set(defaults.stringArray(forKey: Self.inboxReadDefaultsKey) ?? [])
        self.inboxUnreadRefs = Set(defaults.stringArray(forKey: Self.inboxUnreadDefaultsKey) ?? [])
        self.inboxDismissedRefs = Set(defaults.stringArray(forKey: Self.inboxDismissedRefsKeyFallback(defaults)) ?? [])
        self.localArchivedRefs = Set(defaults.stringArray(forKey: Self.localArchivesDefaultsKey) ?? [])
        if defaults.object(forKey: Self.inboxShowReadDefaultsKey) != nil {
            self.showReadInInbox = defaults.bool(forKey: Self.inboxShowReadDefaultsKey)
        } else {
            self.showReadInInbox = false
        }
        if !resolvedEndpoint.isEmpty,
           let url = URL(string: resolvedEndpoint),
           let token = try? RemoteKeychainStore.readToken(),
           let created = try? RemoteHubClient(baseURL: url, bearerToken: token) {
            self.client = created
            if let cached = Self.loadPersistedSnapshot(from: self.snapshotCacheURL, matchingEndpoint: resolvedEndpoint) {
                self.nodesSnapshot = cached.nodesSnapshot
                self.activeTasks = cached.activeTasks
                self.recentTasks = cached.recentTasks
                self.remoteArchives = cached.remoteArchives
                if !cached.capsules.isEmpty {
                    self.capsules = cached.capsules
                }
                self.cruiseConfig = cached.cruiseConfig
                self.cruiseProposals = cached.cruiseProposals
                self.cruiseLastRuns = cached.cruiseLastRuns
                self.lastSyncedAt = cached.savedAt
                // Render immediately in `.connected` state while background refresh validates live state.
                self.connectionState = .connected
            } else {
                self.connectionState = .connecting
            }
            startNetworkPathMonitorIfNeeded()
        }
    }

    private static func inboxDismissedRefsKeyFallback(_ defaults: UserDefaults) -> String {
        _ = defaults
        return inboxDismissedDefaultsKey
    }

    private func bumpDataGeneration() {
        dataGeneration &+= 1
    }

    private func bumpFilterGeneration() {
        filterGeneration &+= 1
    }

    public var isDemoMode: Bool { connectionState == .demo }

    public var isPaired: Bool { client != nil || isDemoMode }

    public var pendingCruiseProposals: [CruiseProposal] {
        ensureSliceIndex().pendingCruiseProposals
    }

    public var isCruiseActive: Bool {
        cruiseConfig.autoIdleEnabled || isCruiseRunning
    }

    // MARK: - Local Disk Snapshot Cache (0ms Cold Launch Hydration)

    private static func defaultSnapshotCacheURL() -> URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base
            .appendingPathComponent("com.pvxlabs.loop.remote", isDirectory: true)
            .appendingPathComponent("hub-snapshot-v1.json", isDirectory: false)
    }

    private static func loadPersistedSnapshot(from url: URL?, matchingEndpoint endpoint: String) -> PersistedHubSnapshot? {
        guard let url, !endpoint.isEmpty,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(PersistedHubSnapshot.self, from: data),
              decoded.schemaVersion == 1,
              decoded.endpoint == endpoint else {
            return nil
        }
        return decoded
    }

    private func clearPersistedSnapshot() {
        snapshotSaveTask?.cancel()
        snapshotSaveTask = nil
        guard let url = snapshotCacheURL else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func schedulePersistedSnapshotSave(force: Bool = false) {
        guard !isDemoMode, !hubEndpoint.isEmpty, let url = snapshotCacheURL else { return }
        let now = Date()
        if !force && now.timeIntervalSince(lastSnapshotSavedAt) < 4.0 {
            return
        }
        lastSnapshotSavedAt = now

        let snapshot = PersistedHubSnapshot(
            schemaVersion: 1,
            endpoint: hubEndpoint,
            savedAt: now,
            nodesSnapshot: nodesSnapshot,
            activeTasks: Array(activeTasks.prefix(40)),
            recentTasks: Array(recentTasks.prefix(60)),
            remoteArchives: Array(remoteArchives.prefix(250)),
            capsules: capsules,
            cruiseConfig: cruiseConfig,
            cruiseProposals: Array(cruiseProposals.prefix(40)),
            cruiseLastRuns: cruiseLastRuns
        )

        snapshotSaveTask?.cancel()
        snapshotSaveTask = Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return }
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let encoded = try? JSONEncoder().encode(snapshot), !Task.isCancelled {
                try? encoded.write(to: url, options: [.atomic])
            }
        }
    }

    // MARK: - Network Path Monitor (Instant Recovery on Wi-Fi / Cellular / Tailscale Wake)

    private func startNetworkPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "com.pvxlabs.loop.remote.path-monitor", qos: .utility)
        monitor.pathUpdateHandler = { [weak self] path in
            let status = path.status
            let interfaces = path.availableInterfaces.map { "\($0.type):\($0.name)" }.joined(separator: ",")
            let signature = "\(status):\(interfaces)"
            Task { @MainActor [weak self] in
                self?.handleNetworkPathChange(status: status, signature: signature)
            }
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    private func stopNetworkPathMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func handleNetworkPathChange(status: NWPath.Status, signature: String) {
        let prevStatus = lastPathStatus
        let prevSignature = lastPathSignature
        lastPathStatus = status
        lastPathSignature = signature

        guard isSceneActive, client != nil, !isDemoMode else { return }
        guard status == .satisfied else { return }
        let becameSatisfied = prevStatus != .satisfied
        let switchedInterface = !prevSignature.isEmpty && prevSignature != signature
        guard becameSatisfied || switchedInterface else { return }

        let staleSeconds = lastSyncedAt.map { Date().timeIntervalSince($0) } ?? .infinity
        if case .degraded = connectionState {
            consecutiveFailures = 0
            triggerImmediateForegroundRefresh(cancelInFlight: true)
        } else if connectionState == .connecting || staleSeconds > 1.5 {
            consecutiveFailures = 0
            triggerImmediateForegroundRefresh(cancelInFlight: false)
        }
    }

    // MARK: - Scene Lifecycle Hooks

    public func handleSceneDidBecomeActive() {
        isSceneActive = true
        notifications.start()
        Task { await notifications.refreshAuthorizationStatus() }
        guard isPaired, !isDemoMode else { return }
        startNetworkPathMonitorIfNeeded()
        consecutiveFailures = 0
        // Cancel any stale background-suspended URLSession requests so a fresh socket opens immediately.
        triggerImmediateForegroundRefresh(cancelInFlight: true)
    }

    public func handleSceneDidEnterBackground() {
        isSceneActive = false
        stopPolling()
    }

    private func triggerImmediateForegroundRefresh(cancelInFlight: Bool) {
        guard client != nil, !isDemoMode else { return }
        pollTask?.cancel()
        pollTask = nil
        if cancelInFlight {
            cancelInFlightRequests()
        }
        startPolling(forceFullFirstTick: true)
    }

    private func cancelInFlightRequests() {
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        isRefreshing = false
        nodesTaskInFlight?.cancel()
        nodesTaskInFlight = nil
        cruiseTaskInFlight?.cancel()
        cruiseTaskInFlight = nil
        archivesTaskInFlight?.cancel()
        archivesTaskInFlight = nil
        capsulesTaskInFlight?.cancel()
        capsulesTaskInFlight = nil
    }

    // MARK: - O(1) Derived Thread & Slice Index (Eliminates Per-Row O(N²) Union-Find Jank)

    private static func isArchivedTask(
        _ task: ObservedTask,
        wildcards: Set<String>,
        exactKeys: Set<String>
    ) -> Bool {
        if task.isRemoteLiveTurn { return false }
        if wildcards.contains(task.taskRef) { return true }
        if let exec = task.executionRef, !exec.isEmpty {
            return exactKeys.contains("\(task.taskRef)\u{1F}\(exec)")
        }
        return false
    }

    private static func buildCollapsedThreads(
        from pool: [ObservedTask]
    ) -> [ConversationThread] {
        guard !pool.isEmpty else { return [] }

        var singleThreads: [ConversationThread] = []
        var managed: [ObservedTask] = []
        managed.reserveCapacity(pool.count)
        var indexByRef: [String: Int] = [:]
        indexByRef.reserveCapacity(pool.count)

        for task in pool {
            let isExternal = task.executionMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "external"
            if isExternal || task.observationId != nil {
                singleThreads.append(ConversationThread(id: "ext:\(task.taskRef):\(task.executionRef ?? "")", turns: [task]))
            } else {
                indexByRef[task.taskRef] = managed.count
                managed.append(task)
            }
        }

        guard !managed.isEmpty else { return singleThreads }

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
        threads.reserveCapacity(singleThreads.count + groups.count)
        for (_, group) in groups {
            if group.count == 1, let only = group.first {
                threads.append(ConversationThread(id: "thr:\(only.taskRef)", turns: [only]))
                continue
            }
            var parentByRef: [String: String] = [:]
            var rawDateByRef: [String: Date] = [:]
            parentByRef.reserveCapacity(group.count)
            rawDateByRef.reserveCapacity(group.count)
            for item in group {
                if let p = item.parentTaskId?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
                    parentByRef[item.taskRef] = p
                }
                rawDateByRef[item.taskRef] = TimestampParser.date(from: item.timestamps.createdAt)
                    ?? item.remoteUpdatedDate
                    ?? .distantPast
            }
            var sortKeyByRef: [String: (Date, Int)] = [:]
            sortKeyByRef.reserveCapacity(group.count)
            for item in group {
                var depth = 0
                var maxAncestorDate = rawDateByRef[item.taskRef] ?? .distantPast
                var cursor = parentByRef[item.taskRef]
                var visited: Set<String> = [item.taskRef]
                while let p = cursor, rawDateByRef[p] != nil, visited.insert(p).inserted {
                    depth += 1
                    if let pDate = rawDateByRef[p], pDate > maxAncestorDate {
                        maxAncestorDate = pDate
                    }
                    cursor = parentByRef[p]
                }
                sortKeyByRef[item.taskRef] = (maxAncestorDate, depth)
            }
            let sorted = group.sorted { lhs, rhs in
                let lKey = sortKeyByRef[lhs.taskRef] ?? (.distantPast, 0)
                let rKey = sortKeyByRef[rhs.taskRef] ?? (.distantPast, 0)
                if lKey.0 != rKey.0 { return lKey.0 < rKey.0 }
                if lKey.1 != rKey.1 { return lKey.1 < rKey.1 }
                return lhs.taskRef < rhs.taskRef
            }
            guard let root = sorted.first else { continue }
            threads.append(ConversationThread(id: "thr:\(root.taskRef)", turns: sorted))
        }
        return threads
    }

    private func ensureThreadIndex() -> ThreadIndexCache {
        if threadCache.generation == dataGeneration {
            return threadCache
        }

        var wildcards = localArchivedRefs
        var exact = Set<String>()
        exact.reserveCapacity(remoteArchives.count)
        for item in remoteArchives {
            if let exec = item.executionRef, !exec.isEmpty {
                exact.insert("\(item.taskRef)\u{1F}\(exec)")
                wildcards.insert(item.taskRef)
            } else {
                wildcards.insert(item.taskRef)
            }
        }

        var byRef: [String: ObservedTask] = [:]
        byRef.reserveCapacity(recentTasks.count + activeTasks.count + optimisticTasks.count)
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

        let allPool = Array(byRef.values)
        let unarchivedPool = allPool.filter {
            !Self.isArchivedTask($0, wildcards: wildcards, exactKeys: exact)
        }

        let allThreads = Self.buildCollapsedThreads(from: allPool)
        let unarchivedThreads = Self.buildCollapsedThreads(from: unarchivedPool)

        var turnsInc: [String: [ObservedTask]] = [:]
        turnsInc.reserveCapacity(allPool.count)
        var titleByRef: [String: String] = [:]
        titleByRef.reserveCapacity(allPool.count)
        for thread in allThreads {
            let rootTitle = thread.turns.first?.remoteDisplayTitle ?? thread.latestTurn.remoteDisplayTitle
            for turn in thread.turns {
                turnsInc[turn.taskRef] = thread.turns
                titleByRef[turn.taskRef] = rootTitle
            }
        }

        var turnsExc: [String: [ObservedTask]] = [:]
        turnsExc.reserveCapacity(unarchivedPool.count)
        for thread in unarchivedThreads {
            for turn in thread.turns {
                turnsExc[turn.taskRef] = thread.turns
            }
        }

        let built = ThreadIndexCache(
            generation: dataGeneration,
            archivedWildcards: wildcards,
            archivedExactKeys: exact,
            allThreads: allThreads,
            unarchivedThreads: unarchivedThreads,
            turnsIncludingArchivedByRef: turnsInc,
            turnsExcludingArchivedByRef: turnsExc,
            threadTitleByRef: titleByRef
        )
        threadCache = built
        return built
    }

    private func ensureSliceIndex() -> SliceIndexCache {
        let tIdx = ensureThreadIndex()
        if sliceCache.dataGeneration == tIdx.generation && sliceCache.filterGeneration == filterGeneration {
            return sliceCache
        }

        let sourceThreads = showArchivedInTasks ? tIdx.allThreads : tIdx.unarchivedThreads
        let representatives = sourceThreads.map(\.latestTurn).filter { task in
            selectedNode == "all" || task.normalizedNodeID == selectedNode
        }
        let sortedFiltered = representatives.sorted { lhs, rhs in
            let lWait = lhs.remoteStatus == .waitingInput
            let rWait = rhs.remoteStatus == .waitingInput
            if lWait != rWait { return lWait }
            let lLive = lhs.remoteStatus.isLive
            let rLive = rhs.remoteStatus.isLive
            if lLive != rLive { return lLive }
            return (lhs.remoteUpdatedDate ?? .distantPast) > (rhs.remoteUpdatedDate ?? .distantPast)
        }

        var runtime: [ObservedTask] = []
        var recentCompleted: [ObservedTask] = []
        var attention: [ObservedTask] = []
        var live: [ObservedTask] = []

        for task in sortedFiltered {
            let archived = Self.isArchivedTask(task, wildcards: tIdx.archivedWildcards, exactKeys: tIdx.archivedExactKeys)
            let status = task.remoteStatus
            if status == .running {
                live.append(task)
            }
            guard !archived else { continue }
            if status.needsAttention {
                attention.append(task)
            }
            if status.needsAttention || status.isLive {
                runtime.append(task)
            } else {
                recentCompleted.append(task)
            }
        }

        let archivedForNode = tIdx.allThreads.map(\.latestTurn)
            .filter {
                Self.isArchivedTask($0, wildcards: tIdx.archivedWildcards, exactKeys: tIdx.archivedExactKeys)
                    && (selectedNode == "all" || $0.normalizedNodeID == selectedNode)
            }
            .sorted { ($0.remoteUpdatedDate ?? .distantPast) > ($1.remoteUpdatedDate ?? .distantPast) }

        let unarchivedForNode = tIdx.unarchivedThreads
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

        let inboxAttention = unarchivedForNode.filter { $0.remoteStatus.needsAttention }
        let inboxTerminalUnhandled = unarchivedForNode
            .filter { !$0.remoteStatus.needsAttention && !$0.remoteStatus.isLive }
            .prefix(30)
        let inboxBase = inboxAttention + Array(inboxTerminalUnhandled)

        var inboxVisible: [ObservedTask] = []
        var unreadTaskCount = 0
        for task in inboxBase where !inboxDismissedRefs.contains(task.taskRef) {
            let unread = computeIsInboxUnread(task)
            if unread { unreadTaskCount += 1 }
            if showReadInInbox || unread {
                inboxVisible.append(task)
            }
        }

        let pendingProposals = cruiseProposals.filter { $0.status.lowercased() == "pending" }

        let built = SliceIndexCache(
            dataGeneration: tIdx.generation,
            filterGeneration: filterGeneration,
            filteredTasks: sortedFiltered,
            runtimeTasks: runtime,
            recentCompletedTasks: recentCompleted,
            attentionTasks: attention,
            liveTasks: live,
            archivedTasksForNode: archivedForNode,
            inboxTasks: inboxVisible,
            inboxUnreadTaskCount: unreadTaskCount,
            pendingCruiseProposals: pendingProposals
        )
        sliceCache = built
        return built
    }

    private func ensureLookupMaps() {
        guard lookupGeneration != dataGeneration else { return }
        var act: [String: ObservedTask] = [:]
        act.reserveCapacity(activeTasks.count)
        for t in activeTasks { act[t.taskRef] = t }
        var rec: [String: ObservedTask] = [:]
        rec.reserveCapacity(recentTasks.count)
        for t in recentTasks { rec[t.taskRef] = t }
        activeByRefCache = act
        recentByRefCache = rec
        lookupGeneration = dataGeneration
    }

    // MARK: - Archive Predicates & Multi-Turn Thread Accessors (`O(1)`)

    public func isArchived(_ task: ObservedTask) -> Bool {
        let tIdx = ensureThreadIndex()
        return Self.isArchivedTask(
            task,
            wildcards: tIdx.archivedWildcards,
            exactKeys: tIdx.archivedExactKeys
        )
    }

    public func conversationTurns(for task: ObservedTask, includeArchived: Bool = true) -> [ObservedTask] {
        let tIdx = ensureThreadIndex()
        if includeArchived {
            return tIdx.turnsIncludingArchivedByRef[task.taskRef] ?? [task]
        }
        return tIdx.turnsExcludingArchivedByRef[task.taskRef] ?? [task]
    }

    public func threadTitle(for task: ObservedTask) -> String {
        let tIdx = ensureThreadIndex()
        return tIdx.threadTitleByRef[task.taskRef] ?? task.remoteDisplayTitle
    }

    public func liveSnapshot(for taskRef: String) -> ObservedTask? {
        ensureLookupMaps()
        let lookupRef = resolvedTempRefMap[taskRef] ?? taskRef
        if let active = activeByRefCache[lookupRef] {
            return active
        }
        if let recent = recentByRefCache[lookupRef] {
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
        ensureSliceIndex().filteredTasks
    }

    public var runtimeTasks: [ObservedTask] {
        ensureSliceIndex().runtimeTasks
    }

    public var recentCompletedTasks: [ObservedTask] {
        ensureSliceIndex().recentCompletedTasks
    }

    public var attentionTasks: [ObservedTask] {
        ensureSliceIndex().attentionTasks
    }

    public var liveTasks: [ObservedTask] {
        ensureSliceIndex().liveTasks
    }

    public var completedTasks: [ObservedTask] {
        recentCompletedTasks
    }

    public var archivedTasksForNode: [ObservedTask] {
        ensureSliceIndex().archivedTasksForNode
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
        schedulePersistedSnapshotSave()

        if !isDemoMode, let client {
            Task { [weak self] in
                if let page = try? await client.archiveTasks(entries),
                   let self, self.remoteArchives != page.items {
                    self.remoteArchives = page.items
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
        schedulePersistedSnapshotSave()

        if !isDemoMode, let client {
            Task { [weak self] in
                var latestPage: ArchiveListPage?
                for ref in refs {
                    if let page = try? await client.unarchiveTask(ref) {
                        latestPage = page
                    }
                }
                if let latestPage, let self, self.remoteArchives != latestPage.items {
                    self.remoteArchives = latestPage.items
                }
            }
        }
    }

    private func persistLocalArchives() {
        UserDefaults.standard.set(Array(localArchivedRefs.prefix(500)), forKey: Self.localArchivesDefaultsKey)
    }

    // MARK: - Inbox Read / Unread / Dismiss State (Unhandled Tasks, Alerts & Cruise Proposals)

    private func computeIsInboxUnread(_ task: ObservedTask) -> Bool {
        if inboxUnreadRefs.contains(task.taskRef) { return true }
        if inboxReadRefs.contains(task.taskRef) { return false }
        switch task.remoteStatus {
        case .waitingInput, .blocked, .completed, .failed:
            return true
        case .running, .cancelled, .unknown:
            return false
        }
    }

    public func isInboxUnread(_ task: ObservedTask) -> Bool {
        computeIsInboxUnread(task)
    }

    /// Inbox surfaces unhandled tasks & alerts (waiting/blocked, or completed/failed tasks not yet
    /// archived or handled on any device). Quietly running tasks stay in `Tasks -> Runtime`.
    public var inboxTasks: [ObservedTask] {
        ensureSliceIndex().inboxTasks
    }

    public var inboxUnreadTaskCount: Int {
        ensureSliceIndex().inboxUnreadTaskCount
    }

    public var inboxUnreadCount: Int {
        let slice = ensureSliceIndex()
        return slice.inboxUnreadTaskCount + slice.pendingCruiseProposals.count
    }

    public func markInboxRead(_ task: ObservedTask) {
        let changed = inboxUnreadRefs.remove(task.taskRef) != nil
            || inboxReadRefs.insert(task.taskRef).inserted
        if changed {
            persistInboxState()
        }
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
        let currentInbox = inboxTasks
        guard !currentInbox.isEmpty else { return }
        for task in currentInbox {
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
        guard !inboxDismissedRefs.isEmpty else { return }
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
        var didMutate = false
        if allowConfigOverride && cruiseConfig != snap.config {
            cruiseConfig = snap.config
            didMutate = true
        }
        if cruiseProposals != snap.proposals {
            cruiseProposals = snap.proposals
            didMutate = true
        }
        if cruiseLastRuns != snap.lastRuns {
            cruiseLastRuns = snap.lastRuns
            didMutate = true
        }
        if !isDemoMode {
            notifications.processCruiseProposals(snap.proposals)
            notifications.syncBadgeCount(inboxUnreadCount)
            if didMutate {
                schedulePersistedSnapshotSave()
            }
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

        try RemoteKeychainStore.saveToken(cleanToken)
        UserDefaults.standard.set(trimmedEndpoint, forKey: Self.endpointDefaultsKey)

        cancelInFlightRequests()
        self.hubEndpoint = trimmedEndpoint
        self.client = candidate
        self.consecutiveFailures = 0
        self.hasCompletedLiveSyncInSession = false
        self.lastNodesFetchedAt = .distantPast
        self.lastArchivesFetchedAt = .distantPast
        self.lastCruiseFetchedAt = .distantPast
        self.lastCapsulesFetchedAt = .distantPast
        self.connectionState = .connected
        self.lastSyncedAt = Date()
        self.lastActionError = nil
        self.notifications.resetTracker()
        startNetworkPathMonitorIfNeeded()
        await performRefresh(forceAuxiliary: true)
        schedulePersistedSnapshotSave(force: true)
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
        stopNetworkPathMonitor()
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
        stopNetworkPathMonitor()
        cancelInFlightRequests()
        notifications.resetTracker()
        notifications.syncBadgeCount(0)
        if !isDemoMode {
            RemoteKeychainStore.deleteToken()
            UserDefaults.standard.removeObject(forKey: Self.endpointDefaultsKey)
            hubEndpoint = ""
            clearPersistedSnapshot()
        }
        client = nil
        nodesSnapshot = nil
        activeTasks = []
        recentTasks = []
        optimisticTasks = []
        remoteArchives = []
        cruiseConfig = .defaultConfig
        cruiseProposals = []
        cruiseLastRuns = [:]
        cruiseError = nil
        consecutiveFailures = 0
        hasCompletedLiveSyncInSession = false
        connectionState = .unpaired
        lastActionError = nil
    }

    // MARK: - Two-Speed Decoupled Polling, Fast Retry & Equatable Gating

    public func startPolling(forceFullFirstTick: Bool = false) {
        guard client != nil, pollTask == nil else { return }
        pollTask = Task { [weak self] in
            var firstTick = forceFullFirstTick
            while !Task.isCancelled {
                guard let self else { return }
                let forceAux = firstTick || !self.hasCompletedLiveSyncInSession
                firstTick = false
                await self.performRefresh(forceAuxiliary: forceAux)
                guard !Task.isCancelled else { return }

                let delay = self.nextPollDelaySeconds()
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    public func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func nextPollDelaySeconds() -> TimeInterval {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        if consecutiveFailures > 0 {
            switch consecutiveFailures {
            case 1: return 0.45
            case 2: return 1.2
            case 3: return 2.5
            default: return lowPower ? 10.0 : 5.0
            }
        }
        let hasActive = !activeTasks.isEmpty
            || !optimisticTasks.isEmpty
            || (nodesSnapshot?.totalActiveCount ?? 0) > 0
        return MonitorPollingPolicy.interval(hasActiveTasks: hasActive, lowPowerMode: lowPower)
    }

    public func refreshNow() async {
        await performRefresh(forceAuxiliary: true)
    }

    private func performRefresh(forceAuxiliary: Bool) async {
        if isDemoMode {
            let nextNodes = RemoteDemoData.nodesSnapshot(activeCount: activeTasks.count)
            if nodesSnapshot != nextNodes { nodesSnapshot = nextNodes }
            lastSyncedAt = Date()
            return
        }
        guard let activeClient = client else {
            connectionState = .unpaired
            return
        }

        // Coalesce concurrent callers onto the active fast-track task instead of dropping callers
        // or opening duplicate HTTP connections.
        if let existing = activeRefreshTask {
            await existing.value
            if forceAuxiliary {
                launchAuxiliaryRefreshesIfNeeded(using: activeClient, force: true)
            }
            return
        }

        activeRefreshGeneration &+= 1
        let generation = activeRefreshGeneration
        isRefreshing = true

        // Kick off non-blocking auxiliary refreshes in parallel so slow SSH fanout (`nodes`, `cruise`)
        // never blocks fast local-SQLite task rendering or connection state convergence.
        launchAuxiliaryRefreshesIfNeeded(using: activeClient, force: forceAuxiliary)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeRefreshGeneration == generation {
                    self.activeRefreshTask = nil
                    self.isRefreshing = false
                }
            }

            do {
                async let activeReq = activeClient.tasks(active: true, offset: 0)
                async let recentReq = activeClient.tasks(active: false, offset: 0)
                let (active, recent) = try await (activeReq, recentReq)
                guard !Task.isCancelled, self.client === activeClient else { return }

                var didMutateTasks = false
                if !Self.areTaskListsEquivalent(self.activeTasks, active.items) {
                    self.activeTasks = active.items
                    didMutateTasks = true
                }
                if !Self.areTaskListsEquivalent(self.recentTasks, recent.items) {
                    self.recentTasks = recent.items
                    didMutateTasks = true
                }

                if !self.optimisticTasks.isEmpty {
                    let serverRefs = Set(active.items.map(\.taskRef)).union(recent.items.map(\.taskRef))
                    let beforeCount = self.optimisticTasks.count
                    self.optimisticTasks.removeAll { serverRefs.contains($0.taskRef) }
                    if self.optimisticTasks.count != beforeCount {
                        didMutateTasks = true
                    }
                }

                self.notifications.processTasks(active.items + recent.items) { [weak self] task in
                    self?.threadTitle(for: task) ?? task.remoteDisplayTitle
                }
                self.notifications.syncBadgeCount(self.inboxUnreadCount)

                self.consecutiveFailures = 0
                self.hasCompletedLiveSyncInSession = true
                if self.connectionState != .connected {
                    self.connectionState = .connected
                }
                self.lastSyncedAt = Date()
                if didMutateTasks {
                    self.schedulePersistedSnapshotSave()
                }
            } catch {
                guard !Task.isCancelled, self.client === activeClient else { return }
                self.consecutiveFailures += 1

                if let clientErr = error as? RemoteClientError, clientErr == .unauthorized {
                    self.connectionState = .degraded(error.localizedDescription)
                    return
                }

                // Anti-flicker grace window: when cached or previously synced data is already visible,
                // absorb a single transient wake-up / Tailscale tunnel hiccup and retry in 450ms
                // before flashing the "Hub unreachable" banner.
                let hasUsableData = self.lastSyncedAt != nil
                    || !self.activeTasks.isEmpty
                    || !self.recentTasks.isEmpty
                if !hasUsableData || self.consecutiveFailures >= 2 {
                    let nextState: ConnectionState = .degraded(error.localizedDescription)
                    if self.connectionState != nextState {
                        self.connectionState = nextState
                    }
                }
            }
        }

        activeRefreshTask = task
        await task.value
    }

    private func launchAuxiliaryRefreshesIfNeeded(using activeClient: RemoteHubClient, force: Bool) {
        let now = Date()

        // 1. Server-side archives (fast SQLite on Hub)
        if archivesTaskInFlight == nil,
           force || now.timeIntervalSince(lastArchivesFetchedAt) >= Self.archivesAutoPollInterval {
            archivesTaskInFlight = Task { @MainActor [weak self] in
                defer { self?.archivesTaskInFlight = nil }
                guard let page = try? await activeClient.archives(),
                      !Task.isCancelled,
                      let self,
                      self.client === activeClient else { return }
                self.lastArchivesFetchedAt = Date()
                var changed = false
                if self.remoteArchives != page.items {
                    self.remoteArchives = page.items
                    changed = true
                }
                let serverSet = Set(page.items.map(\.taskRef))
                let nextLocal = self.localArchivedRefs.subtracting(serverSet)
                if nextLocal != self.localArchivedRefs {
                    self.localArchivedRefs = nextLocal
                    self.persistLocalArchives()
                    changed = true
                }
                if changed {
                    self.notifications.syncBadgeCount(self.inboxUnreadCount)
                    self.schedulePersistedSnapshotSave()
                }
            }
        }

        // 2. Federated node status (`GET /v1/nodes?node=all` — may fan out over SSH on Hub)
        if nodesTaskInFlight == nil,
           force || nodesSnapshot == nil || now.timeIntervalSince(lastNodesFetchedAt) >= Self.nodesAutoPollInterval {
            nodesTaskInFlight = Task { @MainActor [weak self] in
                defer { self?.nodesTaskInFlight = nil }
                guard let nodes = try? await activeClient.nodes(node: "all"),
                      !Task.isCancelled,
                      let self,
                      self.client === activeClient else { return }
                self.lastNodesFetchedAt = Date()
                if self.nodesSnapshot != nodes {
                    self.nodesSnapshot = nodes
                    self.schedulePersistedSnapshotSave()
                }
            }
        }

        // 3. Proactive Cruise proposals & state (`GET /v1/cruise` — may fan out over SSH on Hub)
        if cruiseTaskInFlight == nil,
           force || now.timeIntervalSince(lastCruiseFetchedAt) >= Self.cruiseAutoPollInterval {
            cruiseTaskInFlight = Task { @MainActor [weak self] in
                defer { self?.cruiseTaskInFlight = nil }
                guard let snap = try? await activeClient.cruiseState(),
                      !Task.isCancelled,
                      let self,
                      self.client === activeClient else { return }
                self.lastCruiseFetchedAt = Date()
                self.applyCruiseSnapshot(snap, allowConfigOverride: !self.cruiseMutationInFlight)
            }
        }

        // 4. Memory Capsules (`GET /v1/capsules` — rarely changes)
        if capsulesTaskInFlight == nil,
           force || now.timeIntervalSince(lastCapsulesFetchedAt) >= Self.capsulesAutoPollInterval {
            capsulesTaskInFlight = Task { @MainActor [weak self] in
                defer { self?.capsulesTaskInFlight = nil }
                guard let fetched = try? await activeClient.capsules(),
                      !fetched.isEmpty,
                      !Task.isCancelled,
                      let self,
                      self.client === activeClient else { return }
                self.lastCapsulesFetchedAt = Date()
                if self.capsules != fetched {
                    self.capsules = fetched
                    self.schedulePersistedSnapshotSave()
                }
            }
        }
    }

    /// Compares two task arrays for UI-meaningful equality while ignoring per-response server wall-clock
    /// `observedAt` stamps so idle polls produce zero `@Observable` view invalidations.
    private static func areTaskListsEquivalent(_ lhs: [ObservedTask], _ rhs: [ObservedTask]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) where !isTaskEquivalent(a, b) {
            return false
        }
        return true
    }

    private static func isTaskEquivalent(_ a: ObservedTask, _ b: ObservedTask) -> Bool {
        guard a.taskRef == b.taskRef,
              a.executionRef == b.executionRef,
              a.state == b.state,
              a.stage == b.stage,
              a.executionState == b.executionState,
              a.executionStage == b.executionStage else {
            return false
        }
        guard a.title == b.title,
              a.host == b.host,
              a.project == b.project,
              a.codexRunning == b.codexRunning,
              a.retryRequired == b.retryRequired,
              a.elapsedSeconds == b.elapsedSeconds,
              a.progressPercent == b.progressPercent else {
            return false
        }
        guard a.currentActivity.kind == b.currentActivity.kind,
              a.currentActivity.label == b.currentActivity.label,
              a.blocker?.code == b.blocker?.code,
              a.blocker?.message == b.blocker?.message else {
            return false
        }
        guard a.timestamps.updatedAt == b.timestamps.updatedAt,
              a.timestamps.lastProgressAt == b.timestamps.lastProgressAt,
              a.timestamps.completedAt == b.timestamps.completedAt,
              a.timestamps.startedAt == b.timestamps.startedAt else {
            return false
        }
        guard a.finalResult == b.finalResult,
              a.parentTaskId == b.parentTaskId,
              a.tmuxSession == b.tmuxSession,
              a.pendingQuestion == b.pendingQuestion,
              a.capsuleId == b.capsuleId,
              a.readOnly == b.readOnly,
              a.routing.provider.identifier == b.routing.provider.identifier,
              a.routing.host.identifier == b.routing.host.identifier else {
            return false
        }
        return a.jobs == b.jobs
    }

    // MARK: - Task Detail, Live Activity Stream & Control

    public func fetchTaskDetail(_ taskRef: String) async throws -> ObservedTask {
        let resolvedRef = resolvedTempRefMap[taskRef] ?? taskRef
        if isDemoMode {
            if let match = liveSnapshot(for: resolvedRef) {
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
        ensureLookupMaps()
        for attempt in 0..<8 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 550_000_000)
            }
            await performRefresh(forceAuxiliary: false)
            ensureLookupMaps()
            if activeByRefCache[taskRef] != nil || recentByRefCache[taskRef] != nil {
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
            await performRefresh(forceAuxiliary: false)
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
        await performRefresh(forceAuxiliary: false)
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
        await performRefresh(forceAuxiliary: false)
        return response
    }
}
