import AppKit
import Combine
import SwiftUI
@preconcurrency import MarkdownUI

/// Pure layout contract governing which turn hosts the inline `loop-exp` experiment card
/// and exactly where it sits relative to `executionGroup` and `liveStatus`.
enum ActivityInlineExperimentLayout {
    struct TurnInput: Equatable {
        let id: String
        let jobRefs: [String]
    }

    enum EntryKind: Equatable {
        case user(String)
        case executionGroup(String)
        case assistant(String)

        var id: String {
            switch self {
            case .user(let id), .executionGroup(let id), .assistant(let id):
                return id
            }
        }
    }

    enum RowKind: Equatable {
        case entry(EntryKind)
        case fallbackSummary
        case pendingQuestion
        case inlineExperiment(turnID: String)
        case liveStatus
        case emptyPlaceholder
    }

    /// Resolves which turn owns the inline experiment card.
    /// Returns `nil` when there are no first-class `loop-exp` experiments.
    static func targetTurnID(turns: [TurnInput], experiments: [ManagedJob]) -> String? {
        guard !experiments.isEmpty, !turns.isEmpty else { return nil }
        let expRefs = Set(experiments.map(\.jobRef))
        if let matching = turns.last(where: { turn in
            turn.jobRefs.contains(where: { expRefs.contains($0) })
        }) {
            return matching.id
        }
        return turns.last?.id
    }

    /// Computes the deterministic row order inside one turn section, used both by
    /// `ActivityContentView.flattenRows` reasoning and unit regression tests.
    /// Places the inline experiment card immediately below the user prompt (and strictly
    /// above `Thought...` / `executionGroup` / assistant output) so it stays prominent
    /// both while running and after the turn finishes.
    static func resolvedTurnRowOrder(
        turnID: String,
        isRunning: Bool,
        entries: [EntryKind],
        hasFallbackSummary: Bool,
        hasPendingQuestion: Bool,
        hasLiveStatus: Bool,
        isTargetTurnForExperiments: Bool
    ) -> [RowKind] {
        let firstUserID: String? = entries.first(where: {
            if case .user = $0 { return true }
            return false
        })?.id

        var rows: [RowKind] = []
        var insertedInlineExperiment = false

        if isTargetTurnForExperiments && firstUserID == nil {
            rows.append(.inlineExperiment(turnID: turnID))
            insertedInlineExperiment = true
        }

        for entry in entries {
            rows.append(.entry(entry))
            if isTargetTurnForExperiments,
               !insertedInlineExperiment,
               let firstUserID,
               entry.id == firstUserID {
                rows.append(.inlineExperiment(turnID: turnID))
                insertedInlineExperiment = true
            }
        }

        if hasFallbackSummary {
            rows.append(.fallbackSummary)
        }

        if hasPendingQuestion {
            rows.append(.pendingQuestion)
        }

        if isTargetTurnForExperiments && !insertedInlineExperiment {
            rows.append(.inlineExperiment(turnID: turnID))
            insertedInlineExperiment = true
        }

        if isRunning && hasLiveStatus {
            rows.append(.liveStatus)
        }

        if entries.isEmpty && !isRunning && !hasFallbackSummary && !insertedInlineExperiment {
            rows.append(.emptyPlaceholder)
        }

        return rows
    }
}

struct ActivityView: View, Equatable {
    let turns: [ObservedTask]
    let threadIdentity: String
    let service: (any ActivityServing)?
    let turnMetaRevision: Int
    let pendingFollowUp: PendingFollowUp?
    let onAnswerQuestion: ((ObservedTask, String) async throws -> Void)?
    let onSendFollowUp: ((ObservedTask, String) async -> Void)?
    let onRetryTurn: ((ObservedTask) -> Void)?
    let jobs: [ManagedJob]
    let selectedExperimentRef: Binding<String?>?
    private let selectedExperimentRefSnapshot: String?
    let onCancelJob: (@MainActor (ManagedJob) async -> String?)?
    let onAnnotateVerdict: (@MainActor (ManagedJob, String) async -> String?)?

    static func visibleTranscriptTurns(from turns: [ObservedTask]) -> [ObservedTask] {
        guard let tail = turns.last else { return [] }
        let partition = MonitorStore.partitionTurns(turns, fallback: tail)
        let hiddenQueuedRefs = Set(partition.queuedBehindActive.map(\.taskRef))
        return turns.filter { turn in
            if hiddenQueuedRefs.contains(turn.taskRef) { return false }
            if turns.count > 1 && MonitorStore.isUnstartedCancelledTurn(turn) { return false }
            return true
        }
    }

    init(
        turns: [ObservedTask],
        threadIdentity: String,
        service: (any ActivityServing)?,
        turnMetaRevision: Int = 0,
        pendingFollowUp: PendingFollowUp? = nil,
        onAnswerQuestion: ((ObservedTask, String) async throws -> Void)? = nil,
        onSendFollowUp: ((ObservedTask, String) async -> Void)? = nil,
        onRetryTurn: ((ObservedTask) -> Void)? = nil,
        jobs: [ManagedJob] = [],
        selectedExperimentRef: Binding<String?>? = nil,
        onCancelJob: (@MainActor (ManagedJob) async -> String?)? = nil,
        onAnnotateVerdict: (@MainActor (ManagedJob, String) async -> String?)? = nil
    ) {
        let resolvedTurns = turns.isEmpty ? [] : turns
        self.turns = resolvedTurns
        self.threadIdentity = threadIdentity
        self.service = service
        self.turnMetaRevision = turnMetaRevision
        self.pendingFollowUp = pendingFollowUp
        self.onAnswerQuestion = onAnswerQuestion
        self.onSendFollowUp = onSendFollowUp
        self.onRetryTurn = onRetryTurn
        self.jobs = jobs
        self.selectedExperimentRef = selectedExperimentRef
        self.selectedExperimentRefSnapshot = selectedExperimentRef?.wrappedValue
        self.onCancelJob = onCancelJob
        self.onAnnotateVerdict = onAnnotateVerdict
    }

    /// Backwards-compatible single-task initializer for tests and standalone views.
    init(task: ObservedTask, service: (any ActivityServing)?) {
        self.init(turns: [task], threadIdentity: "task:\(task.taskRef)", service: service)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.threadIdentity == rhs.threadIdentity,
              lhs.turnMetaRevision == rhs.turnMetaRevision,
              lhs.pendingFollowUp == rhs.pendingFollowUp,
              lhs.jobs == rhs.jobs,
              lhs.selectedExperimentRefSnapshot == rhs.selectedExperimentRefSnapshot,
              lhs.turns.count == rhs.turns.count else { return false }
        for (l, r) in zip(lhs.turns, rhs.turns) {
            let same = l.taskRef == r.taskRef &&
                l.executionRef == r.executionRef &&
                l.parentTaskId == r.parentTaskId &&
                l.continueSession == r.continueSession &&
                l.hostOperations == r.hostOperations &&
                l.hostOperationsHasMore == r.hostOperationsHasMore &&
                l.exactResult == r.exactResult &&
                l.monitorStatus.rawValue == r.monitorStatus.rawValue &&
                l.state == r.state &&
                l.stage == r.stage &&
                l.pendingQuestion == r.pendingQuestion &&
                l.executionState == r.executionState &&
                l.codexRunning == r.codexRunning &&
                l.jobs == r.jobs &&
                l.timestamps.updatedAt == r.timestamps.updatedAt &&
                l.timestamps.lastProgressAt == r.timestamps.lastProgressAt &&
                l.timestamps.completedAt == r.timestamps.completedAt &&
                l.providerDisplayName == r.providerDisplayName &&
                l.executionMode == r.executionMode
            if !same { return false }
        }
        return true
    }

    var body: some View {
        ActivityContentView(
            turns: turns,
            threadIdentity: threadIdentity,
            service: service,
            jobs: jobs,
            selectedExperimentRef: selectedExperimentRef,
            onAnswerQuestion: onAnswerQuestion,
            onSendFollowUp: onSendFollowUp,
            onRetryTurn: onRetryTurn,
            onCancelJob: onCancelJob,
            onAnnotateVerdict: onAnnotateVerdict
        )
    }
}

/// Coordinates per-turn `ActivityStore` instances inside one continuous multi-turn conversation.
/// Completed historical turns fetch once and stop polling; only active turns poll live.
@MainActor
private final class ThreadActivityCoordinator: ObservableObject {
    @Published private(set) var updateTick: Int = 0
    private(set) var lastSyncedTurnRefsKey: String = ""

    private var stores: [String: ActivityStore] = [:]
    private var runTasks: [String: Task<Void, Never>] = [:]
    private var cancellables: [String: AnyCancellable] = [:]

    private static func storeKey(for turn: ObservedTask) -> String? {
        guard let exec = turn.executionRef?.trimmingCharacters(in: .whitespacesAndNewlines),
              !exec.isEmpty else { return nil }
        return "\(turn.taskRef)::\(exec)"
    }

    func store(for turn: ObservedTask) -> ActivityStore? {
        guard let key = Self.storeKey(for: turn) else { return nil }
        return stores[key]
    }

    func sync(turns: [ObservedTask], turnRefsKey: String, service: (any ActivityServing)?) {
        var activeKeys: Set<String> = []
        var mutated = false
        for turn in turns {
            let terminal = ActivityContentView.isTerminal(turn)
            guard let key = Self.storeKey(for: turn),
                  let exec = turn.executionRef else { continue }
            activeKeys.insert(key)

            if let existing = stores[key] {
                existing.updateTerminal(terminal)
            } else {
                let feed = ActivityStore(
                    taskRef: turn.taskRef,
                    executionRef: exec,
                    service: service,
                    terminal: terminal
                )
                stores[key] = feed
                mutated = true
                cancellables[key] = feed.objectWillChange
                    .receive(on: RunLoop.main)
                    .sink { [weak self] _ in
                        self?.updateTick &+= 1
                    }
                runTasks[key] = Task { [weak feed] in
                    await feed?.run()
                }
            }
        }

        // Clean up stores for turns no longer in this thread
        let removedKeys = Set(stores.keys).subtracting(activeKeys)
        for key in removedKeys {
            mutated = true
            runTasks[key]?.cancel()
            runTasks.removeValue(forKey: key)
            cancellables.removeValue(forKey: key)
            stores[key]?.stop()
            stores.removeValue(forKey: key)
        }
        lastSyncedTurnRefsKey = turnRefsKey
        if mutated {
            updateTick &+= 1
        }
    }

