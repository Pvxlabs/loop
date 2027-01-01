import Foundation
import Combine

enum DisplayState: String {
    case blocked = "BLOCKED"
    case running = "RUNNING"
    case passed = "PASS"
    case idle = "IDLE"
    case unknown = "UNKNOWN"
}

extension ObservedTask {
    var displayState: DisplayState {
        switch monitorStatus {
        case .blocked, .failed: return .blocked
        case .completed: return resultPassed ? .passed : .idle
        case .cancelled: return .idle
        case .running: return .running
        case .unknown: return state == "QUEUED" ? .idle : .unknown
        }
    }

    var primaryLabel: String { title?.isEmpty == false ? title! : taskRef }

    /// User-facing progress string. The canonical reason for a missing denominator is
    /// presented in a tooltip, never as the primary label.
    var progressLabel: String {
        switch progressPresentation {
        case .determinate(let label, let done, let total): return "\(label) · \(done) / \(total)"
        case .indeterminate(let label, _): return label
        case .lifecycle(let label): return label
        }
    }

    var progressReason: String { ProgressPresentation.unavailableReason }
}

enum ConnectionState: Equatable {
    case setup, loading, connected, degraded, stale, error(String)
}

enum TimeWindow: String, CaseIterable, Identifiable {
    case all = "All", hour = "1h", day = "24h", week = "7d"

    var id: String { rawValue }
    var minutes: Int? {
        switch self {
        case .all: return nil
        case .hour: return 60
        case .day: return 1440
        case .week: return 10080
        }
    }
}

enum ExecutionOrder: String, CaseIterable, Identifiable {
    case activity = "Latest activity", newest = "Newest first", oldest = "Oldest first"
    var id: String { rawValue }

    func ordered(_ tasks: [ObservedTask]) -> [ObservedTask] {
        tasks.sorted { lhs, rhs in
            let left = self == .activity ? (lhs.lastProgressDate ?? lhs.startedDate) : lhs.startedDate
            let right = self == .activity ? (rhs.lastProgressDate ?? rhs.startedDate) : rhs.startedDate
            if left == right { return lhs.taskRef < rhs.taskRef }
            guard let left else { return false }
            guard let right else { return true }
            return self == .oldest ? left < right : left > right
        }
    }
}

struct TaskGroup: Identifiable {
    let id: String
    let title: String?
    let tasks: [ObservedTask]
}

struct FilterOption: Identifiable, Hashable {
    let name: String
    let count: Int
    var id: String { name }
}

/// One conversation thread row for the merged sidebar. `id` is the stable thread identity
/// (tmux session, task root, or external execution), never a single execution.
struct SidebarThreadSnapshot {
    let id: String
    let title: String
    let task: ObservedTask
    let runningOrderDate: Date?

    init(id: String, title: String, task: ObservedTask, runningOrderDate: Date? = nil) {
        self.id = id
        self.title = title
        self.task = task
        self.runningOrderDate = runningOrderDate
    }
}

struct AdoptedCruiseDraft: Equatable, Sendable {
    let id: UUID
    let proposalID: String
    let capsuleID: String
    let actionPrompt: String
    let repoHints: [String]
    let readOnly: Bool

    init(
        id: UUID = UUID(),
        proposalID: String,
        capsuleID: String,
        actionPrompt: String,
        repoHints: [String] = [],
        readOnly: Bool = false
    ) {
        self.id = id
        self.proposalID = proposalID
        self.capsuleID = capsuleID
        self.actionPrompt = actionPrompt
        self.repoHints = repoHints
        self.readOnly = readOnly
    }
}

private struct ConversationThreadRecord {
    let id: String
    /// Chronological turns from oldest (`Turn 1`) to newest (`Turn N`).
    let turns: [ObservedTask]
    var rootTurn: ObservedTask { turns.first! }
    /// A thread with any still-live turn is a running thread: the sidebar row
    /// must read Running and live in the Running group, even when a later turn
    /// is momentarily waiting for input or a retry.
    var latestTurn: ObservedTask {
        if let live = turns.last(where: \.isLiveTurn) { return live }
        return turns.last!
    }
}

/// Low-frequency control-plane store for Memory Capsules, Cruise 2.0, and Routing Policy.
/// Isolated from `MonitorStore`'s 2-second task/event polling so `MemoryView`,
/// `MemoryCapsuleInspectorView`, and `CruiseView` incur zero redraws while background tasks run.
@MainActor
final class CapsuleCruiseStore: ObservableObject {
    @Published fileprivate(set) var capsules: [MemoryCapsule] = MemoryCapsule.builtinDefaults
    @Published fileprivate(set) var isMutatingCapsule = false
    @Published fileprivate(set) var capsuleError: String? = nil
    @Published fileprivate(set) var routingPolicy: RoutingPolicy = .defaultPolicy
    @Published fileprivate(set) var routingPolicyError: String? = nil
    @Published fileprivate(set) var cruiseConfig: CruiseConfig = .defaultConfig
    @Published fileprivate(set) var cruiseProposals: [CruiseProposal] = []
    @Published fileprivate(set) var cruiseLastRuns: [String: CruiseRunStatus] = [:]
    @Published fileprivate(set) var cruiseRunningCapsules: Set<String> = []
    @Published fileprivate(set) var cruiseActivated: Bool = false
    @Published fileprivate(set) var cruiseError: String? = nil
    @Published fileprivate(set) var learningProposalID: String? = nil
    @Published fileprivate(set) var cruiseSkillFeedback: String? = nil
    @Published fileprivate(set) var stagedCruiseDraft: AdoptedCruiseDraft? = nil
}

@MainActor
final class MonitorStore: ObservableObject {
    let domainStore = CapsuleCruiseStore()
    // Canonical pages
    @Published private(set) var active: [ObservedTask] = [] { didSet { bumpDataRevision() } }
    @Published private(set) var recent: [ObservedTask] = [] { didSet { bumpDataRevision() } }
    @Published private(set) var selected: ObservedTask?
    @Published private(set) var events: [ObserverEvent] = []
    @Published private(set) var eventCoverage = "UNKNOWN"
    @Published private(set) var eventHasMore = false
    @Published private(set) var activeNextOffset: Int?
    @Published private(set) var recentNextOffset: Int?
    @Published private(set) var health: ObserverHealth?
    /// Non-`@Published` heartbeat timestamps so silent 2s polls never force full-window redraws.
    private(set) var lastSuccessfulFetch: Date?
    private(set) var lastObservedAt: String?
    @Published private(set) var errorCategory: String?
    private(set) var isRefreshing = false
    @Published private(set) var endpointText: String { didSet { bumpDataRevision() } }
    @Published private(set) var linkedDeviceID: String?
    @Published private(set) var linkedDeviceName: String?
    @Published private(set) var additionalNodes: [ManualObserverNode] = []
    var credentialAccount: String { linkedDeviceID.map { "device:\($0)" } ?? "p620-observer" }
    @Published private(set) var syntheticScenario: SyntheticScenario? { didSet { bumpDataRevision() } }

    // Presentation state
    @Published var view: MonitorView = .recent
    @Published var searchText = ""
    @Published var projectFilter: String?
    @Published var hostFilter: String?
    @Published var timeWindow: TimeWindow = .all
    @Published var executionOrder: ExecutionOrder = .activity
    @Published var settingsPresented = false
    @Published private(set) var selectedRef: String?
    @Published private(set) var selectedExecutionRef: String?
    @Published private(set) var selectedDetailIncomplete = false
    @Published private(set) var localArchives: [LocalArchiveEntry] { didSet { bumpDataRevision() } }
    /// Server-side archive snapshot; empty until a newer Observer answers.
    @Published private(set) var remoteArchives: [RemoteArchiveEntry] = [] { didSet { bumpDataRevision() } }
    /// True when the connected Observer persists archives (`/v1/archives`).
    @Published private(set) var archiveSyncActive = false { didSet { bumpDataRevision() } }
    /// Available Memory Capsules fetched from `GET /v1/capsules` (seeded with built-in defaults).
    private(set) var capsules: [MemoryCapsule] {
        get { domainStore.capsules }
        set { domainStore.capsules = newValue }
    }
    private(set) var isMutatingCapsule: Bool {
        get { domainStore.isMutatingCapsule }
        set { domainStore.isMutatingCapsule = newValue }
    }
    private(set) var capsuleError: String? {
        get { domainStore.capsuleError }
        set { domainStore.capsuleError = newValue }
    }
    /// Hot-reloadable control-plane model routing policy (`/v1/routing/policy`).
    private(set) var routingPolicy: RoutingPolicy {
        get { domainStore.routingPolicy }
        set { domainStore.routingPolicy = newValue }
    }
    private(set) var routingPolicyError: String? {
        get { domainStore.routingPolicyError }
        set { domainStore.routingPolicyError = newValue }
    }
    /// Proactive Cruise configuration, proposals, and per-capsule run status (`/v1/cruise`).
    private(set) var cruiseConfig: CruiseConfig {
        get { domainStore.cruiseConfig }
        set { domainStore.cruiseConfig = newValue }
    }
    private(set) var cruiseProposals: [CruiseProposal] {
        get { domainStore.cruiseProposals }
        set { domainStore.cruiseProposals = newValue }
    }
    private(set) var cruiseLastRuns: [String: CruiseRunStatus] {
        get { domainStore.cruiseLastRuns }
        set { domainStore.cruiseLastRuns = newValue }
    }
    private(set) var cruiseRunningCapsules: Set<String> {
        get { domainStore.cruiseRunningCapsules }
        set { domainStore.cruiseRunningCapsules = newValue }
    }
    private(set) var cruiseActivated: Bool {
        get { domainStore.cruiseActivated }
        set { domainStore.cruiseActivated = newValue }
    }
    private(set) var cruiseError: String? {
        get { domainStore.cruiseError }
        set { domainStore.cruiseError = newValue }
    }
    private(set) var learningProposalID: String? {
        get { domainStore.learningProposalID }
        set { domainStore.learningProposalID = newValue }
    }
    private(set) var cruiseSkillFeedback: String? {
        get { domainStore.cruiseSkillFeedback }
        set { domainStore.cruiseSkillFeedback = newValue }
    }
    private(set) var stagedCruiseDraft: AdoptedCruiseDraft? {
        get { domainStore.stagedCruiseDraft }
        set { domainStore.stagedCruiseDraft = newValue }
    }
    @Published private(set) var navigationHistory: [NavigationEntry] = []
    @Published private(set) var navigationIndex: Int?
    /// Distilled concise titles (~10 CJK chars) extracted from P620 task transcripts.
    @Published private(set) var derivedTitles: [String: String] = [:] { didSet { bumpDataRevision() } }
    /// User-edited custom titles (highest priority, preserved verbatim).
    @Published private(set) var customTitles: [String: String] = [:] { didSet { bumpDataRevision() } }
    /// Permanently dismissed archived entries (hidden from both Archived list and sidebar).
    @Published private(set) var dismissedArchiveKeys: Set<String> = [] { didSet { bumpDataRevision() } }

    private let now: () -> Date
    private let lowPowerMode: () -> Bool
    private let defaults: UserDefaults
    private static let archiveKey = "monitor.localArchives.v1"
    private static let dismissedArchivesKey = "monitor.dismissedArchives.v1"
    private static let archiveMigrationKey = "monitor.archives.migrated.v1."
    private static let additionalNodesKey = "monitor.additionalNodes.v1"
    private static let derivedTitlesKey = "monitor.derivedTitles.v2"
    private static let customTitlesKey = "monitor.customTitles.v1"
    private static let maxDerivedTitles = 300

    var activityService: (any ActivityServing)? { service as? any ActivityServing }
    var observationService: (any NetworkObservationServing)? { networkService }
    /// Current endpoint's app-release channel; `nil` for synthetic sources.
    var appUpdateService: (any AppUpdateServing)? { service as? any AppUpdateServing }
    var capsuleService: (any CapsuleServing)? { service as? any CapsuleServing }
    var cruiseService: (any CruiseServing)? { service as? any CruiseServing }
    var routingPolicyService: (any RoutingPolicyServing)? { service as? any RoutingPolicyServing }
    var isCruiseActiveOrRunning: Bool { cruiseActivated || !cruiseRunningCapsules.isEmpty }
    var activitySource: String { archiveSource }

    private var service: (any ObserverServing)?
    private var networkService: (any NetworkObservationServing)?
    private var networkObservations: [NetworkObservation] = [] { didSet { bumpDataRevision() } }
    private var observationRows: [ObservedTask] = []
    private var pollTask: Task<Void, Never>?
    private var activeCruiseTask: Task<Void, Never>?
    private var pollSleepTask: Task<Void, Never>?
    private var activeRefreshTask: Task<Void, Never>?
    private var needsAnotherRefresh = false
    private var pendingExplicitRefresh = false
    private var forceFullNextRefresh = true
    private var lastFullRefreshAt: Date?
    private var lastActivePollIdentities: Set<String> = []
    private var titleExtractionTask: Task<Void, Never>?
    private var titleExtractionInFlight: Set<String> = []
    private var titleExtractionAttempts: [String: Date] = [:]
    private var turnMetaCancellable: AnyCancellable?
    private var domainStoreCancellable: AnyCancellable?
    private var eventCursor: String?
    private var selectionToken = 0
    private var sourceToken = 0
    private var listRequestGeneration = 0
    private var authFailed = false
    private var failureCount = 0
    private var failed = false

    // Memoized O(1) derived graph cache
    private var dataRevision: UInt64 = 1
    private var cachedDerivedKey: String = ""
    private var cachedAllTasks: [ObservedTask] = []
    private var cachedArchivedWildcardRefs: Set<String> = []
    private var cachedArchivedExactKeys: Set<String> = []
    private var cachedThreadIndex: (
        threads: [ConversationThreadRecord],
        byIdentity: [String: ConversationThreadRecord],
        byTaskRef: [String: ConversationThreadRecord]
    ) = ([], [:], [:])
    private var cachedSidebarSnapshot: [SidebarThreadSnapshot] = []