    func notifyImmediateUpdate() {
        updateTick &+= 1
    }

    func stopAll() {
        for (_, task) in runTasks { task.cancel() }
        runTasks.removeAll()
        cancellables.removeAll()
        for (_, store) in stores { store.stop() }
    }
}

/// Converts the high-frequency AppKit live-scroll stream into the two states the UI needs.
/// `nil` means the notification was a duplicate and must not invalidate SwiftUI state.
struct ActivityScrollTransition {
    private(set) var last: Bool? = nil

    mutating func update(_ atBottom: Bool) -> Bool? {
        guard last != atBottom else { return nil }
        last = atBottom
        return atBottom
    }
}

private struct RenderedTurnSection: Identifiable {
    let id: String
    let turn: ObservedTask
    let feed: ActivityStore?
    let transcript: ChatTranscriptSnapshot
    let isRunning: Bool
    let notice: String?
}

/// Entry-level flattened item so `LazyVStack` virtualizes individual messages, execution
/// summaries, and footers smoothly instead of mounting entire multi-thousand-pt turns at once.
private enum FlattenedTranscriptRow: Identifiable {
    case notice(id: String, text: String, isTurnStart: Bool)
    case loadEarlier(id: String, feed: ActivityStore, isTurnStart: Bool)
    case entry(
        id: String,
        section: RenderedTurnSection,
        entry: ChatTranscriptEntry,
        isLastInTurn: Bool,
        isLastExecutionGroup: Bool,
        isFirstAssistantInRun: Bool,
        isLastAssistantInTurn: Bool,
        isTurnStart: Bool
    )
    case fallbackSummary(id: String, section: RenderedTurnSection, summary: String, isTurnStart: Bool)
    case pendingQuestion(id: String, section: RenderedTurnSection, question: PendingQuestion, isTurnStart: Bool)
    case inlineExperiment(id: String, experiments: [ManagedJob], isTurnStart: Bool)
    case liveStatus(id: String, plan: TaskPlanSnapshot?, statusText: String, isTurnStart: Bool)
    case emptyPlaceholder(id: String, text: String, isTurnStart: Bool)
    case pendingFollowUp(PendingFollowUp)

    var id: String {
        switch self {
        case .notice(let id, _, _): return id
        case .loadEarlier(let id, _, _): return id
        case .entry(let id, _, _, _, _, _, _, _): return id
        case .fallbackSummary(let id, _, _, _): return id
        case .pendingQuestion(let id, _, _, _): return id
        case .inlineExperiment(let id, _, _): return id
        case .liveStatus(let id, _, _, _): return id
        case .emptyPlaceholder(let id, _, _): return id
        case .pendingFollowUp(let p): return "pending:\(p.id)"
        }
    }

    var topTurnGap: CGFloat {
        switch self {
        case .notice(_, _, let start),
             .loadEarlier(_, _, let start),
             .entry(_, _, _, _, _, _, _, let start),
             .fallbackSummary(_, _, _, let start),
             .pendingQuestion(_, _, _, let start),
             .inlineExperiment(_, _, let start),
             .liveStatus(_, _, _, let start),
             .emptyPlaceholder(_, _, let start):
            return start ? 8 : 0
        case .pendingFollowUp:
            return 8
        }
    }
}

private struct ActivityContentView: View {
    let turns: [ObservedTask]
    let threadIdentity: String
    let service: (any ActivityServing)?
    let jobs: [ManagedJob]
    let selectedExperimentRef: Binding<String?>?
    let onAnswerQuestion: ((ObservedTask, String) async throws -> Void)?
    let onSendFollowUp: ((ObservedTask, String) async -> Void)?
    let onRetryTurn: ((ObservedTask) -> Void)?
    let onCancelJob: (@MainActor (ManagedJob) async -> String?)?
    let onAnnotateVerdict: (@MainActor (ManagedJob, String) async -> String?)?

    @StateObject private var coordinator = ThreadActivityCoordinator()
    @ObservedObject private var turnMetaStore = ConversationTurnStore.shared

    private static let initialVisibleRowLimit = 36
    private static let visibleRowStep = 36

    @State private var following = true
    @State private var newActivity = false
    @State private var loadingEarlier = false
    @State private var scrollScheduled = false
    @State private var bottomScrollSignal = 0
    @State private var visibleRowLimit = ActivityContentView.initialVisibleRowLimit
    /// Held at the thread level so expanding a raw log, unfolded middle actions,
    /// or completed plan checklist never resets on live stream ticks.
    @State private var expandedGroupIDs: Set<String> = []
    @State private var unfoldedGroupIDs: Set<String> = []
    @State private var expandedThoughtIDs: Set<String> = []
    @State private var expandedPlanTurnIDs: Set<String> = []
    @State private var localSelectedExperimentRef: String?
    @State private var cachedSections: [RenderedTurnSection] = []
    @State private var cachedBuildKey: String = ""
    @State private var cachedTurnRefsKey: String = ""
    @State private var lastTurnCount: Int = 0

    private var effectiveJobs: [ManagedJob] {
        if !jobs.isEmpty { return jobs }
        var byRef: [String: ManagedJob] = [:]
        var order: [String] = []
        for turn in turns {
            for job in turn.jobs {
                if byRef[job.jobRef] == nil {
                    order.append(job.jobRef)
                }
                byRef[job.jobRef] = job
            }
        }
        return order.compactMap { byRef[$0] }
    }

    private var experimentJobs: [ManagedJob] {
        ManagedExperimentSelection.experimentJobs(from: effectiveJobs)
    }

    private var effectiveSelectedExperimentBinding: Binding<String?> {
        selectedExperimentRef ?? $localSelectedExperimentRef
    }

    static func isTerminal(_ task: ObservedTask) -> Bool {
        let terminalStates = ["COMPLETED", "FAILED", "CANCELLED", "STOPPED"]
        if task.timestamps.completedAt != nil || terminalStates.contains(task.state) ||
            terminalStates.contains(task.executionState) {
            return true
        }
        guard let resultStatus = task.exactResult?.status else { return false }
        guard ["completed", "failed", "cancelled"].contains(task.monitorStatus.rawValue) else { return false }
        return ["PASS", "FAILED", "CANCELLED"].contains(resultStatus)
    }

    private var activePendingFollowUp: PendingFollowUp? {
        guard let pending = turnMetaStore.pendingFollowUp,
              !pending.isQueuedBehindRunning else { return nil }
        let matchesThread = pending.threadIdentity == threadIdentity ||
            turns.contains(where: { $0.taskRef == pending.parentTaskRef })
        guard matchesThread else { return nil }
        if let assigned = pending.assignedTaskRef,
           turns.contains(where: { $0.taskRef == assigned }) {
            return nil
        }
        return pending
    }

    private var turnRefsKey: String {
        turns.map {
            let qKey = $0.pendingQuestion.map { "\($0.toolUseId ?? ""):\($0.question.count):\($0.effectiveQuestions.count)" } ?? ""
            return "\($0.taskRef):\($0.executionRef ?? ""):\($0.monitorStatus.rawValue):\($0.stage):\(qKey)"
        }.joined(separator: "|")
    }

    private var pendingKey: String {
        guard let pending = activePendingFollowUp else { return "none" }
        return "\(pending.id):\(pending.assignedTaskRef ?? "")"
    }

    private var sectionsBuildKey: String {
        "\(turnRefsKey)|tick:\(coordinator.updateTick)|rev:\(turnMetaStore.revision)|pend:\(pendingKey)"
    }

    private func computeSections() -> [RenderedTurnSection] {
        ActivityView.visibleTranscriptTurns(from: turns).map { turn in
            let feed = coordinator.store(for: turn)
            let isRunning = !Self.isTerminal(turn)
            let knownPrompt = turnMetaStore.prompt(for: turn.taskRef)
            let transcript = ChatTranscriptBuilder.build(
                from: feed?.messages ?? [],
                knownUserPrompt: knownPrompt,
                defaultPromptDate: turn.startedDate,
                isTerminal: !isRunning
            )
            // Hide transient startup notice while a newly claimed execution is waiting for its first event
            let rawNotice = feed?.notice
            let filteredNotice: String? = {
                guard let rawNotice else { return nil }
                if isRunning && (
                    rawNotice.contains("No provider turn is linked") ||
                    rawNotice.contains("Waiting for this execution") ||
                    rawNotice.contains("No exact execution")
                ) {
                    return nil
                }
                return rawNotice
            }()
            return RenderedTurnSection(
                id: turn.taskRef,
                turn: turn,
                feed: feed,
                transcript: transcript,
                isRunning: isRunning,
                notice: filteredNotice
            )
        }
    }

    private func syncTurnsAndRefresh() {
        let currentTurnKey = turnRefsKey
        let previousSyncedKey = coordinator.lastSyncedTurnRefsKey
        coordinator.sync(turns: turns, turnRefsKey: currentTurnKey, service: service)
        turnMetaStore.backfillTurnsIfNeeded(turns)
        refreshSectionsIfNeeded(force: previousSyncedKey != currentTurnKey || cachedTurnRefsKey != currentTurnKey)
    }

    private func refreshSectionsIfNeeded(force: Bool = false) {
        let key = sectionsBuildKey
        let currentTurnKey = turnRefsKey
        guard force || key != cachedBuildKey || currentTurnKey != cachedTurnRefsKey else { return }
        let built = computeSections()
        var tx = Transaction()
        tx.disablesAnimations = true
        tx.animation = nil
        withTransaction(tx) {
            cachedBuildKey = key
            cachedTurnRefsKey = currentTurnKey
            cachedSections = built
        }
    }

    private func liveSignature(for sections: [RenderedTurnSection]) -> String {
        let parts = sections.map { sec in
            let count = sec.transcript.entries.count
            let lastID = sec.transcript.entries.last?.id ?? ""
            let lastLen: Int = {
                guard let last = sec.transcript.entries.last else { return 0 }
                switch last {
                case .user(_, let t, _): return t.utf8.count
                case .executionGroup(let g): return g.steps.count
                case .assistant(_, let t, _, _, _, _): return t.utf8.count
                }
            }()
            let planKey = sec.transcript.latestPlan.map {
                "\($0.completedCount)/\($0.totalCount):\($0.activeStep?.id ?? -1)"
            } ?? "noplan"
            let effectiveQuestion = sec.turn.pendingQuestion ?? (sec.isRunning ? sec.transcript.livePendingQuestion : nil)
            let qKey = effectiveQuestion?.toolUseId ?? (effectiveQuestion != nil ? "q" : "")
            return "\(sec.id):\(sec.isRunning):\(sec.turn.stage):\(qKey):\(count):\(lastID):\(lastLen):\(planKey):\(sec.transcript.liveActivityLabel):\(sec.turn.exactResult?.receivedAt ?? "")"
        }
        return parts.joined(separator: ";") + "|pending:\(activePendingFollowUp?.id ?? "none")"
    }

    var body: some View {
        let isCacheValid = cachedBuildKey == sectionsBuildKey &&
            cachedTurnRefsKey == turnRefsKey &&
            coordinator.lastSyncedTurnRefsKey == turnRefsKey &&
            !cachedSections.isEmpty
        let sections = isCacheValid ? cachedSections : computeSections()
        let signature = liveSignature(for: sections)

        GeometryReader { viewport in
            let detailMaxHeight = max(130, min(250, floor(viewport.size.height * 0.25)))
            let paneWidth = max(220, viewport.size.width)
            let paneHeight = max(1, viewport.size.height)
            scrollRegion(
                sections: sections,
                signature: signature,
                detailMaxHeight: detailMaxHeight,
                paneWidth: paneWidth,
                paneHeight: paneHeight
            )
        }
        .onChange(of: threadIdentity) { _ in
            visibleRowLimit = Self.initialVisibleRowLimit
        }
        .task(id: sectionsBuildKey) {
            syncTurnsAndRefresh()
        }
        .onDisappear {
            coordinator.stopAll()
        }
    }