    private func bumpDataRevision() {
        dataRevision &+= 1
    }

    init(service: (any ObserverServing)? = nil, defaults: UserDefaults = .standard,
         networkService: (any NetworkObservationServing)? = nil,
         now: @escaping () -> Date = Date.init,
         lowPowerMode: @escaping () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }) {
        self.now = now
        self.lowPowerMode = lowPowerMode
        self.defaults = defaults
        localArchives = defaults.data(forKey: Self.archiveKey)
            .flatMap { try? JSONDecoder().decode([LocalArchiveEntry].self, from: $0) } ?? []
        let decodedNodes = defaults.data(forKey: Self.additionalNodesKey)
            .flatMap { try? JSONDecoder().decode([ManualObserverNode].self, from: $0) } ?? []
        additionalNodes = decodedNodes
        derivedTitles = defaults.data(forKey: Self.derivedTitlesKey)
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        customTitles = defaults.data(forKey: Self.customTitlesKey)
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        dismissedArchiveKeys = Set(defaults.stringArray(forKey: Self.dismissedArchivesKey) ?? [])
        self.service = service
        self.networkService = networkService ?? (service as? any NetworkObservationServing)
        var loadedEndpoint = defaults.string(forKey: "monitor.endpoint") ?? ""
        if service == nil,
           loadedEndpoint.contains(".tail"),
           !loadedEndpoint.contains(".ts.net"),
           let prefixRange = loadedEndpoint.range(of: ".tail") {
            let hostPrefix = String(loadedEndpoint[..<prefixRange.lowerBound])
            let tailnetSuffix: String = decodedNodes.compactMap { URL(string: $0.endpoint)?.host }
                .first(where: { $0.contains(".tail") && $0.hasSuffix(".ts.net") })
                .flatMap { h in h.range(of: ".tail").map { String(h[$0.lowerBound...]) } }
                ?? ".tail691100.ts.net"
            loadedEndpoint = "\(hostPrefix)\(tailnetSuffix):18789"
            defaults.set(loadedEndpoint, forKey: "monitor.endpoint")
            defaults.set(loadedEndpoint, forKey: "monitor.manualEndpoint")
        }
        endpointText = loadedEndpoint
        linkedDeviceID = defaults.string(forKey: "monitor.deviceID")
        linkedDeviceName = defaults.string(forKey: "monitor.deviceName")
        if service == nil {
            let built = buildLiveService()
            self.service = built
            self.networkService = built as? any NetworkObservationServing
        }
        turnMetaCancellable = ConversationTurnStore.shared.$revision
            .dropFirst()
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
        domainStoreCancellable = domainStore.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }

    // MARK: - Derived state (Memoized O(1) per revision)

    private func ensureDerivedCache() {
        let currentFreshness = freshness
        let turnRev = ConversationTurnStore.shared.revision
        let key = "\(dataRevision):\(turnRev):\(currentFreshness)"
        guard cachedDerivedKey != key else { return }

        let src = archiveSource
        var wildcardRefs = Set<String>()
        var exactKeys = Set<String>()
        var nilExecLocalRefs = Set<String>()

        let prefix = "\(src)\u{0}"
        for dismissed in dismissedArchiveKeys where dismissed.hasPrefix(prefix) {
            wildcardRefs.insert(String(dismissed.dropFirst(prefix.count)))
        }
        for entry in localArchives where entry.source == src {
            if let exec = entry.executionRef {
                exactKeys.insert("\(entry.taskRef)\u{1F}\(exec)")
            } else {
                nilExecLocalRefs.insert(entry.taskRef)
            }
        }
        if archiveSyncActive {
            for entry in remoteArchives {
                if let exec = entry.executionRef {
                    exactKeys.insert("\(entry.taskRef)\u{1F}\(exec)")
                } else {
                    wildcardRefs.insert(entry.taskRef)
                }
            }
        }

        // Drop old terminal snapshots of an execution the active page reports
        // live right now. The 30s recent cache otherwise keeps painting the
        // previous COMPLETED/FAILED snapshot over the new RUNNING one.
        let recentForMerge = Self.dropSupersededRecent(active: active, recent: recent)
        let mergedAll = Self.merge(active + recentForMerge).filter {
            !NetworkObservationAdapter.supersedesAdoption($0, observations: networkObservations)
        }

        func archivedFast(_ task: ObservedTask) -> Bool {
            if task.status(freshness: currentFreshness) == .running && task.stage != "IDLE" {
                return false
            }
            if wildcardRefs.contains(task.taskRef) { return true }
            if let exec = task.executionRef {
                return exactKeys.contains("\(task.taskRef)\u{1F}\(exec)")
            }
            return nilExecLocalRefs.contains(task.taskRef)
        }

        let unarchived = mergedAll.filter { !archivedFast($0) }
        let threadIdx = Self.buildConversationThreads(from: unarchived)

        cachedArchivedWildcardRefs = wildcardRefs
        cachedArchivedExactKeys = exactKeys.union(nilExecLocalRefs.map { "\($0)\u{1F}" })
        cachedAllTasks = mergedAll
        cachedThreadIndex = threadIdx
        cachedDerivedKey = key
        let turnStore = ConversationTurnStore.shared
        cachedSidebarSnapshot = threadIdx.threads.compactMap { record -> SidebarThreadSnapshot? in
            let representative = Self.partitionTurns(record.turns, fallback: record.latestTurn).primaryTurn
            guard !archivedFast(representative) && !archivedFast(record.latestTurn) else { return nil }
            let root = record.turns.first ?? representative
            return SidebarThreadSnapshot(
                id: record.id,
                title: resolvedTitle(for: root, latest: representative),
                task: representative,
                runningOrderDate: Self.computeRunningOrderDate(
                    threadID: record.id,
                    turns: record.turns,
                    turnStore: turnStore
                )
            )
        }
    }

    /// Rows are executions, not just task names. A task can have a historical terminal
    /// execution in the recent page while a newer execution is active. Merge exact
    /// identities by observation freshness and keep different executions separate.
    var allTasks: [ObservedTask] {
        ensureDerivedCache()
        return cachedAllTasks
    }

    private var archiveSource: String {
        syntheticScenario.map { "synthetic:\($0.rawValue)" } ?? endpointText
    }

    private static func dismissedKey(source: String, taskRef: String) -> String {
        "\(source)\u{0}\(taskRef)"
    }

    var currentArchives: [LocalArchiveEntry] {
        localArchives.filter {
            $0.source == archiveSource
                && !dismissedArchiveKeys.contains(Self.dismissedKey(source: $0.source, taskRef: $0.taskRef))
        }
    }

    func isLocallyArchived(_ task: ObservedTask) -> Bool {
        if status(of: task) == .running && task.stage != "IDLE" { return false }
        ensureDerivedCache()
        if cachedArchivedWildcardRefs.contains(task.taskRef) { return true }
        return cachedArchivedExactKeys.contains("\(task.taskRef)\u{1F}\(task.executionRef ?? "")")
    }

    func canArchive(_ task: ObservedTask) -> Bool {
        let s = status(of: task)
        return s.canArchiveLocally || (s == .running && task.stage == "IDLE")
    }

    func archiveLocally(_ task: ObservedTask) {
        let turns = conversationTurns(for: task)
        let archivable = turns.filter { canArchive($0) && !isLocallyArchived($0) }
        guard !archivable.isEmpty else { return }
        let archivedSelection = isSelectedThread(task)
        var created: [LocalArchiveEntry] = []
        for item in archivable {
            dismissedArchiveKeys.remove(Self.dismissedKey(source: archiveSource, taskRef: item.taskRef))
            let entry = LocalArchiveEntry(
                id: UUID(),
                source: archiveSource,
                taskRef: item.taskRef,
                executionRef: item.executionRef,
                title: threadTitle(for: task),
                archivedAt: Self.isoNow(now())
            )
            localArchives.append(entry)
            created.append(entry)
            removeHistory(for: item.taskRef)
        }
        persistArchives()
        persistDismissedArchives()
        if archivedSelection {
            selectionToken += 1
            clearSelection()
        }
        // Optimistic: the local list updates immediately; the P620 write runs
        // in the background and is ignored by older read-only Observers.
        uploadArchives(created)
    }

    func restoreLocalArchive(_ id: UUID) {
        guard let entry = localArchives.first(where: { $0.id == id }) else { return }
        dismissedArchiveKeys.remove(Self.dismissedKey(source: entry.source, taskRef: entry.taskRef))
        localArchives.removeAll { $0.id == id }
        persistArchives()
        persistDismissedArchives()
        uploadRestore(entry)
    }

    /// Permanently removes an archived conversation from the Archived list while
    /// keeping it hidden from the active/recent sidebar.
    func deleteLocalArchive(_ id: UUID) {
        guard let entry = localArchives.first(where: { $0.id == id }) else { return }
        dismissedArchiveKeys.insert(Self.dismissedKey(source: entry.source, taskRef: entry.taskRef))
        localArchives.removeAll { $0.id == id }
        persistArchives()
        persistDismissedArchives()
    }

    private func persistArchives() {
        guard let data = try? JSONEncoder().encode(localArchives) else { return }
        defaults.set(data, forKey: Self.archiveKey)
    }

    private func persistDismissedArchives() {
        defaults.set(Array(dismissedArchiveKeys).sorted(), forKey: Self.dismissedArchivesKey)
    }

    // MARK: - Remote archive synchronisation

    private func syncArchives(using service: any ObserverServing) async {
        guard syntheticScenario == nil,
              let sync = service as? any ArchiveSyncServing else {
            return
        }
        do {
            let page = try await sync.archives()
            if remoteArchives != page.items { remoteArchives = page.items }
            if !archiveSyncActive { archiveSyncActive = true }
            mergeRemoteArchives(page.items)
            await migrateLocalArchivesIfNeeded(using: sync)
        } catch MonitorError.server(404), MonitorError.server(405) {
            if archiveSyncActive { archiveSyncActive = false }
            if !remoteArchives.isEmpty { remoteArchives = [] }
        } catch {
            // Archive sync must never fail the task list refresh.
        }
    }

    func refreshCapsules() async {
        guard let service else { return }
        await syncCapsules(using: service)
    }

    private func syncCapsules(using service: any ObserverServing) async {
        guard syntheticScenario == nil,
              let provider = service as? any CapsuleServing else {
            return
        }
        do {
            let fetched = try await provider.fetchCapsules()
            if !fetched.isEmpty && capsules != fetched {
                capsules = fetched
            }
        } catch {
            // Older Observers or transient network faults keep builtin defaults.
        }
    }

    @discardableResult
    func upsertCapsule(_ capsule: MemoryCapsule) async -> Bool {
        isMutatingCapsule = true
        capsuleError = nil
        defer { isMutatingCapsule = false }

        if syntheticScenario != nil {
            let cleanID = capsule.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedID = cleanID.isEmpty
                ? capsule.name.lowercased().replacingOccurrences(of: " ", with: "-")
                : cleanID
            let next = MemoryCapsule(
                id: resolvedID,
                name: capsule.name,
                icon: capsule.icon.isEmpty ? "sparkles" : capsule.icon,
                origin: capsule.origin,
                description: capsule.description,
                repos: capsule.repos,
                memoryProjects: capsule.memoryProjects,
                mcps: capsule.mcps,
                skillsAndRunbooks: capsule.skillsAndRunbooks,
                routingHint: capsule.routingHint,
                keywords: capsule.keywords,
                useCount: capsule.useCount,
                updatedAt: ISO8601DateFormatter().string(from: Date()),
                preferenceSignals: capsule.preferenceSignals,
                repoFacts: capsule.repoFacts
            )
            if let idx = capsules.firstIndex(where: { $0.id == resolvedID }) {
                capsules[idx] = next
            } else {
                capsules.append(next)
            }
            return true
        }

        guard let provider = capsuleService else {
            capsuleError = "Observer 不可用"
            return false
        }
        do {
            let updated = try await provider.upsertCapsule(capsule)
            if !updated.isEmpty {
                capsules = updated
            } else {
                await refreshCapsules()
            }
            return true
        } catch {
            capsuleError = Self.category(error)
            return false
        }
    }

    @discardableResult
    func deleteCapsule(id: String) async -> Bool {
        isMutatingCapsule = true
        capsuleError = nil
        defer { isMutatingCapsule = false }

        if syntheticScenario != nil {
            if let target = capsules.first(where: { $0.id == id }), target.origin == .builtin {
                capsuleError = "内置记忆体不可删除"
                return false
            }
            capsules.removeAll { $0.id == id }
            return true
        }

        guard let provider = capsuleService else {
            capsuleError = "Observer 不可用"
            return false
        }
        do {
            let updated = try await provider.deleteCapsule(id: id)
            if !updated.isEmpty {
                capsules = updated
            } else {
                await refreshCapsules()
            }
            return true
        } catch MonitorError.server(403) {
            capsuleError = "内置记忆体受保护，不可删除"
            return false
        } catch {
            capsuleError = Self.category(error)
            return false
        }
    }

    func pendingCruiseProposals(for capsuleID: String = "auto") -> [CruiseProposal] {
        let target = capsuleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if target.isEmpty || target.caseInsensitiveCompare("auto") == .orderedSame {
            return Array(
                cruiseProposals
                    .filter { $0.status.lowercased() == "pending" }
                    .prefix(2)
            )
        }
        return Array(
            cruiseProposals
                .filter { $0.capsuleId == target && $0.status.lowercased() == "pending" }
                .prefix(2)
        )
    }

    func toggleCruiseActivation(capsuleID: String = "auto") {
        if isCruiseActiveOrRunning {
            cruiseActivated = false
            activeCruiseTask?.cancel()
            activeCruiseTask = nil
            cruiseRunningCapsules.removeAll()
            if cruiseConfig.autoIdleEnabled {
                var updated = cruiseConfig
                updated.autoIdleEnabled = false
                Task { [weak self] in
                    await self?.updateCruiseConfig(updated)
                }
            }
        } else {
            cruiseActivated = true
            activeCruiseTask?.cancel()
            var updated = cruiseConfig
            updated.autoIdleEnabled = true
            if updated.frequency.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "manual" {
                updated.frequency = "hourly"
            }
            activeCruiseTask = Task { [weak self] in
                guard let self else { return }
                await self.updateCruiseConfig(updated)
                guard !Task.isCancelled else { return }
                await self.triggerCruiseRun(capsuleID: capsuleID)
            }
        }
    }

    func refreshRoutingPolicy() async {
        guard let service else { return }
        await syncRoutingPolicy(using: service)
    }

    private func syncRoutingPolicy(using service: any ObserverServing) async {
        guard syntheticScenario == nil,
              let provider = service as? any RoutingPolicyServing else {
            return
        }
        do {
            let fetched = try await provider.fetchRoutingPolicy()
            if routingPolicy != fetched {
                routingPolicy = fetched
            }
            routingPolicyError = nil
            CLIModelPreset.applyRoutingPolicy(fetched)
        } catch {
            // Older Observers without /v1/routing/policy keep built-in defaultPolicy.
        }
    }

    func updateRoutingPolicy(_ next: RoutingPolicy) async {
        let previous = routingPolicy
        routingPolicy = next
        routingPolicyError = nil
        CLIModelPreset.applyRoutingPolicy(next)
        guard let provider = routingPolicyService, syntheticScenario == nil else { return }
        do {
            let saved = try await provider.updateRoutingPolicy(next)
            routingPolicy = saved
            CLIModelPreset.applyRoutingPolicy(saved)
        } catch {
            routingPolicy = previous
            CLIModelPreset.applyRoutingPolicy(previous)
            routingPolicyError = Self.category(error)
        }
    }

    func refreshCruise(capsuleID: String? = nil) async {
        guard let service else { return }
        await syncCruise(using: service, capsuleID: capsuleID)
    }

    private func syncCruise(using service: any ObserverServing, capsuleID: String? = nil) async {
        guard syntheticScenario == nil,
              let provider = service as? any CruiseServing else {
            return
        }
        do {
            let snap = try await provider.fetchCruise(capsuleID: capsuleID)
            applyCruiseSnapshot(snap)
        } catch {
            // Older Observers without /v1/cruise keep default empty state.
        }
    }

    func updateCruiseConfig(_ config: CruiseConfig) async {
        let previous = cruiseConfig
        cruiseConfig = config
        cruiseError = nil
        guard let provider = cruiseService, syntheticScenario == nil else { return }
        do {
            let snap = try await provider.updateCruiseConfig(config)
            applyCruiseSnapshot(snap)
        } catch {
            cruiseConfig = previous
            cruiseError = Self.category(error)
        }
    }

    func triggerCruiseRun(capsuleID: String = "auto", lane: String? = nil) async {
        let trimmed = capsuleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = trimmed.isEmpty ? "auto" : trimmed
        guard !cruiseRunningCapsules.contains(target) else { return }
        guard let provider = cruiseService, syntheticScenario == nil else { return }
        cruiseRunningCapsules.insert(target)
        cruiseError = nil
        defer { cruiseRunningCapsules.remove(target) }
        do {
            let snap = try await provider.triggerCruiseRun(capsuleID: target, lane: lane)
            guard !Task.isCancelled else { return }
            applyCruiseSnapshot(snap)
            await refreshCapsules()
        } catch is CancellationError {
            // Cancelled when user turns off cruise activation.
        } catch {
            if !Task.isCancelled {
                cruiseError = Self.category(error)
            }
        }
    }

    func decideCruiseProposal(id: String, decision: String, reason: String? = nil) async {
        guard let provider = cruiseService, syntheticScenario == nil else { return }
        cruiseError = nil
        do {
            let snap = try await provider.decideCruiseProposal(id: id, decision: decision, reason: reason)
            applyCruiseSnapshot(snap)
            await refreshCapsules()
        } catch {
            cruiseError = Self.category(error)
        }
    }

    @discardableResult
    func learnSkillFromCruiseProposal(
        _ proposal: CruiseProposal,
        sshAlias: String
    ) async -> MemoryLearnSkillReport? {
        guard learningProposalID == nil else { return nil }
        learningProposalID = proposal.id
        cruiseError = nil
        defer { learningProposalID = nil }

        var sections: [String] = ["标题：\(proposal.title)"]
        let impact = proposal.displayImpact.trimmingCharacters(in: .whitespacesAndNewlines)
        if !impact.isEmpty {
            sections.append("影响与背景：\(impact)")
        }
        let prompt = proposal.actionPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prompt.isEmpty {
            sections.append("可执行方法：\(prompt)")
        }
        let input = sections.joined(separator: "\n")

        guard let report = await MemoryStore.shared.learnSkill(
            input: input,
            sourceURL: proposal.validSourceURL?.absoluteString,
            capsuleID: proposal.capsuleId,
            sshAlias: sshAlias
        ) else {
            cruiseError = "技能学习失败"
            return nil
        }

        await decideCruiseProposal(id: proposal.id, decision: "adopt", reason: "已学成技能")
        let summaryText = report.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let banner = summaryText.isEmpty
            ? "已学成技能（\(report.capsuleName) · \(report.afterCount)/6）"
            : summaryText
        cruiseSkillFeedback = banner
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if self?.cruiseSkillFeedback == banner {
                self?.cruiseSkillFeedback = nil
            }
        }
        return report
    }

    func makeAdoptedCruiseDraft(for proposal: CruiseProposal) -> AdoptedCruiseDraft {
        let trimmedCapsule = proposal.capsuleId.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCapsuleID = trimmedCapsule.isEmpty ? "auto" : trimmedCapsule
        var seen = Set<String>()
        var repoHints: [String] = []
        if let capsule = capsules.first(where: { $0.id == resolvedCapsuleID }) {
            for raw in capsule.repos + capsule.repoFacts.map(\.repo) {
                let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                let key = clean.lowercased()
                if seen.insert(key).inserted {
                    repoHints.append(clean)
                }
            }
        }
        return AdoptedCruiseDraft(
            proposalID: proposal.id,
            capsuleID: resolvedCapsuleID,
            actionPrompt: proposal.actionPrompt,
            repoHints: repoHints,
            readOnly: proposal.readOnly
        )
    }

    @discardableResult
    func stageAdoptedCruiseProposal(_ proposal: CruiseProposal) -> AdoptedCruiseDraft {
        let draft = makeAdoptedCruiseDraft(for: proposal)
        stagedCruiseDraft = draft
        return draft
    }

    func consumeStagedCruiseDraft() -> AdoptedCruiseDraft? {
        guard let draft = stagedCruiseDraft else { return nil }
        stagedCruiseDraft = nil
        return draft
    }

    func clearStagedCruiseDraft() {
        stagedCruiseDraft = nil
    }

    func applyCruiseSnapshotForTesting(_ snap: CruiseStateSnapshot) {
        applyCruiseSnapshot(snap)
    }

    private func applyCruiseSnapshot(_ snap: CruiseStateSnapshot) {
        if cruiseConfig != snap.config {
            cruiseConfig = snap.config
        }
        if cruiseRunningCapsules.isEmpty && cruiseActivated != snap.config.autoIdleEnabled {
            cruiseActivated = snap.config.autoIdleEnabled
        }
        if cruiseProposals != snap.proposals {
            cruiseProposals = snap.proposals
        }
        if cruiseLastRuns != snap.lastRuns {
            cruiseLastRuns = snap.lastRuns
        }
        if syntheticScenario == nil {
            LoopNotificationManager.shared.processCruiseProposals(snap.proposals)
        }
    }

    /// Rebuild the remote-origin half of `localArchives` from the server truth
    /// in a single diffed transaction so unchanged polls fire 0 `@Published` events.
    private func mergeRemoteArchives(_ items: [RemoteArchiveEntry]) {
        let src = archiveSource
        var updated = localArchives.filter { $0.remote != true }
        for item in items {
            guard !dismissedArchiveKeys.contains(Self.dismissedKey(source: src, taskRef: item.taskRef)) else {
                continue
            }
            guard !updated.contains(where: {
                $0.source == src && $0.taskRef == item.taskRef
                    && $0.executionRef == item.executionRef
            }) else { continue }
            updated.append(LocalArchiveEntry(
                id: Self.stableArchiveID(source: src, taskRef: item.taskRef),
                source: src,
                taskRef: item.taskRef,
                executionRef: item.executionRef,
                title: item.title,
                archivedAt: item.archivedAt,
                remote: true
            ))
        }
        guard updated != localArchives else { return }
        localArchives = updated
        persistArchives()
    }

    private func migrateLocalArchivesIfNeeded(using sync: any ArchiveSyncServing) async {
        let key = Self.archiveMigrationKey + archiveSource
        guard !defaults.bool(forKey: key) else { return }
        let pending = localArchives.filter { $0.source == archiveSource && $0.remote != true }
        guard remoteArchives.isEmpty, !pending.isEmpty else {
            // A populated server is authoritative; never replay old local rows.
            defaults.set(true, forKey: key)
            return
        }
        let items = pending.map {
            RemoteArchiveEntry(taskRef: $0.taskRef, executionRef: $0.executionRef,
                               title: $0.title,
                               archivedAt: $0.archivedAt ?? Self.isoNow(now()))
        }
        do {
            let page = try await sync.archiveTasks(items)
            defaults.set(true, forKey: key)
            remoteArchives = page.items
            mergeRemoteArchives(page.items)
        } catch {
            // Leave the marker unset so the next refresh retries the migration.
        }
    }

    private func uploadArchives(_ entries: [LocalArchiveEntry]) {
        guard syntheticScenario == nil, !entries.isEmpty,
              let sync = service as? any ArchiveSyncServing else { return }
        let items = entries.map {
            RemoteArchiveEntry(taskRef: $0.taskRef, executionRef: $0.executionRef,
                               title: $0.title,
                               archivedAt: $0.archivedAt ?? Self.isoNow(now()))
        }
        Task { [weak self] in
            guard let self else { return }
            guard let page = try? await sync.archiveTasks(items) else { return }
            self.archiveSyncActive = true
            self.remoteArchives = page.items
            self.mergeRemoteArchives(page.items)
        }
    }

    private func uploadRestore(_ entry: LocalArchiveEntry) {
        guard syntheticScenario == nil,
              let sync = service as? any ArchiveSyncServing else { return }
        Task { [weak self] in
            guard let self else { return }
            guard let page = try? await sync.unarchiveTask(entry.taskRef) else { return }
            self.archiveSyncActive = true
            self.remoteArchives = page.items
            self.mergeRemoteArchives(page.items)
        }
    }

    private static func isoNow(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// Deterministic UUID so a remote archive keeps the same SwiftUI identity
    /// across refreshes (FNV-1a over source + task identity).
    private static func stableArchiveID(source: String, taskRef: String) -> UUID {
        var h1: UInt64 = 14695981039346656037
        var h2: UInt64 = 1099511628211
        for byte in Array((source + "\u{0}" + taskRef).utf8) {
            h1 = (h1 ^ UInt64(byte)) &* 1099511628211
            h2 = (h2 &+ UInt64(byte) &* 0x9E37_79B9_7F4A_7C15) ^ (h2 >> 29)
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in 0..<8 {
            bytes[index] = UInt8((h1 >> (8 * UInt64(index))) & 0xff)
            bytes[8 + index] = UInt8((h2 >> (8 * UInt64(index))) & 0xff)
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let a = hex.startIndex
        func part(_ start: Int, _ end: Int) -> String {
            String(hex[hex.index(a, offsetBy: start)..<hex.index(a, offsetBy: end)])
        }
        return UUID(uuidString: "\(part(0, 8))-\(part(8, 12))-\(part(12, 16))-\(part(16, 20))-\(part(20, 32))")
            ?? UUID()
    }

    // MARK: - Continuous Conversation Thread Grouping (Gemini Desktop model)

    private var threadIndexSnapshot: (
        threads: [ConversationThreadRecord],
        byIdentity: [String: ConversationThreadRecord],
        byTaskRef: [String: ConversationThreadRecord]
    ) {
        ensureDerivedCache()
        return cachedThreadIndex
    }

    /// Remove `recent` rows that describe the *same execution* the active page
    /// already reports as live, when the recent snapshot is not newer. The
    /// active page (2s polling) is authoritative for that identity; a stale
    /// terminal entry from the 30s recent cache must not be merged back over
    /// it. A genuinely different historical attempt keeps its own row.
    private static func dropSupersededRecent(active: [ObservedTask], recent: [ObservedTask]) -> [ObservedTask] {
        var liveByIdentity: [String: ObservedTask] = [:]
        for task in active where task.isLiveTurn {
            if let existing = liveByIdentity[task.executionIdentity] {
                if attemptDate(task) > attemptDate(existing) {
                    liveByIdentity[task.executionIdentity] = task
                }
            } else {
                liveByIdentity[task.executionIdentity] = task
            }
        }
        guard !liveByIdentity.isEmpty else { return recent }
        return recent.filter { row in
            guard let live = liveByIdentity[row.executionIdentity] else { return true }
            return attemptDate(row) > attemptDate(live)
        }
    }

    /// Pick the snapshot that should represent a managed `taskRef` when several
    /// execution attempts are present. Live work wins, then the newest business
    /// timestamp, then the lexicographically newest execution ref. The managed
    /// `jobs` detail is preserved from whichever snapshot carried it.
    private static func preferFreshestAttempt(_ lhs: ObservedTask, _ rhs: ObservedTask) -> ObservedTask {
        let chosen: ObservedTask
        if lhs.executionIdentity == rhs.executionIdentity {
            chosen = merge([lhs, rhs])[0]
        } else if lhs.isLiveTurn != rhs.isLiveTurn {
            chosen = rhs.isLiveTurn ? rhs : lhs
        } else {
            let lhsDate = attemptDate(lhs)
            let rhsDate = attemptDate(rhs)
            if lhsDate != rhsDate {
                chosen = rhsDate > lhsDate ? rhs : lhs
            } else {
                chosen = (rhs.executionRef ?? "") > (lhs.executionRef ?? "") ? rhs : lhs
            }
        }
        if chosen.jobs.isEmpty {
            let other = chosen.executionIdentity == lhs.executionIdentity ? rhs : lhs
            if !other.jobs.isEmpty { return chosen.withJobs(other.jobs) }
        }
        return chosen
    }

    private static func attemptDate(_ task: ObservedTask) -> Date {
        TimestampParser.date(from: task.timestamps.updatedAt)
            ?? TimestampParser.date(from: task.timestamps.startedAt)
            ?? task.startedDate
            ?? .distantPast
    }

    private static func buildConversationThreads(from tasks: [ObservedTask]) -> (
        threads: [ConversationThreadRecord],
        byIdentity: [String: ConversationThreadRecord],
        byTaskRef: [String: ConversationThreadRecord]
    ) {
        var singleThreads: [ConversationThreadRecord] = []
        var managed: [ObservedTask] = []
        var managedIndexByRef: [String: Int] = [:]

        for task in tasks {
            if task.isExternalSession || task.observationId != nil {
                let id = "ext:\(task.executionIdentity)"
                singleThreads.append(ConversationThreadRecord(id: id, turns: [task]))
            } else {
                // Multiple execution attempts share one taskRef. Keep the
                // freshest one for turn rendering; a failed earlier attempt
                // must never shadow the attempt that is currently running.
                if let existingIdx = managedIndexByRef[task.taskRef] {
                    managed[existingIdx] = preferFreshestAttempt(managed[existingIdx], task)
                } else {
                    managedIndexByRef[task.taskRef] = managed.count
                    managed.append(task)
                }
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

        // 1. Group managed turns sharing the same `(host, tmux_session)`
        var firstByTmux: [String: Int] = [:]
        for (idx, task) in managed.enumerated() {
            if let session = task.tmuxSession?.trimmingCharacters(in: .whitespacesAndNewlines),
               !session.isEmpty {
                let key = "\(task.hostText.lowercased())::\(session)"
                if let first = firstByTmux[key] {
                    unite(first, idx)
                } else {
                    firstByTmux[key] = idx
                }
            }
        }

        // 2. Group managed turns linked via `parent_task_id` ONLY when continuing the parent session.
        // Independent downstream tasks that reference `parent_task_id` solely for `[Upstream Task Context]`
        // (`continue_session == false` or a distinct tmux session) must remain separate threads.
        let turnStore = ConversationTurnStore.shared
        func resolvedParentRef(for task: ObservedTask) -> String? {
            if let wireParent = task.parentTaskId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !wireParent.isEmpty {
                return wireParent
            }
            return turnStore.parentTaskID(for: task.taskRef)
        }
        func shouldLinkToParent(_ task: ObservedTask, parent: ObservedTask) -> Bool {
            if let effectiveContinue = task.continueSession ?? turnStore.continueSession(for: task.taskRef) {
                return effectiveContinue
            }
            // Legacy fallback when neither wire JSON nor local cache carries `continue_session`:
            // distinct non-empty tmux sessions indicate an independent downstream task.
            let childTmux = task.tmuxSession?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parentTmux = parent.tmuxSession?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !childTmux.isEmpty && !parentTmux.isEmpty && childTmux != parentTmux {
                return false
            }
            return true
        }
        for (idx, task) in managed.enumerated() {
            if let parentRef = resolvedParentRef(for: task),
               let parentIdx = managedIndexByRef[parentRef],
               shouldLinkToParent(task, parent: managed[parentIdx]) {
                unite(parentIdx, idx)
            }
        }

        var components: [Int: [ObservedTask]] = [:]
        for (idx, task) in managed.enumerated() {
            components[find(idx), default: []].append(task)
        }

        func chronologicalLess(_ lhs: ObservedTask, _ rhs: ObservedTask) -> Bool {
            let lDate = TimestampParser.date(from: lhs.timestamps.createdAt) ?? lhs.startedDate ?? .distantPast
            let rDate = TimestampParser.date(from: rhs.timestamps.createdAt) ?? rhs.startedDate ?? .distantPast
            if lDate != rDate { return lDate < rDate }
            return lhs.taskRef < rhs.taskRef
        }

        var allThreads = singleThreads
        for (_, group) in components {
            let groupByRef = Dictionary(uniqueKeysWithValues: group.map { ($0.taskRef, $0) })
            var childrenByParent: [String: [ObservedTask]] = [:]
            var roots: [ObservedTask] = []
            for item in group {
                if let pRef = resolvedParentRef(for: item),
                   pRef != item.taskRef,
                   groupByRef[pRef] != nil {
                    childrenByParent[pRef, default: []].append(item)
                } else {
                    roots.append(item)
                }
            }
            roots.sort(by: chronologicalLess)
            for key in Array(childrenByParent.keys) {
                childrenByParent[key]?.sort(by: chronologicalLess)
            }
            var sortedTurns: [ObservedTask] = []
            sortedTurns.reserveCapacity(group.count)
            var visited: Set<String> = []
            func appendSubtree(_ node: ObservedTask) {
                guard visited.insert(node.taskRef).inserted else { return }
                sortedTurns.append(node)
                if let kids = childrenByParent[node.taskRef] {
                    for kid in kids { appendSubtree(kid) }
                }
            }
            for rootNode in roots { appendSubtree(rootNode) }
            if sortedTurns.count < group.count {
                for leftover in group.sorted(by: chronologicalLess) where !visited.contains(leftover.taskRef) {
                    appendSubtree(leftover)
                }
            }
            guard let root = sortedTurns.first else { continue }
            let threadID: String
            if let session = root.tmuxSession?.trimmingCharacters(in: .whitespacesAndNewlines),
               !session.isEmpty {
                threadID = "tmux:\(root.hostText.lowercased()):\(session)"
            } else {
                threadID = "task:\(root.taskRef)"
            }
            allThreads.append(ConversationThreadRecord(id: threadID, turns: sortedTurns))
        }

        var byIdentity: [String: ConversationThreadRecord] = [:]
        var byTaskRef: [String: ConversationThreadRecord] = [:]
        for record in allThreads {
            byIdentity[record.id] = record
            for turn in record.turns {
                byTaskRef[turn.taskRef] = record
            }
        }
        return (allThreads, byIdentity, byTaskRef)
    }

    func threadIdentity(for task: ObservedTask) -> String {
        if task.isExternalSession || task.observationId != nil {
            return "ext:\(task.executionIdentity)"
        }
        if let record = threadIndexSnapshot.byTaskRef[task.taskRef] {
            return record.id
        }
        if let session = task.tmuxSession?.trimmingCharacters(in: .whitespacesAndNewlines),
           !session.isEmpty {
            return "tmux:\(task.hostText.lowercased()):\(session)"
        }
        return "task:\(task.taskRef)"
    }

    var selectedThreadIdentity: String? {
        if let selected {
            return threadIdentity(for: selected)
        }
        if let selectedRef, let record = threadIndexSnapshot.byTaskRef[selectedRef] {
            return record.id
        }
        return nil
    }

    func isSelectedThread(_ task: ObservedTask) -> Bool {
        if task.isExternalSession || task.observationId != nil {
            return selectedRef == task.taskRef &&
                (selectedExecutionRef == nil || selectedExecutionRef == task.executionRef)
        }
        guard let currentThread = selectedThreadIdentity else {
            return selectedRef == task.taskRef
        }
        return currentThread == threadIdentity(for: task)
    }

    func conversationTurns(for task: ObservedTask) -> [ObservedTask] {
        if let record = threadIndexSnapshot.byTaskRef[task.taskRef] {
            return record.turns
        }
        return [task]
    }

    struct ThreadTurnPartition {
        let primaryTurn: ObservedTask
        let queuedBehindActive: [ObservedTask]
        let tailTurn: ObservedTask
    }

    static func isTurnTerminal(_ task: ObservedTask) -> Bool {
        let terminalStates: Set<String> = ["COMPLETED", "FAILED", "CANCELLED", "STOPPED"]
        if task.timestamps.completedAt != nil ||
            terminalStates.contains(task.state.uppercased()) ||
            terminalStates.contains(task.executionState.uppercased()) {
            return true
        }
        return ["completed", "failed", "cancelled"].contains(task.monitorStatus.rawValue)
    }

    static func isTurnActivelyExecuting(_ task: ObservedTask) -> Bool {
        !isTurnTerminal(task) && task.state.uppercased() != "QUEUED"
    }

    static func isUnstartedCancelledTurn(_ task: ObservedTask) -> Bool {
        task.state.uppercased() == "CANCELLED" &&
            (task.executionRef ?? "").isEmpty &&
            task.timestamps.startedAt == nil
    }

    /// Stable ordering timestamp for the sidebar `Running` section:
    /// - Initial single-turn task: anchored strictly to `root.startedDate` (descending, so older tasks stay below
    ///   and live `lastProgressAt` / `updatedAt` ticks never reorder running rows).
    /// - Re-prompted task (follow-up turn, mid-flight steer/queue, or `WAITING_INPUT` reply): advances to the
    ///   newest user prompt timestamp so sending a new prompt immediately moves the task back to the top.
    static func computeRunningOrderDate(
        threadID: String,
        turns: [ObservedTask],
        turnStore: ConversationTurnStore
    ) -> Date? {
        let effectiveTurns = turns.count > 1
            ? turns.filter { !isUnstartedCancelledTurn($0) }
            : turns
        var best: Date?
        func bump(_ candidate: Date?) {
            guard let candidate else { return }
            if let current = best {
                if candidate > current { best = candidate }
            } else {
                best = candidate
            }
        }

        if let root = effectiveTurns.first ?? turns.first {
            bump(
                root.startedDate
                    ?? TimestampParser.date(from: root.timestamps.createdAt)
                    ?? turnStore.entryCreatedDate(for: root.taskRef)
            )
        }
        for followUp in effectiveTurns.dropFirst() {
            bump(
                turnStore.entryCreatedDate(for: followUp.taskRef)
                    ?? TimestampParser.date(from: followUp.timestamps.createdAt)
                    ?? followUp.startedDate
            )
        }
        bump(turnStore.lastPromptDate(for: threadID))
        if let pending = turnStore.pendingFollowUp, pending.threadIdentity == threadID {
            bump(pending.sentAt)
        }
        return best
    }

    static func partitionTurns(_ turns: [ObservedTask], fallback: ObservedTask) -> ThreadTurnPartition {
        let effectiveTurns = turns.count > 1
            ? turns.filter { !isUnstartedCancelledTurn($0) }
            : turns
        guard let tail = effectiveTurns.last ?? turns.last else {
            return ThreadTurnPartition(primaryTurn: fallback, queuedBehindActive: [], tailTurn: fallback)
        }
        let activeIdx = effectiveTurns.lastIndex(where: { isTurnActivelyExecuting($0) })
            ?? effectiveTurns.firstIndex(where: { !isTurnTerminal($0) })
        guard let activeIdx else {
            return ThreadTurnPartition(primaryTurn: tail, queuedBehindActive: [], tailTurn: tail)
        }
        let primary = effectiveTurns[activeIdx]
        let queued = effectiveTurns[(activeIdx + 1)...].filter { !isTurnTerminal($0) }
        return ThreadTurnPartition(primaryTurn: primary, queuedBehindActive: queued, tailTurn: tail)
    }

    func threadTurnPartition(for task: ObservedTask) -> ThreadTurnPartition {
        Self.partitionTurns(conversationTurns(for: task), fallback: task)
    }

    private func resolvedTitle(for root: ObservedTask, latest: ObservedTask) -> String {
        if let custom = customTitles[root.taskRef]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        let project = root.workspaceName
        if !TaskTitleFormatter.isPlaceholder(root.title),
           let distilled = TaskTitleFormatter.distill(root.title, strippingProject: project) {
            return distilled
        }
        if let derived = derivedTitles[root.taskRef], !derived.isEmpty {
            return TaskTitleFormatter.distill(derived, strippingProject: project) ?? derived
        }
        if let prompt = ConversationTurnStore.shared.prompt(for: root.taskRef),
           let distilled = TaskTitleFormatter.distill(prompt, strippingProject: project) {
            return distilled
        }
        if let summary = latest.finalResult?.summary,
           let distilled = TaskTitleFormatter.distill(summary, strippingProject: project) {
            return distilled
        }
        if TaskTitleFormatter.isMeaningfulActivityLabel(root.currentActivity.label),
           let distilled = TaskTitleFormatter.distill(root.currentActivity.label, strippingProject: project) {
            return distilled
        }
        return TaskTitleFormatter.fallbackLabel(for: root)
    }

    func threadTitle(for task: ObservedTask) -> String {
        let turns = conversationTurns(for: task)
        let root = turns.first ?? task
        let latest = turns.last ?? task
        return resolvedTitle(for: root, latest: latest)
    }

    /// Renames a conversation thread immediately in local state (0ms UI update)
    /// and persists the new title to the backend `loop-engine` SQLite store when managed.
    func renameThread(for task: ObservedTask, to rawTitle: String) {
        let cleanTitle = rawTitle
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        let turns = conversationTurns(for: task)
        let root = turns.first ?? task
        customTitles[root.taskRef] = cleanTitle
        persistCustomTitles()

        guard syntheticScenario == nil,
              !root.isExternalSession,
              root.observationId == nil,
              root.taskRef.hasPrefix("tsk_") else { return }
        let target = ConversationTurnStore.shared.resolveTarget(for: root)
        let taskRef = root.taskRef
        Task {
            try? await DispatchClient.renameTask(target: target, taskRef: taskRef, title: cleanTitle)
        }
    }

    private func persistCustomTitles() {
        guard let data = try? JSONEncoder().encode(customTitles) else { return }
        defaults.set(data, forKey: Self.customTitlesKey)
    }

    /// Linear-style sidebar snapshot: one row per unarchived conversation thread.
    /// Memoized per data revision so multiple sidebar/tab queries do zero redundant work.
    var sidebarSnapshot: [SidebarThreadSnapshot] {
        ensureDerivedCache()
        return cachedSidebarSnapshot
    }

    // MARK: - Background Title Extraction from P620 Activity

    private func scheduleTitleExtractionIfNeeded() {
        guard syntheticScenario == nil, let activityService else { return }
        let currentTime = now()
        let cooldown: TimeInterval = 30
        let candidates = threadIndexSnapshot.threads.compactMap { record -> (String, String)? in
            let root = record.rootTurn
            guard !isLocallyArchived(record.latestTurn) else { return nil }
            guard derivedTitles[root.taskRef] == nil else { return nil }
            guard ConversationTurnStore.shared.prompt(for: root.taskRef) == nil else { return nil }
            guard TaskTitleFormatter.isPlaceholder(root.title) else { return nil }
            guard let execRef = root.executionRef, !execRef.isEmpty else { return nil }
            guard !titleExtractionInFlight.contains(root.taskRef) else { return nil }
            if let lastAttempt = titleExtractionAttempts[root.taskRef],
               currentTime.timeIntervalSince(lastAttempt) < cooldown {
                return nil
            }
            return (root.taskRef, execRef)
        }
        let batch = Array(candidates.prefix(6))
        guard !batch.isEmpty else { return }

        for (taskRef, _) in batch {
            titleExtractionInFlight.insert(taskRef)
            titleExtractionAttempts[taskRef] = currentTime
        }
        let token = sourceToken
        titleExtractionTask = Task { [weak self] in
            for (taskRef, execRef) in batch {
                guard !Task.isCancelled else { break }
                let extracted: String?
                if let page = try? await activityService.activity(taskRef, execution: execRef, after: nil, before: nil),
                   !page.items.isEmpty {
                    extracted = Self.extractTitle(from: page.items)
                } else {
                    extracted = nil
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.titleExtractionInFlight.remove(taskRef)
                    guard token == self.sourceToken else { return }
                    if let extracted, !extracted.isEmpty {
                        self.derivedTitles[taskRef] = extracted
                        self.persistDerivedTitles()
                    }
                }
            }
        }
    }

    private nonisolated static func extractTitle(from items: [ActivityMessage]) -> String? {
        let transcript = ChatTranscriptBuilder.build(from: items)
        for entry in transcript.entries {
            if case .user(_, let text, _) = entry,
               let distilled = TaskTitleFormatter.distill(text) {
                return distilled
            }
        }
        if let activeStep = transcript.latestPlan?.activeStep?.title,
           let distilled = TaskTitleFormatter.distill(activeStep) {
            return distilled
        }
        if let firstStep = transcript.latestPlan?.steps.first?.title,
           let distilled = TaskTitleFormatter.distill(firstStep) {
            return distilled
        }
        for entry in transcript.entries {
            if case .assistant(_, let text, _, _, _, _) = entry,
               let distilled = TaskTitleFormatter.distill(text) {
                return distilled
            }
        }
        return nil
    }

    private func persistDerivedTitles() {
        if derivedTitles.count > Self.maxDerivedTitles {
            let keep = Set(allTasks.map(\.taskRef))
            let pruned = derivedTitles.filter { keep.contains($0.key) }
            if pruned.count <= Self.maxDerivedTitles {
                derivedTitles = pruned
            }
        }
        guard let data = try? JSONEncoder().encode(derivedTitles) else { return }
        defaults.set(data, forKey: Self.derivedTitlesKey)
    }

    /// Advances selection to a newly submitted follow-up turn inside the active thread
    /// without pushing duplicate navigation history or resetting the thread identity.
    /// When an earlier turn is still actively executing and the new follow-up is `QUEUED`
    /// behind it, keeps selection anchored on the active primary turn until it finishes.
    func advanceSelectionWithinThread(to newTaskRef: String, expectedThreadIdentity: String) {
        guard selectedThreadIdentity == nil || selectedThreadIdentity == expectedThreadIdentity else { return }
        guard let newTask = allTasks.first(where: { $0.taskRef == newTaskRef }) else { return }
        let primary = threadTurnPartition(for: newTask).primaryTurn
        guard selectedRef != primary.taskRef || selectedExecutionRef != primary.executionRef else { return }
        selectedRef = primary.taskRef
        selectedExecutionRef = primary.executionRef
        seedSelection(primary)
        selectionToken += 1
        let token = selectionToken
        Task { await loadSelection(ref: primary.taskRef, expectedExecutionRef: primary.executionRef, token: token) }
    }

    var connection: ConnectionState {
        if let syntheticScenario { return Self.connection(for: syntheticScenario) }
        guard service != nil else { return .setup }
        guard let lastSuccessfulFetch else { return failed ? .error(errorCategory ?? "Connection error") : .loading }
        if now().timeIntervalSince(lastSuccessfulFetch) > MonitorPollingPolicy.freshnessLimit(
            hasActiveTasks: !active.isEmpty, lowPowerMode: lowPowerMode()) { return .stale }
        if failed { return .error(errorCategory ?? "Connection error") }
        if health?.status != "OK" { return .degraded }
        return .connected
    }

    private static func connection(for scenario: SyntheticScenario) -> ConnectionState {
        switch scenario {
        case .stale: return .stale
        case .offline: return .error("Observer unavailable")
        default: return .connected
        }
    }

    /// Connection segment of the toolbar cluster.
    var connection7: ConnectionState7 {
        if let syntheticScenario { return syntheticScenario.connection }
        switch connection {
        case .connected: return .connected
        case .degraded, .stale: return .degraded
        case .error, .setup, .loading: return .offline
        }
    }

    /// Authority is never inferred from a persisted running flag; it reflects what the
    /// Observer reports, and synthetic scenarios report their own liveness.
    var authority: AuthorityState {
        if let syntheticScenario { return syntheticScenario.authority }
        guard let value = health?.authorityLiveness.uppercased() else { return .unknown }
        switch value {
        case "LIVE", "OK", "HEALTHY": return .live
        case "STALE", "DEGRADED": return .stale
        default: return .unknown
        }
    }

    var freshness: Freshness {
        if let syntheticScenario { return syntheticScenario.freshness }
        switch connection {
        case .connected: return .current
        case .degraded, .stale: return .stale
        case .error, .setup, .loading: return .lastKnown
        }
    }

    var syncText: String {
        if let syntheticScenario { return syntheticScenario.syncText }
        guard let lastSuccessfulFetch else { return "never" }
        return RelativeTime.ago(since: lastSuccessfulFetch)
    }

    var connectivityNote: String? {
        if let syntheticScenario { return syntheticScenario.connectivityNote }
        switch connection {
        case .setup: return "Observer endpoint not configured"
        case .loading: return nil
        case .error(let category): return category
        case .degraded: return "Observer degraded"
        case .stale: return "Snapshot is stale"
        case .connected: return nil
        }
    }

    var connectivityDetail: String? {
        if let syntheticScenario { return syntheticScenario.connectivityDetail }
        switch connection {
        case .setup: return "Open Settings (⌘,) → Devices to pair a nearby host, or use Connection for manual setup."
        case .error: return lastSuccessfulFetch == nil
            ? "No snapshot has been observed yet."
            : "Showing last known data from \(syncText)."
        case .degraded, .stale: return "Showing the last received execution states."
        case .loading, .connected: return nil
        }
    }

    var connectivityTail: String? {
        if let syntheticScenario { return syntheticScenario.connectivityTail }
        switch connection {
        case .error: return "retrying with backoff"
        case .degraded, .stale: return "next sync in \(retryDelay)s"
        default: return nil
        }
    }

    var isStaleSnapshot: Bool { freshness != .current }

    func status(of task: ObservedTask) -> MonitorStatus { task.status(freshness: freshness) }

    private var unarchivedTasks: [ObservedTask] { allTasks.filter { !isLocallyArchived($0) } }

    var counts: [MonitorView: Int] {
        var result = Dictionary(uniqueKeysWithValues: MonitorView.allCases.map { ($0, 0) })
        let freshness = freshness
        for task in filteredTasks {
            let status = task.status(freshness: freshness)
            for view in MonitorView.allCases where view.matches(status) {
                result[view, default: 0] += 1
            }
        }
        return result
    }

    var hostOptions: [FilterOption] {
        let representatives = threadIndexSnapshot.threads.map(\.latestTurn)
        return Dictionary(grouping: representatives, by: { $0.hostText })
            .map { FilterOption(name: $0.key, count: $0.value.count) }
            .sorted { $0.name < $1.name }
    }

    var projectOptions: [FilterOption] {
        let representatives = threadIndexSnapshot.threads.map(\.latestTurn)
        return Dictionary(grouping: representatives, by: { $0.projectText })
            .map { FilterOption(name: $0.key, count: $0.value.count) }
            .sorted { $0.name < $1.name }
    }

    var visibleTasks: [ObservedTask] {
        let freshness = freshness
        let ordered = executionOrder.ordered(filteredTasks.filter { view.matches($0.status(freshness: freshness)) })
        guard view == .recent, executionOrder == .activity else { return ordered }
        let running = ordered.filter { $0.status(freshness: freshness) == .running }
        let others = ordered.filter { $0.status(freshness: freshness) != .running }
        return running + others
    }

    /// Sidebar counts and list rows collapse multi-turn conversations into one thread row
    /// represented by its latest turn, matching across all turns in search.
    private var filteredTasks: [ObservedTask] {
        threadIndexSnapshot.threads
            .filter { thread in
                let latest = thread.latestTurn
                guard projectFilter == nil || latest.projectText == projectFilter else { return false }
                guard hostFilter == nil || latest.hostText == hostFilter else { return false }
                if let limit = timeWindow.minutes, let minutes = latest.lastProgressMinutes, minutes > limit {
                    return false
                }
                return thread.turns.contains { matchesSearch($0) }
            }
            .map(\.latestTurn)
    }

    private func matchesSearch(_ task: ObservedTask) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        let prompt = ConversationTurnStore.shared.prompt(for: task.taskRef) ?? ""
        let derived = derivedTitles[task.taskRef] ?? ""
        let custom = customTitles[task.taskRef] ?? ""
        let haystack = [custom, derived, task.titleText, task.taskRef, task.stage, task.projectText, task.hostText, task.tmuxSession ?? "", prompt]
            .joined(separator: " ")
            .lowercased()
        return haystack.contains(query.lowercased())
    }

    /// Active groups executions into “Needs attention” and the running tail, so blocked and
    /// failed work floats up. Other views are a single list.
    var groupedTasks: [TaskGroup] {
        let tasks = visibleTasks
        guard view == .active else {
            return tasks.isEmpty ? [] : [TaskGroup(id: view.rawValue, title: nil, tasks: tasks)]
        }
        let attention = tasks.filter { status(of: $0).isAttention }
        let rest = tasks.filter { !status(of: $0).isAttention }
        var groups: [TaskGroup] = []
        if !attention.isEmpty { groups.append(TaskGroup(id: "attention", title: "Needs attention", tasks: attention)) }
        if !rest.isEmpty { groups.append(TaskGroup(id: "running", title: "Running", tasks: rest)) }
        return groups
    }

    /// Which Observer page can still add rows to the current view.
    var hasMoreInCurrentView: Bool {
        switch view {
        case .active, .blocked: return activeNextOffset != nil
        case .recent: return activeNextOffset != nil || recentNextOffset != nil
        case .completed, .failed: return recentNextOffset != nil
        }
    }

    var selectedStatus: MonitorStatus? { selected.map { status(of: $0) } }

    // MARK: - Selection

    var canGoBack: Bool { (navigationIndex ?? 0) > 0 }
    var canGoForward: Bool {
        guard let navigationIndex else { return false }
        return navigationIndex + 1 < navigationHistory.count
    }

    func goBack() {
        guard canGoBack, let navigationIndex else { return }
        openHistory(at: navigationIndex - 1)
    }

    func goForward() {
        guard canGoForward, let navigationIndex else { return }
        openHistory(at: navigationIndex + 1)
    }

    func openHistory(at index: Int) {
        guard navigationHistory.indices.contains(index) else { return }
        let entry = navigationHistory[index]
        navigationIndex = index
        view = entry.view
        projectFilter = entry.project
        hostFilter = entry.host
        timeWindow = entry.timeWindow
        executionOrder = entry.order
        searchText = entry.search
        beginSelection(entry.taskRef, executionRef: entry.executionRef, recordHistory: false)
    }

    private func recordVisit(_ ref: String, executionRef: String? = nil) {
        guard let task = allTasks.first(where: {
            $0.taskRef == ref && (executionRef == nil || $0.executionRef == executionRef)
        }), !isLocallyArchived(task) else { return }
        if let index = navigationIndex {
            let current = navigationHistory[index]
            if current.taskRef == ref && current.executionRef == task.executionRef
                && current.view == view && current.project == projectFilter
                && current.host == hostFilter && current.timeWindow == timeWindow
                && current.order == executionOrder && current.search == searchText {
                return
            }
            navigationHistory = Array(navigationHistory.prefix(index + 1))
        }
        navigationHistory.append(NavigationEntry(taskRef: ref, executionRef: task.executionRef,
                                                title: threadTitle(for: task), status: status(of: task), view: view,
                                                project: projectFilter, host: hostFilter,
                                                timeWindow: timeWindow, order: executionOrder, search: searchText))
        if navigationHistory.count > 50 { navigationHistory.removeFirst() }
        navigationIndex = navigationHistory.count - 1
    }

    private func removeHistory(for ref: String) {
        let remainingBeforeCursor = navigationHistory.prefix((navigationIndex ?? -1) + 1)
            .filter { $0.taskRef != ref }.count
        navigationHistory.removeAll { $0.taskRef == ref }
        navigationIndex = navigationHistory.isEmpty ? nil : max(0, remainingBeforeCursor - 1)
    }

    func selectionIndex() -> Int? {
        guard selectedRef != nil else { return nil }
        return visibleTasks.firstIndex { isSelectedThread($0) }
    }

    func moveSelection(by delta: Int) {
        let tasks = visibleTasks
        guard !tasks.isEmpty else { return }
        let current = selectionIndex() ?? (delta > 0 ? -1 : tasks.count)
        let next = min(max(0, current + delta), tasks.count - 1)
        beginSelection(tasks[next].taskRef, executionRef: tasks[next].executionRef)
    }

    /// Highlights immediately (no wait on I/O) and loads the detail in the background.
    func beginSelection(_ ref: String, executionRef: String? = nil, recordHistory: Bool = true) {
        let task = allTasks.first(where: {
            $0.taskRef == ref && (executionRef == nil || $0.executionRef == executionRef)
        })
        if task == nil && NetworkObservationAdapter.isPresentationRef(ref) {
            clearSelection()
            return
        }
        let exactExecution = executionRef ?? task?.executionRef
        if recordHistory { recordVisit(ref, executionRef: exactExecution) }
        selectedRef = ref
        selectedExecutionRef = exactExecution
        if let task { seedSelection(task) }
        selectionToken += 1
        let token = selectionToken
        Task { await loadSelection(ref: ref, expectedExecutionRef: exactExecution, token: token) }
    }

    func clearSelection() {
        selectedRef = nil
        selectedExecutionRef = nil
        selected = nil
        selectedDetailIncomplete = false
        events = []
        eventCursor = nil
        eventHasMore = false
        eventCoverage = "UNKNOWN"
    }

    /// Awaits the detail load; used by tests and by callers that need the result.
    func select(_ ref: String, executionRef: String? = nil) async {
        let task = allTasks.first(where: {
            $0.taskRef == ref && (executionRef == nil || $0.executionRef == executionRef)
        })
        if task == nil && NetworkObservationAdapter.isPresentationRef(ref) {
            clearSelection()
            return
        }
        let exactExecution = executionRef ?? task?.executionRef
        recordVisit(ref, executionRef: exactExecution)
        selectedRef = ref
        selectedExecutionRef = exactExecution
        if let task { seedSelection(task) }
        selectionToken += 1
        await loadSelection(ref: ref, expectedExecutionRef: exactExecution, token: selectionToken)
    }

    private func seedSelection(_ task: ObservedTask) {
        selected = task
        selectedDetailIncomplete = false
        events = task.recentEvents.items
        eventCursor = task.recentEvents.nextCursor
        eventHasMore = task.recentEvents.hasMore
        eventCoverage = task.recentEvents.coverage
    }

    private func loadSelection(ref: String, expectedExecutionRef: String?, token: Int) async {
        // Synthetic presentation references must never reach the canonical v1 API.
        if NetworkObservationAdapter.isPresentationRef(ref) || observationRows.contains(where: { $0.taskRef == ref && $0.executionRef == expectedExecutionRef }) { return }
        guard let service, token == selectionToken else { return }
        if selected?.taskRef != ref || selected?.executionRef != expectedExecutionRef {
            if let snapshot = allTasks.first(where: {
                $0.taskRef == ref && (expectedExecutionRef == nil || $0.executionRef == expectedExecutionRef)
            }) {
                seedSelection(snapshot)
            } else {
                selected = nil; events = []; eventCursor = nil; eventHasMore = false
            }
        }
        do {
            let detail = try await service.task(ref)
            guard detail.taskRef == ref, detail.schemaVersion == "1",
                  detail.mutationBoundary.observerReadOnly,
                  detail.mutationBoundary.allowedActions.isEmpty else { throw MonitorError.incompatibleSchema }
            if let expectedExecutionRef, detail.executionRef != expectedExecutionRef {
                // Observer v1 has no historical execution-detail endpoint. Keep the
                // exact list snapshot selected and make the missing detail explicit;
                // never replace it with the current execution's events or result.
                guard token == selectionToken else { return }
                if let snapshot = allTasks.first(where: {
                    $0.taskRef == ref && $0.executionRef == expectedExecutionRef
                }) {
                    seedSelection(snapshot)
                    selectedDetailIncomplete = true
                }
                errorCategory = "Exact historical execution detail unavailable"
                return
            }
            guard token == selectionToken else { return }
            let snapshots = [selected].compactMap { $0 }.filter {
                $0.executionIdentity == detail.executionIdentity
            } + allTasks.filter { $0.executionIdentity == detail.executionIdentity } + [detail]
            let resolved = Self.merge(snapshots)[0]
            if !(selected?.isRenderEquivalent(to: resolved) ?? false) {
                selected = resolved
            }
            if selectedRef == ref && selectedExecutionRef == nil && resolved.executionRef != nil {
                selectedExecutionRef = resolved.executionRef
            }
            if selectedDetailIncomplete { selectedDetailIncomplete = false }
            // Detail can be newer than the list snapshot (including promoting a freshly
            // submitted QUEUED row whose `executionRef` was `nil` to its claimed execution).
            func refreshed(_ row: ObservedTask) -> ObservedTask {
                if row.executionIdentity == resolved.executionIdentity {
                    return resolved
                }
                if row.taskRef == resolved.taskRef && row.executionRef == nil && resolved.executionRef != nil {
                    return resolved
                }
                return row
            }
            let nextActive = Self.merge(active.map(refreshed))
            if !nextActive.isRenderEquivalent(to: active) {
                active = nextActive
            }
            let nextRecent = Self.merge(recent.map(refreshed))
            if !nextRecent.isRenderEquivalent(to: recent) {
                recent = nextRecent
            }
            let page = try await service.events(ref, after: nil)
            guard token == selectionToken else { return }
            try acceptEvents(page, ref: ref, reset: true)
        } catch {
            guard token == selectionToken else { return }
            errorCategory = Self.category(error)
        }
    }

    // MARK: - Sources

    private func buildLiveService() -> (any ObserverServing)? {
        var clients: [ObserverClient] = []
        var seenEndpoints: Set<String> = []
        let trimmedPrimary = endpointText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPrimary.isEmpty, let url = URL(string: trimmedPrimary),
           let primary = try? ObserverClient(baseURL: url, credentialAccount: credentialAccount) {
            clients.append(primary)
            seenEndpoints.insert(trimmedPrimary.lowercased())
        }
        if linkedDeviceID == nil {
            for node in additionalNodes {
                let ep = node.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
                if !ep.isEmpty, !seenEndpoints.contains(ep.lowercased()),
                   let url = URL(string: ep),
                   let client = try? ObserverClient(baseURL: url, credentialAccount: node.credentialAccount) {
                    clients.append(client)
                    seenEndpoints.insert(ep.lowercased())
                }
            }
            // Auto-attach the local Mac's loop-engine (127.0.0.1:18788) so tasks
            // dispatched to "此计算机" appear with zero latency even before Hub sync.
            let localEngineEndpoint = "http://127.0.0.1:18788"
            let localTokenPath = (NSHomeDirectory() as NSString)
                .appendingPathComponent(".config/loop/engine-token")
            if syntheticScenario == nil,
               !seenEndpoints.contains(localEngineEndpoint),
               FileManager.default.fileExists(atPath: localTokenPath),
               let localClient = try? ObserverClient.localLoopback(port: 18788, tokenPath: localTokenPath) {
                clients.append(localClient)
                seenEndpoints.insert(localEngineEndpoint)
            }
        }
        if clients.count > 1 {
            return MultiNodeObserver(clients: clients)
        }
        return clients.first
    }

    private func persistAdditionalNodes() {
        guard let data = try? JSONEncoder().encode(additionalNodes) else { return }
        defaults.set(data, forKey: Self.additionalNodesKey)
    }

    func configure(endpoint: String) throws {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { throw MonitorError.invalidEndpoint }
        _ = try ObserverClient(baseURL: url)
        linkedDeviceID = nil
        linkedDeviceName = nil
        defaults.removeObject(forKey: "monitor.deviceID")
        defaults.removeObject(forKey: "monitor.deviceName")
        defaults.set(trimmed, forKey: "monitor.manualEndpoint")
        pollTask?.cancel()
        syntheticScenario = nil
        endpointText = trimmed
        defaults.set(trimmed, forKey: "monitor.endpoint") // Public endpoint only.
        let built = buildLiveService()
        service = built
        networkService = built as? any NetworkObservationServing
        resetForNewSource()
        start()
    }

    func configureHostChannel(_ sshHost: String) {
        ObserverHostChannel.setSavedSSHHost(sshHost, for: credentialAccount)
        pollTask?.cancel()
        syntheticScenario = nil
        let built = buildLiveService()
        service = built
        networkService = built as? any NetworkObservationServing
        resetForNewSource()
        start()
    }

    func addAdditionalNode(label: String, endpoint: String, token: String) throws {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAuth = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLabel.isEmpty, let url = URL(string: trimmedEndpoint) else {
            throw MonitorError.invalidEndpoint
        }
        _ = try ObserverClient(baseURL: url)
        let slug = trimmedLabel.lowercased()
            .map { $0.isLetter || $0.isNumber || $0 == "-" ? String($0) : "-" }
            .joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let nodeID = slug.isEmpty ? UUID().uuidString.lowercased() : slug
        let node = ManualObserverNode(id: nodeID, label: trimmedLabel, endpoint: trimmedEndpoint)
        if !trimmedAuth.isEmpty {
            if ObserverKeychain.isValidFormat(trimmedAuth) {
                try ObserverKeychain.replace(trimmedAuth, account: node.credentialAccount)
            } else {
                ObserverHostChannel.setSavedSSHHost(trimmedAuth, for: node.credentialAccount)
            }
        }
        additionalNodes.removeAll { $0.id == node.id }
        additionalNodes.append(node)
        persistAdditionalNodes()
        let built = buildLiveService()
        service = built
        networkService = built as? any NetworkObservationServing
        resetForNewSource()
        start()
    }

    func removeAdditionalNode(id: String) {
        if let node = additionalNodes.first(where: { $0.id == id }) {
            try? ObserverKeychain.revokeLocal(account: node.credentialAccount)
            ObserverHostChannel.setSavedSSHHost("", for: node.credentialAccount)
        }
        additionalNodes.removeAll { $0.id == id }
        persistAdditionalNodes()
        let built = buildLiveService()
        service = built
        networkService = built as? any NetworkObservationServing
        resetForNewSource()
        start()
    }

    /// Called only after candidate health validation and successful Keychain storage.
    func configurePaired(endpoint: String, nodeID: String, name: String) throws {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { throw MonitorError.invalidEndpoint }
        let client = try ObserverClient(baseURL: url, credentialAccount: "device:\(nodeID)")
        if linkedDeviceID == nil { defaults.set(endpointText, forKey: "monitor.manualEndpoint") }
        pollTask?.cancel()
        service = client
        networkService = client
        syntheticScenario = nil
        linkedDeviceID = nodeID
        linkedDeviceName = name
        endpointText = trimmed
        defaults.set(trimmed, forKey: "monitor.endpoint")
        defaults.set(nodeID, forKey: "monitor.deviceID")
        defaults.set(name, forKey: "monitor.deviceName")
        resetForNewSource()
        start()
    }

    func disconnectPairedDevice() {
        pollTask?.cancel()
        service = nil
        networkService = nil
        linkedDeviceID = nil
        linkedDeviceName = nil
        syntheticScenario = nil
        endpointText = ""
        defaults.removeObject(forKey: "monitor.deviceID")
        defaults.removeObject(forKey: "monitor.deviceName")
        defaults.removeObject(forKey: "monitor.endpoint")
        resetForNewSource()
    }

    var manualEndpoint: String { defaults.string(forKey: "monitor.manualEndpoint") ?? endpointText }

    func credentialsChanged() {
        authFailed = false
        failureCount = 0
        start()
    }

    /// Synthetic acceptance mode. The scenario is served through the same read-only
    /// contract as the live Observer, and is always badged as SYNTHETIC DATA.
    func useSynthetic(_ scenario: SyntheticScenario) {
        pollTask?.cancel()
        syntheticScenario = scenario
        service = SyntheticObserverService(scenario: scenario)
        networkService = nil
        resetForNewSource()
        start()
    }

    func useLiveObserver() {
        pollTask?.cancel()
        syntheticScenario = nil
        let built = buildLiveService()
        service = built
        networkService = built as? any NetworkObservationServing
        resetForNewSource()
        start()
    }

    private func resetForNewSource() {
        sourceToken += 1
        LoopNotificationManager.shared.resetTracker()
        listRequestGeneration += 1
        selectionToken += 1
        titleExtractionTask?.cancel()
        titleExtractionTask = nil
        titleExtractionInFlight.removeAll()
        titleExtractionAttempts.removeAll()
        pollSleepTask?.cancel()
        pollSleepTask = nil
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        needsAnotherRefresh = false
        pendingExplicitRefresh = false
        forceFullNextRefresh = true
        lastFullRefreshAt = nil
        lastActivePollIdentities.removeAll()
        isRefreshing = false
        navigationHistory = []
        navigationIndex = nil
        active = []
        recent = []
        remoteArchives = []
        archiveSyncActive = false
        networkObservations = []
        observationRows = []
        selected = nil
        selectedDetailIncomplete = false
        selectedRef = nil
        selectedExecutionRef = nil
        events = []
        eventCursor = nil
        eventCoverage = "UNKNOWN"
        eventHasMore = false
        activeNextOffset = nil
        recentNextOffset = nil
        health = nil
        lastSuccessfulFetch = nil
        lastObservedAt = nil
        failed = false
        authFailed = false
        failureCount = 0
        errorCategory = nil
    }

    func start() {
        pollTask?.cancel()
        pollSleepTask?.cancel()
        guard service != nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh(backgroundPoll: true)
                guard let self, !Task.isCancelled else { return }
                let delay = self.retryDelay
                let sleepTask = Task<Void, Never> {
                    _ = try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                self.pollSleepTask = sleepTask
                await sleepTask.value
                if self.pollSleepTask == sleepTask {
                    self.pollSleepTask = nil
                }
            }
        }
    }

    /// Immediately interrupts a 15-second idle poll sleep so newly submitted tasks
    /// or follow-up turns enter the 2-second active polling cadence without delay.
    func wakePolling() {
        forceFullNextRefresh = true
        pollSleepTask?.cancel()
        pollSleepTask = nil
        if pollTask == nil && service != nil {
            start()
        }
    }

    func stop() {
        pollSleepTask?.cancel()
        pollSleepTask = nil
        pollTask?.cancel()
        pollTask = nil
    }

    private var hasActivelyProgressingTasks: Bool {
        guard !active.isEmpty else { return false }
        let current = now()
        return active.contains { task in
            if !task.isExternalSession { return true }
            if task.stage.uppercased() == "IDLE" { return false }
            if let last = task.lastProgressDate, current.timeIntervalSince(last) < 180 {
                return true
            }
            return false
        }
    }

    private var retryDelay: Double {
        if authFailed { return 60 }
        if failed { return min(60, Double(1 << min(failureCount, 6))) }
        if lowPowerMode() || active.isEmpty {
            return MonitorPollingPolicy.interval(hasActiveTasks: false, lowPowerMode: lowPowerMode())
        }
        // Calm 6s cadence when only long-running external CLI panes exist with no active managed task.
        if !hasActivelyProgressingTasks { return 6 }
        return MonitorPollingPolicy.interval(hasActiveTasks: true, lowPowerMode: false)
    }

    // MARK: - Refresh

    func refresh(backgroundPoll: Bool = false) async {
        guard service != nil else { return }
        if !backgroundPoll { forceFullNextRefresh = true }
        if let existing = activeRefreshTask {
            needsAnotherRefresh = true
            if !backgroundPoll { pendingExplicitRefresh = true }
            await existing.value
            return
        }
        let token = sourceToken
        let initialExplicit = !backgroundPoll
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var runAsExplicit = initialExplicit
            repeat {
                self.needsAnotherRefresh = false
                if self.pendingExplicitRefresh {
                    runAsExplicit = true
                    self.pendingExplicitRefresh = false
                }
                await self.performRefreshOnce(backgroundPoll: !runAsExplicit)
                runAsExplicit = false
            } while self.needsAnotherRefresh && self.service != nil && self.sourceToken == token && !Task.isCancelled
        }
        activeRefreshTask = task
        await task.value
        if activeRefreshTask == task {
            activeRefreshTask = nil
        }
    }

    private func performRefreshOnce(backgroundPoll: Bool = false) async {
        guard let service, !isRefreshing else { return }
        let token = sourceToken
        listRequestGeneration += 1
        let requestGeneration = listRequestGeneration
        isRefreshing = true
        defer { if token == sourceToken { isRefreshing = false } }
        let previousConnection = connection
        do {
            let newHealth = try await service.health()
            guard token == sourceToken, requestGeneration == listRequestGeneration else { return }
            guard newHealth.schemaVersion == "1", newHealth.readOnly else { throw MonitorError.incompatibleSchema }

            let activePage = try await service.tasks(active: true, offset: 0)
            guard token == sourceToken, requestGeneration == listRequestGeneration else { return }
            try validate(activePage)
            let canonicalActive = Self.merge(activePage.items +
                (activePage.hasMore ? Array(active.filter { $0.observationId == nil }.dropFirst(50)) : []))

            let currentActiveIdentities = Set(canonicalActive.map(\.executionIdentity))
            let activeSetChanged = currentActiveIdentities != lastActivePollIdentities
            let currentTime = now()
            let fullRefreshDue: Bool = {
                if !backgroundPoll || forceFullNextRefresh || syntheticScenario != nil { return true }
                if activeSetChanged { return true }
                guard let lastFull = lastFullRefreshAt else { return true }
                return currentTime.timeIntervalSince(lastFull) >= 25.0
            }()

            let canonicalRecent: [ObservedTask]
            let nextRecentOffset: Int?
            var observationFailure: Error?

            if fullRefreshDue {
                let recentPage = try await service.tasks(active: false, offset: 0)
                guard token == sourceToken, requestGeneration == listRequestGeneration else { return }
                try validate(recentPage)
                let mergedRecent = Self.merge(recentPage.items +
                    (recentPage.hasMore ? Array(recent.filter { $0.observationId == nil }.dropFirst(50)) : []))
                canonicalRecent = mergedRecent
                nextRecentOffset = mergedRecent.count > 50 ? recentNextOffset : recentPage.nextOffset

                if let networkService {
                    do {
                        let observations = try await Self.fetchObservations(using: networkService,
                            canonical: Self.merge(canonicalActive + mergedRecent))
                        guard token == sourceToken, requestGeneration == listRequestGeneration else { return }
                        if networkObservations != observations { networkObservations = observations }
                        observationRows = NetworkObservationAdapter.project(networkObservations,
                            canonical: Self.merge(canonicalActive + mergedRecent))
                    } catch {
                        guard token == sourceToken, requestGeneration == listRequestGeneration else { return }
                        observationFailure = error
                        observationRows = NetworkObservationAdapter.project(networkObservations,
                            canonical: Self.merge(canonicalActive + mergedRecent))
                    }
                } else {
                    if !networkObservations.isEmpty { networkObservations = [] }
                    observationRows = []
                }
                forceFullNextRefresh = false
                lastFullRefreshAt = currentTime
            } else {
                canonicalRecent = recent.filter { $0.observationId == nil }
                nextRecentOffset = recentNextOffset
            }

            lastActivePollIdentities = currentActiveIdentities
            let wasActiveEmpty = active.isEmpty

            if !newHealth.isRenderEquivalent(to: health) {
                health = newHealth
            }
            let nextActive = reconcile(canonicalActive + observationRows.filter { $0.monitorStatus == .running })
            if !nextActive.isRenderEquivalent(to: active) {
                active = nextActive
            }
            if fullRefreshDue {
                let nextRecent = reconcile(canonicalRecent + observationRows.filter { $0.monitorStatus != .running })
                if !nextRecent.isRenderEquivalent(to: recent) {
                    recent = nextRecent
                }
                if recentNextOffset != nextRecentOffset {
                    recentNextOffset = nextRecentOffset
                }
            }
            if syntheticScenario == nil {
                LoopNotificationManager.shared.processTasks(allTasks) { [weak self] task in
                    self?.threadTitle(for: task) ?? task.remoteDisplayTitle
                }
            }
            if wasActiveEmpty && !active.isEmpty {
                pollSleepTask?.cancel()
                pollSleepTask = nil
            }
            let nextActiveOffset = canonicalActive.count > 50 ? activeNextOffset : activePage.nextOffset
            if activeNextOffset != nextActiveOffset {
                activeNextOffset = nextActiveOffset
            }
            lastObservedAt = activePage.observedAt
            if let observationFailure {
                failed = true
                authFailed = observationFailure as? MonitorError == .server(401)
                failureCount += 1
                let msg = "Session updates unavailable: \(Self.category(observationFailure))"
                if errorCategory != msg { errorCategory = msg }
            } else {
                lastSuccessfulFetch = currentTime
                failed = false; authFailed = false; failureCount = 0
                if errorCategory != nil { errorCategory = nil }
            }
            if connection != previousConnection {
                objectWillChange.send()
            }

            if fullRefreshDue {
                await syncArchives(using: service)
                guard token == sourceToken, requestGeneration == listRequestGeneration else { return }
                await syncCapsules(using: service)
                guard token == sourceToken, requestGeneration == listRequestGeneration else { return }
                await syncCruise(using: service)
                await syncRoutingPolicy(using: service)
                guard token == sourceToken, requestGeneration == listRequestGeneration else { return }
            }
            if syntheticScenario == nil && !endpointText.isEmpty && (fullRefreshDue || activeSetChanged) {
                ConversationTurnStore.shared.clearPendingFollowUpIfAppeared(in: allTasks)
                ConversationTurnStore.shared.backfillTurnsIfNeeded(allTasks)
            }
            if fullRefreshDue || activeSetChanged {
                scheduleTitleExtractionIfNeeded()
            }
            if selectedRef != nil {
                await reloadSelected(using: service, backgroundPoll: backgroundPoll)
            }
        } catch {
            guard token == sourceToken, requestGeneration == listRequestGeneration else { return }
            failed = true
            failureCount += 1
            if case MonitorError.server(401) = error { authFailed = true }
            let cat = Self.category(error)
            if errorCategory != cat { errorCategory = cat }
            if connection != previousConnection {
                objectWillChange.send()
            }
            reprojectObservations()
        }
    }

    private func reloadSelected(using service: any ObserverServing, backgroundPoll: Bool = false) async {
        guard var ref = selectedRef else { return }
        if let task = selected, NetworkObservationAdapter.supersedesAdoption(task, observations: networkObservations),
           let identity = task.nativeConversation,
           let item = networkObservations.first(where: {
               $0.nodeId == identity.nodeId && $0.provider == identity.provider && $0.nativeThreadId == identity.threadId
           }), let row = observationRows.first(where: { $0.observationId == item.observationId }) {
            await select(row.taskRef)
            return
        }
        if NetworkObservationAdapter.isPresentationRef(ref) || selected?.observationId != nil {
            if let row = observationRows.first(where: { $0.taskRef == ref }) {
                if !(selected?.isRenderEquivalent(to: row) ?? false) { seedSelection(row) }
            } else {
                clearSelection()
            }
            return
        }
        // If a newer follow-up turn joined the selected managed conversation thread
        // (e.g. via loop-mcp or follow-up submit), keep `selected` synced to the latest turn.
        var targetExecution = selectedExecutionRef
        if let current = selected,
           !current.isExternalSession,
           current.observationId == nil {
            let primaryTurn = threadTurnPartition(for: current).primaryTurn
            if primaryTurn.taskRef != current.taskRef {
                ref = primaryTurn.taskRef
                targetExecution = primaryTurn.executionRef
                selectedRef = ref
                selectedExecutionRef = targetExecution
                seedSelection(primaryTurn)
            }
        }
        if backgroundPoll,
                  let current = selected,
                  current.taskRef == ref,
                  current.hasCanonicalTerminalState,
                  !selectedDetailIncomplete {
            // Completed terminal turns do not mutate on 2s heartbeats; skip redundant
            // `GET /v1/tasks/{ref}` + `GET /v1/tasks/{ref}/events` network & UI churn.
            return
        }
        selectionToken += 1
        await loadSelection(ref: ref, expectedExecutionRef: targetExecution, token: selectionToken)
    }

    func loadMoreEvents() async {
        guard let service, let ref = selectedRef, eventHasMore || eventCursor != nil else { return }
        guard !NetworkObservationAdapter.isPresentationRef(ref), selected?.observationId == nil else { return }
        let token = sourceToken
        do {
            let page = try await service.events(ref, after: eventCursor)
            guard token == sourceToken else { return }
            try acceptEvents(page, ref: ref, reset: false)
        } catch MonitorError.server(409) {
            guard token == sourceToken else { return }
            eventCursor = nil; events = []; eventHasMore = false
            selectionToken += 1
            await loadSelection(ref: ref, expectedExecutionRef: selectedExecutionRef, token: selectionToken)
        } catch { if token == sourceToken { errorCategory = Self.category(error) } }
    }

    private func acceptEvents(_ page: EventPage, ref: String, reset: Bool) throws {
        guard page.schemaVersion == "1", page.taskRef == ref else { throw MonitorError.incompatibleSchema }
        if eventCoverage != page.coverage { eventCoverage = page.coverage }
        let scopedItems = page.items.filter { event in
            event.executionRef == nil || event.executionRef == selectedExecutionRef
        }
        let nextEvents = Self.uniqueEvents((reset ? [] : events) + scopedItems)
        if nextEvents != events { events = nextEvents }
        eventCursor = page.nextCursor
        if eventHasMore != page.hasMore { eventHasMore = page.hasMore }
        if var task = selected, task.taskRef == ref {
            task = task.withEvents(nextEvents, coverage: page.coverage, hasMore: page.hasMore)
            if !(selected?.isRenderEquivalent(to: task) ?? false) {
                selected = task
            }
        }
    }

    func loadMore() async {
        guard let service, !isRefreshing else { return }
        let token = sourceToken
        listRequestGeneration += 1
        let requestGeneration = listRequestGeneration
        let isActive: Bool
        if view == .recent {
            isActive = activeNextOffset != nil
        } else {
            isActive = view == .active || view == .blocked
        }
        guard let offset = isActive ? activeNextOffset : recentNextOffset else { return }
        do {
            let page = try await service.tasks(active: isActive, offset: offset)
            guard token == sourceToken, requestGeneration == listRequestGeneration else { return }
            try validate(page)
            if isActive {
                active = Self.merge(active + page.items)
                activeNextOffset = page.nextOffset
            } else {
                recent = Self.merge(recent + page.items)
                recentNextOffset = page.nextOffset
            }
            reprojectObservations()
        } catch { if token == sourceToken, requestGeneration == listRequestGeneration { errorCategory = Self.category(error) } }
    }

    /// Explicit overload retained for callers that page a specific list.
    func loadMore(active isActive: Bool) async {
        guard let service, !isRefreshing, let offset = isActive ? activeNextOffset : recentNextOffset else { return }
        let token = sourceToken
        listRequestGeneration += 1
        let requestGeneration = listRequestGeneration
        do {
            let page = try await service.tasks(active: isActive, offset: offset)
            guard token == sourceToken, requestGeneration == listRequestGeneration else { return }
            try validate(page)
            if isActive {
                active = Self.merge(active + page.items)
                activeNextOffset = page.nextOffset
            } else {
                recent = Self.merge(recent + page.items)
                recentNextOffset = page.nextOffset
            }
            reprojectObservations()
        } catch { if token == sourceToken, requestGeneration == listRequestGeneration { errorCategory = Self.category(error) } }
    }

    private func validate(_ page: TaskPage) throws {
        guard page.schemaVersion == "1", page.items.allSatisfy({
            $0.schemaVersion == "1" && $0.mutationBoundary.observerReadOnly &&
            $0.mutationBoundary.allowedActions.isEmpty
        }) else { throw MonitorError.incompatibleSchema }
    }

    private func reprojectObservations() {
        let canonicalActive = active.filter { $0.observationId == nil }
        let canonicalRecent = recent.filter { $0.observationId == nil }
        observationRows = NetworkObservationAdapter.project(networkObservations,
            canonical: Self.merge(canonicalActive + canonicalRecent))
        active = Self.merge(canonicalActive + observationRows.filter { $0.monitorStatus == .running })
        recent = Self.merge(canonicalRecent + observationRows.filter { $0.monitorStatus != .running })
    }

    private static func fetchObservations(using service: any NetworkObservationServing, canonical: [ObservedTask]) async throws -> [NetworkObservation] {
        // Discover the authorized sources first, then page each node independently.
        // A global observation-id order can otherwise let two busy nodes consume the
        // entire bounded window and starve another online node from the frozen UI.
        let discovery = try await service.observations(filters: ObservationFilters(), cursor: nil)
        guard discovery.schemaVersion == "loop-observation-v1" else { throw MonitorError.incompatibleSchema }
        let nodes = (discovery.sources ?? []).filter { $0.coverage == "RECEIVED" }.map(\.nodeId)
        guard !nodes.isEmpty else { return discovery.items }
        var items: [NetworkObservation] = []
        // An adopted thread has no LOOP execution identity. Read its exact native
        // conversation even after completion, outside the bounded history window.
        for task in canonical where task.executionRef == nil {
            guard let identity = task.nativeConversation, nodes.contains(identity.nodeId) else { continue }
            var filters = ObservationFilters(); filters.node = identity.nodeId; filters.nativeThreadId = identity.threadId
            let page = try await service.observations(filters: filters, cursor: nil)
            guard page.schemaVersion == "loop-observation-v1" else { throw MonitorError.incompatibleSchema }
            items.append(contentsOf: page.items.filter {
                $0.nodeId == identity.nodeId && $0.provider == identity.provider && $0.nativeThreadId == identity.threadId
            })
        }
        let perNodeLimit = max(50, (500 - items.count) / nodes.count)
        for node in nodes {
            var nodeItems: [NetworkObservation] = []
            // Read running candidates first so a hash-ordered history page cannot
            // starve native running tasks. Freshness never changes Codex status.
            for state in ["RUNNING", ""] {
              var cursor: String?
              for _ in 0..<20 {
                var filters = ObservationFilters(); filters.node = node; filters.state = state
                let page = try await service.observations(filters: filters, cursor: cursor)
                guard page.schemaVersion == "loop-observation-v1" else { throw MonitorError.incompatibleSchema }
                let existing = Set(nodeItems.map(\.observationId))
                nodeItems.append(contentsOf: page.items.filter { !existing.contains($0.observationId) }
                    .prefix(max(0, perNodeLimit - nodeItems.count)))
                guard nodeItems.count < perNodeLimit, page.hasMore, let next = page.nextCursor,
                      next != cursor else { break }
                cursor = next
              }
              if nodeItems.count >= perNodeLimit { break }
            }
            let existing = Set(items.map(\.observationId))
            items.append(contentsOf: nodeItems.filter { !existing.contains($0.observationId) })
        }
        return Array(items.prefix(500))
    }

    /// Preserve accepted state only for identities still present in the fetched page.
    /// Reading another execution or switching sources never transfers its terminal state.
    private func reconcile(_ rows: [ObservedTask]) -> [ObservedTask] {
        let previous = Dictionary(uniqueKeysWithValues: allTasks.map { ($0.executionIdentity, $0) })
        return Self.merge(rows.map { row in
            guard let existing = previous[row.executionIdentity] else { return row }
            return Self.merge([existing, row])[0]
        })
    }

    private static func merge(_ tasks: [ObservedTask]) -> [ObservedTask] {
        var positions: [String: Int] = [:]
        var merged: [ObservedTask] = []
        for candidate in tasks {
            let key = candidate.executionIdentity
            guard let index = positions[key] else {
                positions[key] = merged.count
                merged.append(candidate)
                continue
            }
            if isNewer(candidate, than: merged[index]) {
                // List pages omit `jobs`; preserve previously fetched detail jobs until the next detail poll.
                let preserved = candidate.jobs.isEmpty && !merged[index].jobs.isEmpty
                    ? candidate.withJobs(merged[index].jobs)
                    : candidate
                merged[index] = preserved
            }
        }
        return merged
    }

    private static func isNewer(_ candidate: ObservedTask, than current: ObservedTask) -> Bool {
        guard candidate.executionIdentity == current.executionIdentity else { return false }
        // A registered native row and its empty canonical snapshot share one Task ID.
        // Keep the native history route rather than losing it to registry receipt time.
        if (candidate.observationId != nil) != (current.observationId != nil) {
            return candidate.observationId != nil
        }
        // Business time first: request observation time is not execution
        // progress, but `updatedAt` is written whenever the task actually moved.
        // A RUNNING snapshot with a newer `updatedAt` must beat an older
        // terminal snapshot — not the other way around.
        let candidateUpdated = TimestampParser.date(from: candidate.timestamps.updatedAt)
        let currentUpdated = TimestampParser.date(from: current.timestamps.updatedAt)
        if let candidateUpdated, let currentUpdated, candidateUpdated != currentUpdated {
            return candidateUpdated > currentUpdated
        }
        // Same (or missing) `updatedAt`: an exact canonical terminal state wins
        // over a running snapshot that raced in afterward, so a finished
        // execution never rolls back to Running.
        if candidate.executionRef != nil {
            if candidate.hasCanonicalTerminalState && current.monitorStatus == .running { return true }
            if current.hasCanonicalTerminalState && candidate.monitorStatus == .running { return false }
        }
        let candidateObserved = TimestampParser.date(from: candidate.timestamps.observedAt)
        let currentObserved = TimestampParser.date(from: current.timestamps.observedAt)
        if let candidateObserved, let currentObserved, candidateObserved != currentObserved {
            return candidateObserved > currentObserved
        }
        if candidateObserved != nil, currentObserved == nil { return true }
        if candidateObserved == currentObserved, candidate.monitorStatus != current.monitorStatus {
            let terminal: (MonitorStatus) -> Bool = {
                [.completed, .failed, .cancelled].contains($0)
            }
            if terminal(candidate.monitorStatus) != terminal(current.monitorStatus) {
                return terminal(candidate.monitorStatus)
            }
        }
        return candidateObserved == currentObserved
    }
    private static func uniqueEvents(_ events: [ObserverEvent]) -> [ObserverEvent] {
        var seen = Set<String>()
        return events.filter { seen.insert($0.eventRef).inserted }
    }
    private static func category(_ error: Error) -> String {
        switch error {
        case MonitorError.server(401): return "Authentication required"
        case MonitorError.server(409): return "Event cursor reset"
        case MonitorError.server(404): return "Task not found"
        case MonitorError.server(503): return "Observer unavailable"
        case MonitorError.incompatibleSchema: return "Incompatible observer schema"
        case MonitorError.credentialUnavailable: return "Credential unavailable"
        default: return "Connection error"
        }
    }
}

extension ObservedTask {
    /// Replaces only the embedded event page; every other field stays exactly as observed.
    func withEvents(_ items: [ObserverEvent], coverage: String, hasMore: Bool) -> ObservedTask {
        ObservedTask(schemaVersion: schemaVersion, taskRef: taskRef, executionRef: executionRef,
                     project: project, title: title, host: host, state: state, stage: stage,
                     executionState: executionState, executionStage: executionStage, model: model,
                     reasoning: reasoning, currentActivity: currentActivity, blocker: blocker,
                     timestamps: timestamps, elapsedSeconds: elapsedSeconds, codexRunning: codexRunning,
                     retryRequired: retryRequired, mutationBoundary: mutationBoundary, routing: routing,
                     phases: phases, progressPercent: progressPercent, progressBasis: progressBasis,
                     recentEvents: EventPage(schemaVersion: recentEvents.schemaVersion, taskRef: taskRef,
                                             observedAt: recentEvents.observedAt, items: items,
                                             nextCursor: recentEvents.nextCursor, hasMore: hasMore,
                                             coverage: coverage),
                     hostOperations: hostOperations, hostOperationsHasMore: hostOperationsHasMore,
                     finalResult: finalResult, artifacts: artifacts, artifactsStatus: artifactsStatus,
                     menuState: menuState, observationId: observationId, nativeConversation: nativeConversation,
                     codexUri: codexUri, observationFreshness: observationFreshness,
                     observationLivenessReason: observationLivenessReason,
                     observationLivenessValidUntil: observationLivenessValidUntil,
                     executionMode: executionMode, tmuxSession: tmuxSession,
                     attachCommand: attachCommand, attachNewCommand: attachNewCommand,
                     parentTaskId: parentTaskId, continueSession: continueSession,
                     pendingQuestion: pendingQuestion,
                     jobs: jobs, capsuleId: capsuleId, capsuleName: capsuleName,
                     callbackChat: callbackChat, readOnly: readOnly,
                     workspaceIsolation: workspaceIsolation,
                     webPreviewCommand: webPreviewCommand)
    }

    /// Replaces only the managed jobs snapshot; every other field stays as observed.
    func withJobs(_ newJobs: [ManagedJob]) -> ObservedTask {
        ObservedTask(schemaVersion: schemaVersion, taskRef: taskRef, executionRef: executionRef,
                     project: project, title: title, host: host, state: state, stage: stage,
                     executionState: executionState, executionStage: executionStage, model: model,
                     reasoning: reasoning, currentActivity: currentActivity, blocker: blocker,
                     timestamps: timestamps, elapsedSeconds: elapsedSeconds, codexRunning: codexRunning,
                     retryRequired: retryRequired, mutationBoundary: mutationBoundary, routing: routing,
                     phases: phases, progressPercent: progressPercent, progressBasis: progressBasis,
                     recentEvents: recentEvents,
                     hostOperations: hostOperations, hostOperationsHasMore: hostOperationsHasMore,
                     finalResult: finalResult, artifacts: artifacts, artifactsStatus: artifactsStatus,
                     menuState: menuState, observationId: observationId, nativeConversation: nativeConversation,
                     codexUri: codexUri, observationFreshness: observationFreshness,
                     observationLivenessReason: observationLivenessReason,
                     observationLivenessValidUntil: observationLivenessValidUntil,
                     executionMode: executionMode, tmuxSession: tmuxSession,
                     attachCommand: attachCommand, attachNewCommand: attachNewCommand,
                     parentTaskId: parentTaskId, continueSession: continueSession,
                     pendingQuestion: pendingQuestion,
                     jobs: newJobs, capsuleId: capsuleId, capsuleName: capsuleName,
                     callbackChat: callbackChat, readOnly: readOnly,
                     workspaceIsolation: workspaceIsolation,
                     webPreviewCommand: webPreviewCommand)
    }

    /// Semantic equality ignoring server wall-clock `observedAt` and unused `elapsedSeconds`
    /// so silent background heartbeats produce zero `@Published` SwiftUI invalidations.
    func isRenderEquivalent(to other: ObservedTask) -> Bool {
        taskRef == other.taskRef &&
            executionRef == other.executionRef &&
            state == other.state &&
            stage == other.stage &&
            executionState == other.executionState &&
            executionStage == other.executionStage &&
            title == other.title &&
            project == other.project &&
            host == other.host &&
            model.logical == other.model.logical &&
            model.resolved == other.model.resolved &&
            reasoning == other.reasoning &&
            currentActivity.kind == other.currentActivity.kind &&
            currentActivity.label == other.currentActivity.label &&
            blocker?.code == other.blocker?.code &&
            blocker?.message == other.blocker?.message &&
            timestamps.createdAt == other.timestamps.createdAt &&
            timestamps.updatedAt == other.timestamps.updatedAt &&
            timestamps.lastProgressAt == other.timestamps.lastProgressAt &&
            timestamps.startedAt == other.timestamps.startedAt &&
            timestamps.completedAt == other.timestamps.completedAt &&
            codexRunning == other.codexRunning &&
            retryRequired == other.retryRequired &&
            progressPercent == other.progressPercent &&
            progressBasis == other.progressBasis &&
            recentEvents.nextCursor == other.recentEvents.nextCursor &&
            recentEvents.items.count == other.recentEvents.items.count &&
            recentEvents.hasMore == other.recentEvents.hasMore &&
            recentEvents.coverage == other.recentEvents.coverage &&
            hostOperations == other.hostOperations &&
            hostOperationsHasMore == other.hostOperationsHasMore &&
            finalResult == other.finalResult &&
            artifacts.count == other.artifacts.count &&
            artifactsStatus == other.artifactsStatus &&
            menuState == other.menuState &&
            observationId == other.observationId &&
            observationFreshness == other.observationFreshness &&
            executionMode == other.executionMode &&
            tmuxSession == other.tmuxSession &&
            parentTaskId == other.parentTaskId &&
            continueSession == other.continueSession &&
            pendingQuestion == other.pendingQuestion &&
            jobs == other.jobs &&
            capsuleId == other.capsuleId &&
            capsuleName == other.capsuleName &&
            callbackChat == other.callbackChat &&
            readOnly == other.readOnly &&
            workspaceIsolation == other.workspaceIsolation &&
            webPreviewCommand == other.webPreviewCommand
    }
}

private extension Array where Element == ObservedTask {
    func isRenderEquivalent(to other: [ObservedTask]) -> Bool {
        guard count == other.count else { return false }
        for (lhs, rhs) in zip(self, other) where !lhs.isRenderEquivalent(to: rhs) {
            return false
        }
        return true
    }
}

private extension ObserverHealth {
    func isRenderEquivalent(to other: ObserverHealth?) -> Bool {
        guard let other else { return false }
        return schemaVersion == other.schemaVersion &&
            status == other.status &&
            readOnly == other.readOnly &&
            authorityLiveness == other.authorityLiveness &&
            authMode == other.authMode &&
            eventsTransport == other.eventsTransport &&
            authority == other.authority &&
            observationSource == other.observationSource
    }
}