    private func scrollRegion(
        sections: [RenderedTurnSection],
        signature: String,
        detailMaxHeight: CGFloat,
        paneWidth: CGFloat,
        paneHeight: CGFloat
    ) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                transcriptStack(
                    sections: sections,
                    detailMaxHeight: detailMaxHeight,
                    paneWidth: paneWidth,
                    proxy: proxy
                )
            }
            .frame(width: max(1, paneWidth), height: paneHeight)
            .contextMenu {
                Button("复制全部对话") {
                    let fullText = copyableThreadText(sections: sections)
                    guard !fullText.isEmpty else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(fullText, forType: .string)
                }
            }
            .overlay(alignment: .bottom) {
                jumpToBottomOverlay
            }
            .onAppear {
                lastTurnCount = turns.count
            }
            .onChange(of: turns.count) { newCount in
                let appendedNewTurn = lastTurnCount > 0 && newCount > lastTurnCount
                lastTurnCount = newCount
                guard appendedNewTurn else { return }
                following = true
                newActivity = false
                scrollToBottom(proxy: proxy, force: true)
            }
            .onChange(of: signature) { _ in
                guard !loadingEarlier else { return }
                followUpdates(proxy: proxy)
            }
            .onChange(of: activePendingFollowUp?.id) { pendingID in
                guard pendingID != nil else { return }
                // Always jump straight to bottom when the user sends a new message
                following = true
                newActivity = false
                scrollToBottom(proxy: proxy, force: true)
            }
        }
    }

    private func flattenRows(from sections: [RenderedTurnSection]) -> [FlattenedTranscriptRow] {
        var rows: [FlattenedTranscriptRow] = []
        let experiments = experimentJobs
        let targetExperimentTurnID = ActivityInlineExperimentLayout.targetTurnID(
            turns: sections.map {
                ActivityInlineExperimentLayout.TurnInput(
                    id: $0.id,
                    jobRefs: $0.turn.jobs.map(\.jobRef)
                )
            },
            experiments: experiments
        )

        for (turnIndex, section) in sections.enumerated() {
            var needsTurnGap = turnIndex > 0
            func consumeTurnGap() -> Bool {
                let value = needsTurnGap
                needsTurnGap = false
                return value
            }

            let isTargetTurnForExperiments = !experiments.isEmpty && section.id == targetExperimentTurnID
            var insertedInlineExperiment = false

            let entries = section.transcript.entries
            let lastEntryID = entries.last?.id
            let firstUserID: String? = entries.first(where: {
                if case .user = $0 { return true }
                return false
            })?.id
            let lastGroupID: String? = entries.last(where: {
                if case .executionGroup = $0 { return true }
                return false
            })?.id
            let lastAssistantID: String? = entries.last(where: {
                if case .assistant = $0 { return true }
                return false
            })?.id

            if let notice = section.notice {
                rows.append(.notice(id: "\(section.id)::notice", text: notice, isTurnStart: consumeTurnGap()))
            }

            // When the leading entry is the synthetic turn prompt (`turn_prompt`)
            // prepended ahead of a paginated tail, the omitted earlier turns sit
            // *between* the user prompt and the first retained reply. Place the
            // "加载更早对话" control right after the prompt bubble so users never
            // see the prompt jump straight into a late tail without a visible cue.
            let insertLoadEarlierAfterSyntheticPrompt: Bool = {
                guard let first = entries.first, case .user(let id, _, _) = first else {
                    return false
                }
                return id == "turn_prompt"
            }()

            if let feed = section.feed, feed.canLoadEarlier, !insertLoadEarlierAfterSyntheticPrompt {
                rows.append(.loadEarlier(
                    id: "\(section.id)::load-earlier",
                    feed: feed,
                    isTurnStart: consumeTurnGap()
                ))
            }

            if isTargetTurnForExperiments && firstUserID == nil {
                rows.append(.inlineExperiment(
                    id: "\(section.id)::inline-experiments",
                    experiments: experiments,
                    isTurnStart: consumeTurnGap()
                ))
                insertedInlineExperiment = true
            }

            for (index, entry) in entries.enumerated() {
                let prevWasAssistant: Bool = {
                    guard index > 0 else { return false }
                    if case .assistant = entries[index - 1] { return true }
                    return false
                }()
                rows.append(.entry(
                    id: "\(section.id)::\(entry.id)",
                    section: section,
                    entry: entry,
                    isLastInTurn: entry.id == lastEntryID,
                    isLastExecutionGroup: entry.id == lastGroupID,
                    isFirstAssistantInRun: !prevWasAssistant,
                    isLastAssistantInTurn: entry.id == lastAssistantID,
                    isTurnStart: consumeTurnGap()
                ))
                if index == 0, insertLoadEarlierAfterSyntheticPrompt,
                   let feed = section.feed, feed.canLoadEarlier {
                    rows.append(.loadEarlier(
                        id: "\(section.id)::load-earlier",
                        feed: feed,
                        isTurnStart: consumeTurnGap()
                    ))
                }
                if isTargetTurnForExperiments,
                   !insertedInlineExperiment,
                   let firstUserID,
                   entry.id == firstUserID {
                    rows.append(.inlineExperiment(
                        id: "\(section.id)::inline-experiments",
                        experiments: experiments,
                        isTurnStart: consumeTurnGap()
                    ))
                    insertedInlineExperiment = true
                }
            }

            let hasAssistant = entries.contains {
                if case .assistant = $0 { return true }
                return false
            }
            let hasExecutionFeed = (section.turn.executionRef?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) && service != nil
            let awaitingInitialFeed = hasExecutionFeed && (section.feed == nil || section.feed?.hasCompletedInitialLoad == false)
            if !hasAssistant,
               !awaitingInitialFeed,
               let summary = section.turn.exactResult?.summary,
               !summary.isEmpty {
                rows.append(.fallbackSummary(
                    id: "\(section.id)::fallback-summary",
                    section: section,
                    summary: summary,
                    isTurnStart: consumeTurnGap()
                ))
            }

            let effectivePendingQuestion = section.turn.pendingQuestion
                ?? (section.isRunning ? section.transcript.livePendingQuestion : nil)

            if section.isRunning,
               let pendingQuestion = effectivePendingQuestion,
               !pendingQuestion.effectiveQuestions.isEmpty {
                rows.append(.pendingQuestion(
                    id: "pending-question:\(section.id):\(pendingQuestion.toolUseId ?? pendingQuestion.question)",
                    section: section,
                    question: pendingQuestion,
                    isTurnStart: consumeTurnGap()
                ))
            } else if turnIndex == sections.count - 1,
                      !section.isRunning,
                      activePendingFollowUp == nil,
                      !section.turn.isExternalSession,
                      onSendFollowUp != nil {
                let latestAssistantText: String? = {
                    for entry in entries.reversed() {
                        if case .assistant(_, let text, _, _, _, _) = entry {
                            return text
                        }
                    }
                    return section.turn.exactResult?.summary
                }()
                if let text = latestAssistantText,
                   let fallbackQuestion = StructuredOptionParser.parse(text) {
                    rows.append(.pendingQuestion(
                        id: "md-fallback:\(section.id):\(fallbackQuestion.toolUseId ?? "")",
                        section: section,
                        question: fallbackQuestion,
                        isTurnStart: consumeTurnGap()
                    ))
                }
            }

            if isTargetTurnForExperiments && !insertedInlineExperiment {
                rows.append(.inlineExperiment(
                    id: "\(section.id)::inline-experiments",
                    experiments: experiments,
                    isTurnStart: consumeTurnGap()
                ))
                insertedInlineExperiment = true
            }

            if section.isRunning {
                let waitingForUser = section.turn.stage == "WAITING_INPUT" || effectivePendingQuestion != nil
                if !waitingForUser || effectivePendingQuestion == nil {
                    let hasAgentOutput = entries.contains {
                        switch $0 {
                        case .assistant, .executionGroup: return true
                        case .user: return false
                        }
                    }
                    let statusText: String = {
                        if waitingForUser { return "等待你的选择…" }
                        if !hasAgentOutput {
                            return section.transcript.liveThinking
                                ? "Thinking..."
                                : "Waiting for \(section.turn.providerDisplayName)..."
                        }
                        return section.transcript.liveActivityLabel
                    }()
                    rows.append(.liveStatus(
                        id: "\(section.id)::live-status",
                        plan: section.transcript.latestPlan,
                        statusText: statusText,
                        isTurnStart: consumeTurnGap()
                    ))
                }
            }

            if entries.isEmpty && section.notice == nil && !section.isRunning && section.turn.exactResult == nil && !insertedInlineExperiment {
                let placeholder = (section.feed?.loading == true) ? "正在加载对话记录…" : "暂无对话输出。"
                rows.append(.emptyPlaceholder(
                    id: "\(section.id)::empty",
                    text: placeholder,
                    isTurnStart: consumeTurnGap()
                ))
            }
        }

        if let pending = activePendingFollowUp {
            rows.append(.pendingFollowUp(pending))
        }
        return rows
    }

    private func transcriptStack(
        sections: [RenderedTurnSection],
        detailMaxHeight: CGFloat,
        paneWidth: CGFloat,
        proxy: ScrollViewProxy
    ) -> some View {
        let horizontalPadding: CGFloat = paneWidth < 640 ? 20 : 32
        let contentWidth = max(
            160,
            min(ActivityMarkdownView.readingWidth, floor(paneWidth - horizontalPadding * 2))
        )
        let allRows = flattenRows(from: sections)
        let hiddenRowCount = max(0, allRows.count - visibleRowLimit)
        let rows = hiddenRowCount > 0 ? Array(allRows.suffix(visibleRowLimit)) : allRows
        let anchorID = rows.first?.id

        // Deterministic `VStack` (instead of `LazyVStack`) paired with static GPU-cached
        // `IntrinsicTextHostView` layers completely eliminates macOS 26 `LazySubviewPlacements`
        // <-> `LazyLayoutCacheItem.AllItemsPhaseMutation` fast-scroll transaction deadlocks.
        return VStack(alignment: .leading, spacing: 14) {
            if hiddenRowCount > 0 {
                Button {
                    following = false
                    loadingEarlier = true
                    let targetAnchor = anchorID
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    tx.animation = nil
                    withTransaction(tx) {
                        visibleRowLimit += Self.visibleRowStep
                    }
                    DispatchQueue.main.async {
                        if let targetAnchor {
                            var scrollTx = Transaction()
                            scrollTx.disablesAnimations = true
                            scrollTx.animation = nil
                            withTransaction(scrollTx) {
                                proxy.scrollTo(targetAnchor, anchor: .top)
                            }
                        }
                        loadingEarlier = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 11, weight: .medium))
                        Text("展开更早的 \(hiddenRowCount) 条对话内容")
                            .font(DS.Font.meta)
                    }
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(DS.Palette.surfaceSecondary.opacity(0.75))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(DS.Palette.border, lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)
                .focusable(false)
            }

            ForEach(rows) { row in
                flattenedRowView(
                    row,
                    detailMaxHeight: detailMaxHeight,
                    contentWidth: contentWidth,
                    proxy: proxy
                )
                .padding(.top, row.topTurnGap)
                .frame(width: contentWidth, alignment: .leading)
                .id(row.id)
            }
            Color.clear.frame(height: 1).id("thread-bottom-anchor")
        }
        .frame(width: contentWidth, alignment: .leading)
        .padding(.horizontal, horizontalPadding)
        .padding(.top, 44)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity)
        .transaction { $0.animation = nil }
        .background(ActivityScrollObserver(bottomSignal: bottomScrollSignal) { atBottom in
            if following != atBottom { following = atBottom }
            if atBottom && newActivity { newActivity = false }
        })
    }

    @ViewBuilder
    private func flattenedRowView(
        _ row: FlattenedTranscriptRow,
        detailMaxHeight: CGFloat,
        contentWidth: CGFloat,
        proxy: ScrollViewProxy
    ) -> some View {
        switch row {
        case .notice(_, let text, _):
            Text(text)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

        case .loadEarlier(_, let feed, _):
            loadEarlierButton(feed: feed)

        case .entry(_, let section, let entry, let isLastInTurn, let isLastExecutionGroup, let isFirstAssistantInRun, let isLastAssistantInTurn, _):
            entryView(
                for: entry,
                section: section,
                isLastInTurn: isLastInTurn,
                isLastExecutionGroup: isLastExecutionGroup,
                isFirstAssistantInRun: isFirstAssistantInRun,
                isLastAssistantInTurn: isLastAssistantInTurn,
                detailMaxHeight: detailMaxHeight,
                contentWidth: contentWidth
            )

        case .fallbackSummary(_, let section, let summary, _):
            AssistantMessageView(
                text: summary,
                prepared: nil,
                providerName: section.turn.providerDisplayName,
                date: section.turn.completedDate,
                truncated: false,
                showActions: !section.isRunning,
                onSendToGemini: {
                    GeminiDesktopBridge.handoff(
                        rootTitle: turns.first?.titleText ?? section.turn.titleText,
                        latestTurn: turns.last ?? section.turn,
                        threadIdentity: threadIdentity,
                        turnCount: turns.count,
                        replyText: summary,
                        turns: turns
                    )
                },
                onRetry: (!section.turn.isExternalSession && !section.isRunning && onRetryTurn != nil)
                    ? { onRetryTurn?(section.turn) }
                    : nil
            )

        case .pendingQuestion(_, let section, let pendingQuestion, _):
            PendingQuestionCardView(
                task: section.turn,
                question: pendingQuestion
            ) { answer in
                if pendingQuestion.source == StructuredOptionParser.fallbackSource {
                    await onSendFollowUp?(section.turn, answer)
                } else if let onAnswerQuestion {
                    try await onAnswerQuestion(section.turn, answer)
                } else {
                    let target = ConversationTurnStore.shared.resolveTarget(for: section.turn)
                    _ = try await DispatchClient.sendInput(target: target, taskRef: section.turn.taskRef, input: answer)
                }
            }

        case .inlineExperiment(_, let experiments, _):
            InlineExperimentCardView(
                experiments: experiments,
                selectedExperimentRef: effectiveSelectedExperimentBinding,
                contentWidth: contentWidth,
                onCancel: onCancelJob,
                onAnnotateVerdict: onAnnotateVerdict
            )

        case .liveStatus(_, let plan, let statusText, _):
            LivePlanProgressView(plan: plan, statusText: statusText)
                .padding(.leading, 2)
                .padding(.top, 2)

        case .emptyPlaceholder(_, let text, _):
            Text(text)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textTertiary)

        case .pendingFollowUp(let pending):
            VStack(alignment: .leading, spacing: 12) {
                UserMessageBubbleView(
                    text: pending.prompt,
                    date: pending.sentAt,
                    maxContainerWidth: contentWidth
                )
                HStack(spacing: 8) {
                    BrailleSpinnerView()
                    Text("正在发送追问并同步会话上下文…")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                }
                .padding(.leading, 4)
            }
        }
    }

    private func loadEarlierButton(feed: ActivityStore) -> some View {
        Button {
            guard !feed.loading else { return }
            following = false
            loadingEarlier = true
            Task { @MainActor in
                await feed.refresh(older: true)
                // Rebuild cached sections synchronously while `loadingEarlier` is still
                // true so `.onChange(of: signature)` never treats older history as a new
                // live message, and do NOT call `proxy.scrollTo(..., anchor: .top)` —
                // everything above this inline button has unchanged height in the flipped
                // NSScrollView, so leaving scroll origin untouched expands earlier items
                // smoothly in place with zero downward jump.
                coordinator.notifyImmediateUpdate()
                refreshSectionsIfNeeded(force: true)
                DispatchQueue.main.async {
                    loadingEarlier = false
                }
            }
        } label: {
            HStack(spacing: 6) {
                if feed.loading {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.8)
                } else {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 11, weight: .medium))
                }
                Text(feed.loading ? "正在加载本轮更早记录…" : "加载本轮更早记录")
                    .font(DS.Font.meta)
            }
            .foregroundStyle(DS.Palette.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(DS.Palette.surfaceSecondary.opacity(0.75))
            )
            .overlay(
                Capsule()
                    .strokeBorder(DS.Palette.border, lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(feed.loading || !feed.canLoadEarlier)
    }

    @ViewBuilder
    private func entryView(
        for entry: ChatTranscriptEntry,
        section: RenderedTurnSection,
        isLastInTurn: Bool,
        isLastExecutionGroup: Bool,
        isFirstAssistantInRun: Bool,
        isLastAssistantInTurn: Bool,
        detailMaxHeight: CGFloat,
        contentWidth: CGFloat
    ) -> some View {
        let turn = section.turn
        switch entry {
        case .user(_, let text, let date):
            UserMessageBubbleView(text: text, date: date, maxContainerWidth: contentWidth)
        case .executionGroup(let group):
            let expansionKey = "\(section.id)::\(group.id)"
            let completedTurnPlan: TaskPlanSnapshot? = {
                guard !section.isRunning, isLastExecutionGroup,
                      let rawPlan = section.transcript.latestPlan else { return nil }
                let passed = turn.resultPassed || turn.monitorStatus == .completed
                return rawPlan.resolved(turnCompletedCleanly: passed)
            }()
            ExecutionSummaryCardView(
                group: group,
                active: section.isRunning && isLastInTurn,
                completedPlan: completedTurnPlan,
                maxDetailHeight: detailMaxHeight,
                isExpanded: setMembershipBinding(in: $expandedGroupIDs, key: expansionKey),
                isUnfolded: setMembershipBinding(in: $unfoldedGroupIDs, key: expansionKey),
                isPlanExpanded: setMembershipBinding(in: $expandedPlanTurnIDs, key: section.id),
                expandedThoughtIDs: $expandedThoughtIDs,
                thoughtKeyPrefix: expansionKey
            )
        case .assistant(_, let text, let prepared, let date, _, let truncated):
            AssistantMessageView(
                text: text,
                prepared: prepared,
                providerName: turn.providerDisplayName,
                date: date,
                truncated: truncated,
                showHeader: isFirstAssistantInRun,
                showActions: !section.isRunning && isLastAssistantInTurn,
                onSendToGemini: {
                    GeminiDesktopBridge.handoff(
                        rootTitle: turns.first?.titleText ?? turn.titleText,
                        latestTurn: turns.last ?? turn,
                        threadIdentity: threadIdentity,
                        turnCount: turns.count,
                        replyText: text,
                        turns: turns
                    )
                },
                onRetry: (!turn.isExternalSession && !section.isRunning && onRetryTurn != nil)
                    ? { onRetryTurn?(turn) }
                    : nil
            )
        }
    }

    private func setMembershipBinding(in set: Binding<Set<String>>, key: String) -> Binding<Bool> {
        Binding(
            get: { set.wrappedValue.contains(key) },
            set: { present in
                if present {
                    set.wrappedValue.insert(key)
                } else {
                    set.wrappedValue.remove(key)
                }
            }
        )
    }

    /// Unified `agy`-CLI-style live footer:
    /// `⣽  1/6 steps · Running command...`
    /// `  ⎿  ✓ 核查治理规范、磁盘容量与冷盘I/O状态`
    /// `     ● 清点XPL与BTC可用日期与7路流结构`
    /// `     ○ 展开XPL与BTC数据至/hot并转Parquet`
    @ViewBuilder
    private func turnLivePlanAndStatus(for section: RenderedTurnSection) -> some View {
        if section.isRunning {
            let effectivePendingQuestion = section.turn.pendingQuestion ?? section.transcript.livePendingQuestion
            let waitingForUser = section.turn.stage == "WAITING_INPUT" || effectivePendingQuestion != nil
            let entries = section.transcript.entries
            let hasAgentOutput = entries.contains {
                switch $0 {
                case .assistant, .executionGroup: return true
                case .user: return false
                }
            }
            let statusText: String = {
                if waitingForUser {
                    return "等待你的选择…"
                }
                // A WAITING_JOBS task is alive but no longer thinking: the agent
                // turn ended and child jobs own the remaining work.
                if let jobSummary = section.turn.jobActivitySummary {
                    return jobSummary
                }
                if !hasAgentOutput {
                    return section.transcript.liveThinking
                        ? "Thinking..."
                        : "Waiting for \(section.turn.providerDisplayName)..."
                }
                return section.transcript.liveActivityLabel
            }()
            if !waitingForUser || effectivePendingQuestion == nil {
                LivePlanProgressView(
                    plan: section.transcript.latestPlan,
                    statusText: statusText
                )
                .padding(.leading, 2)
                .padding(.top, 2)
            }
        }
    }

    @ViewBuilder
    private func fallbackResultSummary(for section: RenderedTurnSection) -> some View {
        let hasAssistant = section.transcript.entries.contains {
            if case .assistant = $0 { return true }
            return false
        }
        let hasExecutionFeed = (section.turn.executionRef?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) && service != nil
        let awaitingInitialFeed = hasExecutionFeed && (section.feed == nil || section.feed?.hasCompletedInitialLoad == false)
        if !hasAssistant,
           !awaitingInitialFeed,
           let result = section.turn.exactResult,
           let summary = result.summary,
           !summary.isEmpty {
            AssistantMessageView(
                text: summary,
                prepared: nil,
                providerName: section.turn.providerDisplayName,
                date: section.turn.completedDate,
                truncated: false,
                showActions: !section.isRunning,
                onSendToGemini: {
                    GeminiDesktopBridge.handoff(
                        rootTitle: turns.first?.titleText ?? section.turn.titleText,
                        latestTurn: turns.last ?? section.turn,
                        threadIdentity: threadIdentity,
                        turnCount: turns.count,
                        replyText: summary,
                        turns: turns
                    )
                },
                onRetry: (!section.turn.isExternalSession && !section.isRunning && onRetryTurn != nil)
                    ? { onRetryTurn?(section.turn) }
                    : nil
            )
        }
    }

    @ViewBuilder
    private var jumpToBottomOverlay: some View {
        if !following {
            JumpToBottomCircleButton(hasNewActivity: newActivity) {
                following = true
                newActivity = false
                requestBottomScroll(force: true)
            }
            .padding(.bottom, 14)
        }
    }

    private func copyableThreadText(sections: [RenderedTurnSection]) -> String {
        var blocks: [String] = []
        for section in sections {
            let provider = section.turn.providerDisplayName
            var hasAssistant = false
            for entry in section.transcript.entries {
                switch entry {
                case .user(_, let text, _):
                    blocks.append("你:\n\(text)")
                case .executionGroup(let group):
                    blocks.append("[\(group.summaryLine)]")
                case .assistant(_, let text, _, _, _, _):
                    hasAssistant = true
                    blocks.append("\(provider):\n\(text)")
                }
            }
            if !hasAssistant, let summary = section.turn.exactResult?.summary, !summary.isEmpty {
                blocks.append("\(provider):\n\(summary)")
            }
        }
        if let pending = activePendingFollowUp {
            blocks.append("你:\n\(pending.prompt)")
        }
        return blocks.joined(separator: "\n\n")
    }

    private func followUpdates(proxy _: ScrollViewProxy) {
        // Never yank the viewport to the bottom when a reply arrives or expands;
        // let new content unfold downward from the current reading position and
        // expose the jump-to-bottom control if the user wants to skip ahead.
        if following {
            following = false
        }
        newActivity = true
    }

    private func scrollToBottom(proxy: ScrollViewProxy, force: Bool) {
        guard !scrollScheduled else { return }
        scrollScheduled = true
        DispatchQueue.main.async {
            defer { scrollScheduled = false }
            guard following && (force || expandedGroupIDs.isEmpty) else { return }
            var tx = Transaction()
            tx.disablesAnimations = true
            tx.animation = nil
            withTransaction(tx) {
                proxy.scrollTo("thread-bottom-anchor", anchor: .bottom)
            }
        }
    }

    private func requestBottomScroll(force: Bool) {
        guard !scrollScheduled else { return }
        scrollScheduled = true
        DispatchQueue.main.async {
            defer { scrollScheduled = false }
            if following && (force || expandedGroupIDs.isEmpty) {
                bottomScrollSignal &+= 1
            }
        }
    }
}

/// Pure CoreAnimation `CATextLayer` braille spinner (`⣽`).
/// Driven by a shared `.default`-mode RunLoop timer so ticks automatically pause during
/// `.eventTracking` live scrolling and NEVER invalidate SwiftUI's `NSHostingView` tree.
struct BrailleSpinnerView: View {
    var body: some View {
        LayerBrailleSpinnerRepresentable()
            .frame(width: 14, height: 15)
    }
}

private struct LayerBrailleSpinnerRepresentable: NSViewRepresentable {
    func makeNSView(context: Context) -> BrailleSpinnerNSView { BrailleSpinnerNSView() }
    func updateNSView(_ nsView: BrailleSpinnerNSView, context: Context) { nsView.refreshAppearance() }
    static func dismantleNSView(_ nsView: BrailleSpinnerNSView, coordinator: ()) { nsView.unregister() }
}

@MainActor
private final class BrailleSpinnerTicker {
    static let shared = BrailleSpinnerTicker()
    private static let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    private let subscribers = NSHashTable<BrailleSpinnerNSView>.weakObjects()
    private var timer: Timer?
    private var index = 0

    var currentGlyph: String { Self.frames[index % Self.frames.count] }

    func register(_ view: BrailleSpinnerNSView) {
        subscribers.add(view)
        view.applyGlyph(currentGlyph)
        ensureTimer()
    }

    func unregister(_ view: BrailleSpinnerNSView) {
        subscribers.remove(view)
        if subscribers.allObjects.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    private func ensureTimer() {
        guard timer == nil else { return }
        // Schedule strictly in `.default` mode (NOT `.common`) so live trackpad/mouse
        // scrolling in `.eventTracking` mode gets 100% uninterrupted frame budget.
        let t = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.step()
            }
        }
        RunLoop.main.add(t, forMode: .default)
        timer = t
    }

    private func step() {
        let active = subscribers.allObjects.filter { $0.window != nil }
        guard !active.isEmpty else {
            timer?.invalidate()
            timer = nil
            return
        }
        index = (index + 1) % Self.frames.count
        let glyph = Self.frames[index]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for view in active {
            view.applyGlyph(glyph)
        }
        CATransaction.commit()
    }
}

final class BrailleSpinnerNSView: NSView {
    private let textLayer = CATextLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        textLayer.alignmentMode = .center
        textLayer.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
        textLayer.fontSize = 12
        textLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        layer?.addSublayer(textLayer)
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.frame = bounds
        textLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            textLayer.contentsScale = window?.backingScaleFactor ?? 2
            refreshAppearance()
            BrailleSpinnerTicker.shared.register(self)
        } else {
            BrailleSpinnerTicker.shared.unregister(self)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            textLayer.foregroundColor = NSColor(DS.Palette.accent).cgColor
            CATransaction.commit()
        }
    }

    func applyGlyph(_ glyph: String) {
        textLayer.string = glyph
    }

    @MainActor
    func unregister() {
        BrailleSpinnerTicker.shared.unregister(self)
    }
}

/// Renders `agy` CLI's live task planning & step progress block:
/// `⣽  1/6 steps · Running command...`
/// `  ⎿  ✓ 核查治理规范、磁盘容量与冷盘I/O状态`
/// `     ● 清点XPL与BTC可用日期与7路流结构`
/// `     ○ 展开XPL与BTC数据至/hot并转Parquet`
private struct LivePlanProgressView: View {
    let plan: TaskPlanSnapshot?
    let statusText: String
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                BrailleSpinnerView()
                if let plan {
                    HStack(spacing: 6) {
                        Text(plan.progressFractionText)
                            .font(DS.Font.mono(11.5, weight: .medium))
                            .foregroundStyle(DS.Palette.textPrimary)
                        Text("·")
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Palette.textTertiary)
                        Text(statusText)
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } else {
                    Text(statusText)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }

            if let plan, !plan.steps.isEmpty {
                PlanChecklistTreeView(steps: plan.steps)
                    .padding(.leading, 8)
            }
        }
        .saturation(isPaneDimmed ? 0.30 : 1.0)
        .opacity(isPaneDimmed ? 0.48 : 1.0)
    }
}

private struct PlanChecklistTreeView: View {
    let steps: [PlanStepItem]

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Text("⎿")
                .font(DS.Font.mono(11.5))
                .foregroundStyle(DS.Palette.textTertiary)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(steps) { step in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        stepMarker(for: step.status)
                            .frame(width: 11, alignment: .center)
                        Text(step.title)
                            .font(step.status == .inProgress ? DS.Font.bodyEmphasis : DS.Font.body)
                            .foregroundStyle(stepTextColor(for: step.status))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func stepMarker(for status: PlanStepStatus) -> some View {
        switch status {
        case .completed:
            Text("✓")
                .font(DS.Font.mono(11, weight: .bold))
                .foregroundStyle(DS.Palette.success)
        case .inProgress:
            Text("●")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(DS.Palette.warning)
        case .pending:
            Text("○")
                .font(.system(size: 9.5, weight: .regular))
                .foregroundStyle(DS.Palette.textTertiary)
        }
    }

    private func stepTextColor(for status: PlanStepStatus) -> Color {
        switch status {
        case .completed:
            return DS.Palette.textTertiary
        case .inProgress:
            return DS.Palette.textPrimary
        case .pending:
            return DS.Palette.textSecondary
        }
    }
}

/// Centered Codex Desktop-style translucent scroll-to-bottom circular button using official macOS Liquid Glass.
private struct JumpToBottomCircleButton: View {
    let hasNewActivity: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(
                    hasNewActivity
                        ? DS.Palette.accent
                        : (hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                )
                .frame(width: 34, height: 34)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(hovering ? 0.07 : 0))
                )
                .glassEffect(.regular.interactive(), in: .circle)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(hasNewActivity ? "有新消息 · 回到底部" : "回到底部")
        .accessibilityLabel(hasNewActivity ? "有新消息，回到底部" : "回到底部")
    }
}

/// Gemini-Desktop-inspired left-aligned user prompt bubble.
/// Supports multi-line text drag selection, quick copy, and clean folding only for huge multi-page task specs.
struct UserMessageBubbleView: View {
    let text: String
    let date: Date?
    let maxContainerWidth: CGFloat
    @State private var isExpanded = false
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed
    private var preferences = TypographyPreferences()

    private static let foldLineLimit = 18
    private static let foldCharLimit = 1200

    init(
        text: String,
        date: Date?,
        maxContainerWidth: CGFloat = ActivityMarkdownView.readingWidth
    ) {
        self.text = text
        self.date = date
        self.maxContainerWidth = maxContainerWidth
    }

    private var allLines: [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }

    private var shouldFoldByDefault: Bool {
        allLines.count > Self.foldLineLimit || text.count > Self.foldCharLimit
    }

    private var displayedText: String {
        guard shouldFoldByDefault && !isExpanded else { return text }
        return Self.previewText(for: text)
    }

    /// Slices a long Markdown prompt cleanly for the collapsed bubble state, closing any
    /// unclosed fenced code block so the Markdown parser never swallows trailing content.
    static func previewText(for text: String, maxLines: Int = 10, maxChars: Int = 700) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var sliced = Array(lines.prefix(maxLines)).joined(separator: "\n")
        if sliced.count > maxChars {
            sliced = String(sliced.prefix(maxChars))
        }
        let fenceCount = sliced.components(separatedBy: "\n").filter {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("```")
        }.count
        if fenceCount % 2 == 1 {
            return sliced + "\n```\n…"
        }
        return sliced + "…"
    }

    static func hasMarkdownStructure(_ text: String) -> Bool {
        if text.contains("**") || text.contains("`") || text.contains("```") {
            return true
        }
        for rawLine in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("# ") || trimmed.hasPrefix("## ") || trimmed.hasPrefix("### ")
                || trimmed.hasPrefix("> ") || trimmed.hasPrefix("|")
                || SelectableMarkdownRenderer.parseListItem(rawLine) != nil {
                return true
            }
        }
        return false
    }

    private var bubbleContentWidth: CGFloat {
        let isRichOrMultiLine = displayedText.contains("\n") || Self.hasMarkdownStructure(displayedText)
        let font = SelectableMarkdownRenderer.baseFont(for: preferences.style)
        let widestLine = displayedText.components(separatedBy: .newlines)
            .map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) }
            .max() ?? 40
        let maxBubbleCap: CGFloat = isRichOrMultiLine ? 680 : 600
        let trailingReserve: CGFloat = maxContainerWidth < 560 ? 14 : (isRichOrMultiLine ? 24 : 44)
        let maxAllowedInnerWidth = max(110, min(maxBubbleCap, floor(maxContainerWidth - 28 - trailingReserve)))
        if isRichOrMultiLine {
            return min(maxAllowedInnerWidth, max(120, widestLine + 24))
        }
        return min(maxAllowedInnerWidth, max(44, widestLine + 8))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("你")
                    .font(DS.Font.metaEmphasis)
                    .foregroundStyle(isPaneDimmed ? DS.Palette.textTertiary : DS.Palette.textSecondary)
                if let date {
                    Text(RelativeTime.clock(date))
                        .font(DS.Font.mono(10))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                Spacer(minLength: 8)
            }
            .opacity(isPaneDimmed ? 0.50 : 1.0)

            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    ActivityMarkdownView(text: displayedText, compact: true)
                        .equatable()
                        .frame(width: bubbleContentWidth, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)

                    if shouldFoldByDefault {
                        HStack(spacing: 10) {
                            Button(isExpanded ? "收起长指令" : "展开完整指令（共 \(allLines.count) 行）") {
                                isExpanded.toggle()
                            }
                            .buttonStyle(.plain)
                            .font(DS.Font.micro)
                            .foregroundStyle(DS.Palette.accent)

                            CopyButton(text: text, label: "复制提问")
                        }
                        .padding(.top, 2)
                        .saturation(isPaneDimmed ? 0.30 : 1.0)
                        .opacity(isPaneDimmed ? 0.48 : 1.0)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            isPaneDimmed
                                ? Color.primary.opacity(0.025)
                                : Color.primary.opacity(0.045)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isPaneDimmed
                                ? Color.primary.opacity(0.04)
                                : Color.primary.opacity(0.08),
                            lineWidth: 0.5
                        )
                )
                .contextMenu {
                    Button("复制提问") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }

                Spacer(minLength: 0)
            }
        }
    }
}

/// `agy`-CLI-style structured execution timeline:
/// - `○ Thought for 19.8s (...)`
/// - `● Explored 1 file (AGENTS.md)`
/// - `● Ran 2 commands (df -hT / /work /hot ... · which orion-mkt-reco...)`
/// - `… 8 more actions (1 read, 7 commands) …`
/// With one-click raw output expansion (`展开日志` / `收起日志`) for selectable log inspection.
private struct ExecutionSummaryCardView: View {
    let group: ExecutionActivityGroup
    let active: Bool
    let completedPlan: TaskPlanSnapshot?
    let maxDetailHeight: CGFloat
    @Binding var isExpanded: Bool
    @Binding var isUnfolded: Bool
    @Binding var isPlanExpanded: Bool
    @Binding var expandedThoughtIDs: Set<String>
    let thoughtKeyPrefix: String
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed
    private var preferences = TypographyPreferences()

    init(
        group: ExecutionActivityGroup,
        active: Bool,
        completedPlan: TaskPlanSnapshot?,
        maxDetailHeight: CGFloat,
        isExpanded: Binding<Bool>,
        isUnfolded: Binding<Bool>,
        isPlanExpanded: Binding<Bool>,
        expandedThoughtIDs: Binding<Set<String>>,
        thoughtKeyPrefix: String
    ) {
        self.group = group
        self.active = active
        self.completedPlan = completedPlan
        self.maxDetailHeight = maxDetailHeight
        self._isExpanded = isExpanded
        self._isUnfolded = isUnfolded
        self._isPlanExpanded = isPlanExpanded
        self._expandedThoughtIDs = expandedThoughtIDs
        self.thoughtKeyPrefix = thoughtKeyPrefix
    }

    var body: some View {
        let folded = group.foldedFeed
        let visibleRows = isUnfolded ? folded.allRows : folded.headRows
        let lastRowID = folded.allRows.last?.id

        if !folded.allRows.isEmpty || completedPlan != nil || isExpanded {
            VStack(alignment: .leading, spacing: 5) {
                if !folded.allRows.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(visibleRows) { row in
                            feedRowView(
                                row,
                                isActiveTail: active && row.id == lastRowID,
                                showTrailingToggle: row.id == lastRowID && (isUnfolded || folded.hiddenSummary == nil)
                            )
                        }

                        if !isUnfolded, let hiddenSummary = folded.hiddenSummary {
                            Button {
                                isUnfolded = true
                            } label: {
                                Text(hiddenSummary)
                                    .font(DS.Font.mono(11))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                    .padding(.leading, 18)
                                    .padding(.vertical, 1)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("点击展开折叠的中间执行步骤")

                            ForEach(folded.tailRows) { row in
                                feedRowView(
                                    row,
                                    isActiveTail: active && row.id == lastRowID,
                                    showTrailingToggle: row.id == lastRowID
                                )
                            }
                        }
                    }
                    .saturation(isPaneDimmed ? 0.25 : 1.0)
                    .opacity(isPaneDimmed ? 0.46 : 1.0)
                }

                if let completedPlan, !completedPlan.steps.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Button {
                            isPlanExpanded.toggle()
                        } label: {
                            HStack(spacing: 6) {
                                Text("✓")
                                    .font(DS.Font.mono(11, weight: .bold))
                                    .foregroundStyle(DS.Palette.success)
                                    .frame(width: 11, alignment: .center)
                                Text(completedPlan.progressFractionText)
                                    .font(DS.Font.mono(11, weight: .medium))
                                    .foregroundStyle(DS.Palette.textSecondary)
                                if let duration = group.durationText {
                                    Text("· \(duration)")
                                        .font(DS.Font.micro)
                                        .monospacedDigit()
                                        .foregroundStyle(DS.Palette.textTertiary)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                    .rotationEffect(.degrees(isPlanExpanded ? 90 : 0))
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if isPlanExpanded {
                            PlanChecklistTreeView(steps: completedPlan.steps)
                                .padding(.leading, 6)
                        }
                    }
                    .padding(.top, folded.allRows.isEmpty ? 0 : 2)
                    .saturation(isPaneDimmed ? 0.25 : 1.0)
                    .opacity(isPaneDimmed ? 0.46 : 1.0)
                }

                if isExpanded {
                    let logText = group.formattedLogText
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("\(group.steps.count) 项原始执行记录（可多行划词复制）")
                                .font(DS.Font.micro)
                                .foregroundStyle(DS.Palette.textTertiary)
                            Spacer(minLength: 8)
                            if isUnfolded && folded.hiddenSummary != nil {
                                Button("折叠步骤") {
                                    isUnfolded = false
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.micro)
                                .foregroundStyle(DS.Palette.textTertiary)
                                .padding(.trailing, 6)
                            }
                            CopyButton(text: logText, label: "复制日志")
                            Button("收起") {
                                isExpanded = false
                            }
                            .buttonStyle(.plain)
                            .font(DS.Font.micro)
                            .foregroundStyle(DS.Palette.accent)
                            .padding(.leading, 8)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(DS.Palette.surface.opacity(0.5))
                        .saturation(isPaneDimmed ? 0.25 : 1.0)
                        .opacity(isPaneDimmed ? 0.48 : 1.0)

                        SelectableScrollTextView(
                            text: logText,
                            style: preferences.style,
                            monospaced: true,
                            maxHeight: maxDetailHeight
                        )
                    }
                    .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(isPaneDimmed ? 0.40 : 0.75)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border.opacity(isPaneDimmed ? 0.55 : 1.0), lineWidth: 1))
                    .padding(.top, 4)
                }
            }
            .padding(.leading, 2)
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func feedRowView(
        _ row: ExecutionFeedRow,
        isActiveTail: Bool,
        showTrailingToggle: Bool
    ) -> some View {
        switch row {
        case .thought(let id, let durationText, let summary):
            let thoughtKey = "\(thoughtKeyPrefix)::th:\(id)"
            let thoughtExpanded = expandedThoughtIDs.contains(thoughtKey)
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Button {
                    if thoughtExpanded {
                        expandedThoughtIDs.remove(thoughtKey)
                    } else {
                        expandedThoughtIDs.insert(thoughtKey)
                    }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("○")
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(DS.Palette.textTertiary)
                            .frame(width: 11, alignment: .center)

                        let header = durationText.map { "Thought for \($0)" } ?? "Thought"
                        (
                            Text(header)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(DS.Palette.textSecondary)
                            + Text(summary.isEmpty ? "" : " (\(summary))")
                                .font(.system(size: 12))
                                .foregroundColor(DS.Palette.textTertiary)
                        )
                        .lineLimit(thoughtExpanded ? nil : 1)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击展开或收起思考摘要")

                Spacer(minLength: 6)

                if showTrailingToggle {
                    rawLogToggleButton
                }
            }

        case .action(_, let category, let verb, let countLabel, let detail, _):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("●")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(dotColor(for: category, isActiveTail: isActiveTail))
                            .frame(width: 11, alignment: .center)

                        actionInlineText(
                            category: category,
                            verb: verb,
                            countLabel: countLabel,
                            detail: detail,
                            isActiveTail: isActiveTail
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击查看原始命令与输出详情")

                Spacer(minLength: 6)

                if showTrailingToggle {
                    rawLogToggleButton
                }
            }
        }
    }

    private var rawLogToggleButton: some View {
        Button {
            isExpanded.toggle()
        } label: {
            HStack(spacing: 3) {
                if let duration = group.durationText, !active, completedPlan == nil {
                    Text("\(duration) ·")
                        .font(DS.Font.micro)
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                Text(isExpanded ? "收起日志" : "详情")
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.textTertiary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
    }

    private func dotColor(for category: ExecutionActionCategory, isActiveTail: Bool) -> Color {
        if category == .error { return DS.Palette.error }
        if isActiveTail { return DS.Palette.warning }
        return DS.Palette.success
    }

    private func verbColor(for category: ExecutionActionCategory, isActiveTail: Bool) -> Color {
        if category == .error { return DS.Palette.error }
        if isActiveTail { return DS.Palette.warning }
        return DS.Palette.textPrimary
    }

    private func actionInlineText(
        category: ExecutionActionCategory,
        verb: String,
        countLabel: String?,
        detail: String?,
        isActiveTail: Bool
    ) -> Text {
        var combined = Text(verb)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(verbColor(for: category, isActiveTail: isActiveTail))

        if let countLabel, !countLabel.isEmpty {
            combined = combined
                + Text(" \(countLabel)")
                    .font(.system(size: 12))
                    .foregroundColor(DS.Palette.textPrimary)
        }
        if let detail, !detail.isEmpty {
            combined = combined
                + Text(" (\(detail))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(DS.Palette.textTertiary)
        }
        return combined
    }
}

private struct AssistantMessageView: View {
    let text: String
    let prepared: MarkdownContent?
    let providerName: String
    let date: Date?
    let truncated: Bool
    let showHeader: Bool
    let showActions: Bool
    let onSendToGemini: (() -> Void)?
    let onRetry: (() -> Void)?
    @State private var copiedFlash = false
    @State private var sentFlash = false
    @State private var retryFlash = false
    @State private var revealed = false
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed

    init(
        text: String,
        prepared: MarkdownContent?,
        providerName: String,
        date: Date?,
        truncated: Bool,
        showHeader: Bool = true,
        showActions: Bool = true,
        onSendToGemini: (() -> Void)? = nil,
        onRetry: (() -> Void)? = nil
    ) {
        self.text = text
        self.prepared = prepared
        self.providerName = providerName
        self.date = date
        self.truncated = truncated
        self.showHeader = showHeader
        self.showActions = showActions
        self.onSendToGemini = onSendToGemini
        self.onRetry = onRetry
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showHeader {
                HStack(spacing: 8) {
                    Text(providerName)
                        .font(DS.Font.metaEmphasis)
                        .foregroundStyle(DS.Palette.textSecondary)
                    if let date {
                        Text(RelativeTime.clock(date))
                            .font(DS.Font.mono(10))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                    Spacer(minLength: 8)
                }
                .opacity(isPaneDimmed ? 0.48 : 1.0)
            }
            if let prepared {
                ActivityMarkdownView(text: text, prepared: prepared).equatable()
            } else {
                DeferredActivityMarkdownView(text: text, monospaced: false)
            }
            if truncated {
                Text("消息已截断至 16 KB")
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .opacity(isPaneDimmed ? 0.48 : 1.0)
            }
            if showActions {
                HStack(spacing: 4) {
                    AssistantIconActionButton(
                        systemImage: copiedFlash ? "checkmark" : "doc.on.doc",
                        active: copiedFlash,
                        help: "复制回复"
                    ) {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(text, forType: .string)
                        copiedFlash = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                            copiedFlash = false
                        }
                    }

                    if let onSendToGemini {
                        AssistantIconActionButton(
                            systemImage: sentFlash ? "checkmark" : "sparkles",
                            active: sentFlash,
                            help: "发回 Gemini（按住 ⌥ 只贴不发）"
                        ) {
                            onSendToGemini()
                            sentFlash = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                                sentFlash = false
                            }
                        }
                    }

                    if let onRetry {
                        AssistantIconActionButton(
                            systemImage: retryFlash ? "checkmark" : "arrow.clockwise",
                            active: retryFlash,
                            help: "重试此轮任务"
                        ) {
                            onRetry()
                            retryFlash = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                retryFlash = false
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, 2)
                .opacity(isPaneDimmed ? 0.42 : 1.0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(revealed ? 1 : 0)
        .offset(y: revealed ? 0 : 8)
        .onAppear {
            guard !revealed else { return }
            withAnimation(.easeOut(duration: 0.24)) {
                revealed = true
            }
        }
    }
}

private struct AssistantIconActionButton: View {
    let systemImage: String
    let active: Bool
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(
                    active
                        ? DS.Palette.success
                        : (hovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                )
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovering ? DS.Palette.hover : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Copyable Formatting Helpers

private extension ExecutionActivityGroup {
    var formattedLogText: String {
        steps.map { step in
            let timePrefix = step.date.map { "[\(RelativeTime.clock($0))] " } ?? ""
            let cleanedBody = step.rawText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lines = cleanedBody.components(separatedBy: "\n")
            if lines.count <= 1 {
                return "\(timePrefix)▸ \(step.title)"
            }
            let bodyWithoutHeader: String = {
                guard let first = lines.first else { return cleanedBody }
                let trimmedFirst = first.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
                if trimmedFirst.lowercased().hasPrefix("tool result") ||
                    trimmedFirst.lowercased().hasPrefix("tool error") ||
                    trimmedFirst.lowercased().hasPrefix("tool ·") ||
                    trimmedFirst.lowercased().hasPrefix("thinking") ||
                    trimmedFirst.lowercased().hasPrefix("plan") {
                    return lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return cleanedBody
            }()
            if bodyWithoutHeader.isEmpty {
                return "\(timePrefix)▸ \(step.title)"
            }
            let indented = bodyWithoutHeader
                .components(separatedBy: "\n")
                .map { "    \($0)" }
                .joined(separator: "\n")
            return "\(timePrefix)▸ \(step.title)\n\(indented)"
        }
        .joined(separator: "\n\n")
    }
}

// MARK: - Interactive AskUserQuestion Card

/// Renders structured interactive choices when the provider parks on `AskUserQuestion`
/// (`stage == "WAITING_INPUT"` + `pending_question`), submitting the user's answer via `loop_send_input`.
private struct PendingQuestionCardView: View {
    let task: ObservedTask
    let question: PendingQuestion
    let onSubmit: (String) async throws -> Void

    @State private var selectedIndicesByQuestion: [Int: [Int]] = [:]
    @State private var customText: String = ""
    @State private var submitting = false
    @State private var submittedText: String? = nil
    @State private var errorMessage: String? = nil
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed

    private var items: [PendingQuestionItem] {
        question.effectiveQuestions
    }

    private var isFallback: Bool {
        question.source == StructuredOptionParser.fallbackSource
    }

    private var accentTone: Color {
        isFallback ? DS.Palette.accent : DS.Palette.warning
    }

    private var canSubmit: Bool {
        guard !submitting && submittedText == nil else { return false }
        if !customText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        guard !items.isEmpty else { return false }
        return items.indices.allSatisfy { !(selectedIndicesByQuestion[$0] ?? []).isEmpty }
    }

    private func preselectRecommendedIfNeeded() {
        guard selectedIndicesByQuestion.isEmpty else { return }
        for (qIdx, item) in items.enumerated() {
            if let recIdx = item.options.firstIndex(where: { StructuredOptionParser.isRecommended($0) }) {
                selectedIndicesByQuestion[qIdx] = [recIdx]
            }
        }
    }

    private func toggleSelection(questionIndex: Int, optionIndex: Int, multiSelect: Bool) {
        var current = selectedIndicesByQuestion[questionIndex] ?? []
        if multiSelect {
            if let existing = current.firstIndex(of: optionIndex) {
                current.remove(at: existing)
            } else {
                current.append(optionIndex)
                current.sort()
            }
        } else {
            current = [optionIndex]
        }
        selectedIndicesByQuestion[questionIndex] = current
        errorMessage = nil
    }

    private func buildPayload() -> String {
        let trimmedCustom = customText.trimmingCharacters(in: .whitespacesAndNewlines)
        let useClaudeInkIndex = task.providerText.lowercased().contains("claude")
            && question.source != "loop_ask_user"
            && !isFallback

        if items.count == 1 {
            let item = items[0]
            let picks = selectedIndicesByQuestion[0] ?? []
            if !trimmedCustom.isEmpty {
                if picks.isEmpty {
                    return trimmedCustom
                }
                let labels = picks.compactMap { $0 < item.options.count ? item.options[$0].label : nil }
                return (labels + [trimmedCustom]).joined(separator: " — ")
            }
            if !item.multiSelect, let first = picks.first {
                if useClaudeInkIndex {
                    // Send 1-based option index so Claude Code's Ink AskUserQuestion selector accepts it directly.
                    return "\(first + 1)"
                }
                if first < item.options.count {
                    return item.options[first].label
                }
            }
            let labels = picks.compactMap { $0 < item.options.count ? item.options[$0].label : nil }
            return labels.joined(separator: ", ")
        }
        var lines: [String] = []
        for (qIdx, item) in items.enumerated() {
            let picks = selectedIndicesByQuestion[qIdx] ?? []
            let labels = picks.compactMap { $0 < item.options.count ? item.options[$0].label : nil }
            if !labels.isEmpty {
                let title = !item.question.isEmpty
                    ? item.question
                    : (item.header?.isEmpty == false ? item.header! : "Q\(qIdx + 1)")
                lines.append("\(qIdx + 1). \(title): \(labels.joined(separator: ", "))")
            }
        }
        if !trimmedCustom.isEmpty {
            lines.append(trimmedCustom)
        }
        return lines.joined(separator: "\n")
    }

    private func submitAnswer() {
        let payload = buildPayload().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty, !submitting else { return }
        submitting = true
        errorMessage = nil
        Task {
            do {
                try await onSubmit(payload)
                await MainActor.run {
                    submitting = false
                    submittedText = payload
                }
            } catch {
                await MainActor.run {
                    submitting = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: isFallback ? "checklist" : "questionmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accentTone)
                Text(submittedText == nil ? (isFallback ? "快速确认选项" : "需要你的确认") : "已发送回复，等待继续执行…")
                    .font(DS.Font.metaEmphasis)
                    .foregroundStyle(DS.Palette.textPrimary)
                if let header = items.first?.header, !header.isEmpty, items.count == 1 {
                    Text(header)
                        .font(DS.Font.micro)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(DS.Palette.surfaceSecondary))
                }
                Spacer(minLength: 0)
                if submitting {
                    ProgressView().controlSize(.small)
                }
            }

            if let submittedText {
                HStack(spacing: 8) {
                    BrailleSpinnerView()
                    Text("已提交：\(submittedText)")
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(2)
                }
            } else {
                ForEach(Array(items.enumerated()), id: \.offset) { qIdx, item in
                    VStack(alignment: .leading, spacing: 8) {
                        if items.count > 1, let header = item.header, !header.isEmpty {
                            Text(header)
                                .font(DS.Font.micro)
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                        if !item.question.isEmpty {
                            Text(item.question)
                                .font(DS.Font.bodyEmphasis)
                                .foregroundStyle(DS.Palette.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !item.options.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(item.options.enumerated()), id: \.offset) { optIdx, option in
                                    let isSelected = (selectedIndicesByQuestion[qIdx] ?? []).contains(optIdx)
                                    Button {
                                        toggleSelection(questionIndex: qIdx, optionIndex: optIdx, multiSelect: item.multiSelect)
                                    } label: {
                                        HStack(alignment: .top, spacing: 10) {
                                            Text("\(optIdx + 1)")
                                                .font(DS.Font.mono(11, weight: .semibold))
                                                .foregroundStyle(isSelected ? Color.white : DS.Palette.textSecondary)
                                                .frame(width: 20, height: 20)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                        .fill(isSelected ? DS.Palette.accent : DS.Palette.surfaceSecondary)
                                                )
                                                .padding(.top, 1)

                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(option.label)
                                                    .font(isSelected ? DS.Font.bodyEmphasis : DS.Font.body)
                                                    .foregroundStyle(DS.Palette.textPrimary)
                                                    .multilineTextAlignment(.leading)
                                                    .fixedSize(horizontal: false, vertical: true)
                                                if let desc = option.description, !desc.isEmpty {
                                                    Text(desc)
                                                        .font(DS.Font.meta)
                                                        .foregroundStyle(DS.Palette.textSecondary)
                                                        .multilineTextAlignment(.leading)
                                                        .fixedSize(horizontal: false, vertical: true)
                                                }
                                            }
                                            Spacer(minLength: 8)
                                            Image(systemName: item.multiSelect
                                                ? (isSelected ? "checkmark.square.fill" : "square")
                                                : (isSelected ? "checkmark.circle.fill" : "circle"))
                                                .font(.system(size: 13))
                                                .foregroundStyle(isSelected ? DS.Palette.accent : DS.Palette.textTertiary)
                                                .padding(.top, 2)
                                        }
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 9)
                                        .background(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(isSelected ? DS.Palette.accent.opacity(0.10) : DS.Palette.surface)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .strokeBorder(isSelected ? DS.Palette.accent.opacity(0.65) : DS.Palette.border, lineWidth: 1)
                                        )
                                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(submitting)
                                }
                            }
                        }
                    }
                }

                HStack(spacing: 8) {
                    TextField("或输入自定义回复…", text: $customText)
                        .textFieldStyle(.plain)
                        .font(DS.Font.body)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(DS.Palette.surface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(DS.Palette.border, lineWidth: 1)
                        )
                        .onSubmit {
                            if canSubmit { submitAnswer() }
                        }
                        .disabled(submitting)

                    Button {
                        submitAnswer()
                    } label: {
                        Text(submitting ? "发送中…" : (isFallback ? "确认并继续" : "发送回复"))
                            .font(DS.Font.metaEmphasis)
                            .foregroundStyle(canSubmit ? Color.white : DS.Palette.textTertiary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(canSubmit ? DS.Palette.accent : DS.Palette.surfaceSecondary)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmit)
                }

                if let errorMessage, !errorMessage.isEmpty {
                    Text(errorMessage)
                        .font(DS.Font.micro)
                        .foregroundStyle(DS.Palette.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(accentTone.opacity(isPaneDimmed ? 0.04 : 0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(accentTone.opacity(isPaneDimmed ? 0.25 : 0.45), lineWidth: 1)
        )
        .saturation(isPaneDimmed ? 0.35 : 1.0)
        .opacity(isPaneDimmed ? 0.55 : 1.0)
        .onAppear {
            preselectRecommendedIfNeeded()
        }
    }
}

/// Observe user scrolling without changing NSScrollView's delegate or handling input.
private struct ActivityScrollObserver: NSViewRepresentable {
    var bottomSignal: Int
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.changed = changed
        nsView.applyBottomSignal(bottomSignal)
    }
    static func dismantleNSView(_ nsView: Probe, coordinator: ()) { nsView.disconnect() }

    final class Probe: NSView {
        var changed: ((Bool) -> Void)?
        private var observer: NSObjectProtocol?
        private var transition = ActivityScrollTransition()
        private var pendingValue: Bool?
        private var deliveryScheduled = false
        private var lastBottomSignal: Int?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            disconnect()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.connect() }
        }
        private func connect() {
            guard observer == nil, let scroll = enclosingScrollView else { return }
            observer = NotificationCenter.default.addObserver(forName: NSScrollView.didLiveScrollNotification,
                object: scroll, queue: .main) { [weak self, weak scroll] _ in
                    guard let self, let scroll, let document = scroll.documentView else { return }
                    let bottom = document.bounds.maxY - scroll.contentView.bounds.maxY < 72
                    guard let value = self.transition.update(bottom) else { return }
                    self.pendingValue = value
                    guard !self.deliveryScheduled else { return }
                    self.deliveryScheduled = true
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.deliveryScheduled = false
                        if let latest = self.pendingValue {
                            self.pendingValue = nil
                            self.changed?(latest)
                        }
                    }
                }
            if lastBottomSignal != nil { scrollToBottomImmediate() }
        }

        func applyBottomSignal(_ signal: Int) {
            guard lastBottomSignal != signal else { return }
            lastBottomSignal = signal
            DispatchQueue.main.async { [weak self] in self?.scrollToBottomImmediate() }
        }

        private func scrollToBottomImmediate() {
            guard let scroll = enclosingScrollView, let document = scroll.documentView else { return }
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            NSAnimationContext.current.allowsImplicitAnimation = false
            let clip = scroll.contentView
            let target = document.isFlipped
                ? max(0, document.bounds.maxY - clip.bounds.height) : 0
            if abs(clip.bounds.origin.y - target) > 0.5 {
                clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: target))
                scroll.reflectScrolledClipView(clip)
            }
            NSAnimationContext.endGrouping()
        }

        func disconnect() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            transition = ActivityScrollTransition()
        }
        deinit { disconnect() }
    }
}
