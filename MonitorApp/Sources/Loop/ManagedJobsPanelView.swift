import AppKit
import Charts
import Foundation
import SwiftUI

// MARK: - Experiment Selection & Split Layout Contracts

/// Shared filtering and selection logic used by both the top floating RUNTIME drawer
/// (`ManagedJobsPanelView`) and the inline conversation card (`InlineExperimentCardView`).
enum ManagedExperimentSelection {
    static func normalizedRetryKey(_ job: ManagedJob) -> String {
        job.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func supersededRetryIDs(in jobs: [ManagedJob]) -> Set<String> {
        var latestIndexByKey: [String: Int] = [:]
        for (idx, job) in jobs.enumerated() {
            let key = normalizedRetryKey(job)
            if !key.isEmpty { latestIndexByKey[key] = idx }
        }
        var hidden: Set<String> = []
        for (idx, job) in jobs.enumerated() {
            guard job.status == .failed || job.status == .cancelled else { continue }
            let key = normalizedRetryKey(job)
            if let latest = latestIndexByKey[key], latest > idx {
                hidden.insert(job.jobRef)
            }
        }
        return hidden
    }

    static func canonicalJobs(from jobs: [ManagedJob]) -> [ManagedJob] {
        let hidden = supersededRetryIDs(in: jobs)
        let filtered = jobs.filter { !hidden.contains($0.jobRef) }
        let active = filtered.filter(\.isActive)
        let inactive = filtered.filter { !$0.isActive }
        return active + inactive
    }

    static func experimentJobs(from jobs: [ManagedJob]) -> [ManagedJob] {
        canonicalJobs(from: jobs).filter(\.isExperiment)
    }

    static func primaryExperiment(from experiments: [ManagedJob]) -> ManagedJob? {
        experiments.first(where: \.isActive) ?? experiments.last
    }

    static func resolveSelectedExperiment(
        from experiments: [ManagedJob],
        selectedRef: String?
    ) -> ManagedJob? {
        guard !experiments.isEmpty else { return nil }
        if let ref = selectedRef,
           let match = experiments.first(where: { $0.jobRef == ref }) {
            return match
        }
        return primaryExperiment(from: experiments)
    }

    static func resolveTopPanelExperiment(
        from experiments: [ManagedJob],
        selectedRef: String?,
        compactTelemetryOnly: Bool
    ) -> ManagedJob? {
        guard !experiments.isEmpty else { return nil }
        if compactTelemetryOnly {
            return primaryExperiment(from: experiments)
        }
        return resolveSelectedExperiment(from: experiments, selectedRef: selectedRef)
    }
}

/// Sections retained in the top floating RUNTIME drawer when `loop-exp` experiments exist.
enum ManagedJobsTopDrawerSection: String, Equatable, CaseIterable {
    case hostComputeTelemetry
    case opsDrawer
}

/// Sections rendered inline inside the conversation stream (`ActivityView`) for `loop-exp` runs.
enum InlineExperimentSection: String, Equatable, CaseIterable {
    case header
    case experimentSwitchRow
    case heroKPIs
    case armLatencyMatrix
    case parallelLanes
    case uninstrumentedFallback
    case equityAndAnomalies
    case timeWeightedProgress
    case verdictAndLogFooter
}

// MARK: - Managed jobs panel (Telemetry Drawer + Horizontal master bar)

/// Live view of a task's managed long-running jobs and first-class `loop-exp` telemetry.
///
/// - When first-class experiments (`job.isExperiment`) are present, the floating top drawer
///   stays compact and telemetry-focused (Experiment Selector Strip with `Ops · N`, header,
///   provenance/baseline deltas, `HostComputeTelemetryStrip`, and `TimeWeightedProgressBarView`),
///   while heavy lanes, matrices, KPI strips, equity curves, and verdicts render inline inside
///   `ActivityView` (`InlineExperimentCardView`) synced via `selectedExperimentRef`.
/// - Non-experiment short/misc `loop-job` tasks are tucked into a quiet `Ops · N` toggle pill
///   (and hidden completely at the pane level when a task has zero visible jobs).
struct ManagedJobsPanelView<TrailingControls: View>: View {
    let jobs: [ManagedJob]
    /// All conversation turns belonging to the current task page, used to compute
    /// cumulative task runtime across follow-up turns.
    let turns: [ObservedTask]
    /// Upper bound on the expanded drawer body height; defaults to `maxExpandedListHeight`
    /// and can be tightened dynamically by the hosting pane height.
    let maxExpandedHeight: CGFloat
    /// Optional host-side cancellation (`loop-job cancel --job <ref>`). `nil` hides
    /// the Stop control; the view stays a pure reader when no action is wired.
    var onCancel: (@MainActor (ManagedJob) async -> String?)?
    /// Optional host-side verdict annotation (`loop-exp note <ref> --verdict <V>`).
    /// Retained for source compatibility; verdict controls live on `InlineExperimentCardView`.
    var onAnnotateVerdict: (@MainActor (ManagedJob, String) async -> String?)?
    /// Optional shared experiment selection binding synchronized with `ActivityView`.
    private let externalSelectedExperimentRef: Binding<String?>?
    /// Optional concise task-level title displayed in the top RUNTIME master bar
    /// (e.g. `orion-microfm v0.2.1`) instead of repeating the sub-experiment name.
    let taskTitle: String?
    /// When `true`, the top RUNTIME drawer acts strictly as a live host telemetry monitor
    /// locked to the current primary experiment (`first(where: \.isActive) ?? last`), hides
    /// duplicate experiment selector pills, header/subtitle, ETA bar, and Stop buttons.
    let compactTelemetryOnly: Bool
    private let hasTrailingControls: Bool
    private let trailingControls: TrailingControls

    static var barHeight: CGFloat { 32 }
    static var cornerRadius: CGFloat { DS.Glass.cornerRadius }
    static var maxExpandedListHeight: CGFloat { 360 }
    static var maxTelemetryDrawerHeight: CGFloat { 260 }
    static var topExperimentDrawerSections: [ManagedJobsTopDrawerSection] {
        [.hostComputeTelemetry, .opsDrawer]
    }

    static func shouldShowExperimentSelectorStrip(
        compactTelemetryOnly: Bool,
        experimentCount: Int,
        opsCount: Int
    ) -> Bool {
        guard !compactTelemetryOnly else { return false }
        return experimentCount > 1 || opsCount > 0
    }

    static func shouldShowOpsToggleInMasterBar(
        compactTelemetryOnly: Bool,
        experimentCount: Int,
        opsCount: Int
    ) -> Bool {
        compactTelemetryOnly && experimentCount > 0 && opsCount > 0
    }

    static func shouldShowStopInRuntimeChrome(
        compactTelemetryOnly: Bool,
        hasCancelHandler: Bool,
        isPrimaryJobActive: Bool
    ) -> Bool {
        guard !compactTelemetryOnly else { return false }
        return hasCancelHandler && isPrimaryJobActive
    }

    /// Canonical telemetry pill order in the top RUNTIME master bar.
    static var masterBarTelemetryPillOrder: [String] {
        ["eta", "cpu", "memory", "disk_io"]
    }

    /// Hide CPU / Memory / Disk IO pills in the master bar while the drawer is expanded
    /// so they do not duplicate the 3 expanded system telemetry cards.
    static func shouldShowResourcePillsInMasterBar(expanded: Bool) -> Bool {
        !expanded
    }

    /// Canonical 3 system-resource telemetry cards inside the expanded RUNTIME drawer.
    static var hostComputeCardKinds: [String] {
        ["cpu", "memory", "disk_io"]
    }

    /// Extracts a crisp top-level task name for the RUNTIME bar from user prompts and thread titles.
    /// Example: `任务：orion-microfm v0.2.1「清零陈旧微批延迟...」` -> `orion-microfm v0.2.1`.
    static func compactRuntimeTitle(prompts: [String], fallbackTitle: String?) -> String? {
        // Prefer the latest turn that starts with an explicit task header (`任务：` / `Task:` / `目标：`).
        for prompt in prompts.reversed() {
            if let firstLine = firstNonEmptyLine(in: prompt),
               hasExplicitTaskPrefix(firstLine),
               let extracted = extractShortTitle(from: firstLine) {
                return extracted
            }
        }
        if let fallback = fallbackTitle.flatMap(firstNonEmptyLine(in:)),
           let extracted = extractShortTitle(from: fallback) {
            return extracted
        }
        for prompt in prompts {
            if let firstLine = firstNonEmptyLine(in: prompt),
               let extracted = extractShortTitle(from: firstLine) {
                return extracted
            }
        }
        return nil
    }

    private static func firstNonEmptyLine(in text: String) -> String? {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    private static func stripMarkdownDecorators(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("#") {
            s.removeFirst()
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("**") && s.hasSuffix("**") && s.count > 4 {
            s = String(s.dropFirst(2).dropLast(2))
        } else if s.hasPrefix("**") {
            s = String(s.dropFirst(2))
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func hasExplicitTaskPrefix(_ line: String) -> Bool {
        let cleaned = stripMarkdownDecorators(line)
        let lower = cleaned.lowercased()
        let prefixes = ["任务：", "任务:", "task：", "task:", "目标：", "目标:"]
        return prefixes.contains { lower.hasPrefix($0) }
    }

    private static func extractShortTitle(from rawLine: String) -> String? {
        var s = stripMarkdownDecorators(rawLine)
        let prefixes = ["任务：", "任务:", "Task：", "Task:", "TASK：", "TASK:", "task：", "task:", "目标：", "目标:"]
        for prefix in prefixes {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        let delimiters = ["「", "『", "（", "(", "：", ": ", " — ", " | ", "｜"]
        var bestCutoff: String.Index?
        for delim in delimiters {
            if let range = s.range(of: delim) {
                let candidate = String(s[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.count >= 2 {
                    if let current = bestCutoff {
                        if range.lowerBound < current { bestCutoff = range.lowerBound }
                    } else {
                        bestCutoff = range.lowerBound
                    }
                }
            }
        }
        if let cutoff = bestCutoff {
            s = String(s[..<cutoff]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        s = s.replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "*_ "))
        return s.isEmpty ? nil : s
    }

    static func resolvedTelemetryDrawerMaxHeight(
        paneMaxExpandedHeight: CGFloat,
        showOpsDrawer: Bool
    ) -> CGFloat {
        let clampedPane = max(140, paneMaxExpandedHeight)
        return showOpsDrawer ? clampedPane : min(clampedPane, maxTelemetryDrawerHeight)
    }

    @State private var expanded = false
    @State private var didAutoExpand = false
    @State private var localSelectedExperimentRef: String?
    @State private var showOpsDrawer = false
    @State private var showSupersededRetries = false
    @State private var expandedContentHeight: CGFloat = 0
    @State private var cancelTarget: ManagedJob?
    @State private var cancelling: Set<String> = []
    @State private var cancelError: String?
    @StateObject private var telemetryTracker = ExperimentTelemetryTracker()

    init(
        jobs: [ManagedJob],
        turns: [ObservedTask] = [],
        taskTitle: String? = nil,
        maxExpandedHeight: CGFloat = ManagedJobsPanelView<EmptyView>.maxExpandedListHeight,
        onCancel: (@MainActor (ManagedJob) async -> String?)? = nil,
        onAnnotateVerdict: (@MainActor (ManagedJob, String) async -> String?)? = nil,
        selectedExperimentRef: Binding<String?>? = nil,
        compactTelemetryOnly: Bool = false,
        @ViewBuilder trailingControls: () -> TrailingControls
    ) {
        self.jobs = jobs
        self.turns = turns
        self.taskTitle = taskTitle
        self.maxExpandedHeight = max(140, maxExpandedHeight)
        self.onCancel = onCancel
        self.onAnnotateVerdict = onAnnotateVerdict
        self.externalSelectedExperimentRef = selectedExperimentRef
        self.compactTelemetryOnly = compactTelemetryOnly
        self.hasTrailingControls = TrailingControls.self != EmptyView.self
        self.trailingControls = trailingControls()
    }

    /// Cumulative wall-clock running time across all turns on the current task page.
    /// Finished turns contribute their recorded duration; any active turn continues
    /// ticking live and accumulates as the agent resumes work.
    static func cumulativeTaskElapsedSeconds(turns: [ObservedTask], jobs: [ManagedJob] = [], now: Date = Date()) -> Int? {
        if !turns.isEmpty {
            var total = 0
            var hasAny = false
            for turn in turns {
                let stateUpper = turn.state.uppercased()
                let isTurnActive = stateUpper == "RUNNING"
                    || stateUpper == "QUEUED"
                    || turn.codexRunning
                    || turn.jobs.contains(where: \.isActive)
                if isTurnActive {
                    let startDate = turn.timestamps.startedAt.flatMap(TimestampParser.date(from:))
                        ?? turn.timestamps.createdAt.flatMap(TimestampParser.date(from:))
                    let liveElapsed = startDate.map { max(0, Int(now.timeIntervalSince($0).rounded())) }
                    let recorded = max(0, turn.elapsedSeconds ?? 0)
                    let value = max(recorded, liveElapsed ?? 0)
                    if liveElapsed != nil || turn.elapsedSeconds != nil {
                        total += value
                        hasAny = true
                    }
                } else if let recorded = turn.elapsedSeconds, recorded >= 0 {
                    total += recorded
                    hasAny = true
                } else if let start = (turn.timestamps.startedAt ?? turn.timestamps.createdAt).flatMap(TimestampParser.date(from:)),
                          let end = (turn.timestamps.completedAt ?? turn.timestamps.updatedAt).flatMap(TimestampParser.date(from:)) {
                    total += max(0, Int(end.timeIntervalSince(start).rounded()))
                    hasAny = true
                }
            }
            if hasAny { return total }
        }
        let jobSum = jobs.compactMap(\.elapsedSeconds).reduce(0, +)
        return jobSum > 0 ? jobSum : nil
    }

    private var isTaskActive: Bool {
        if !activeJobs.isEmpty { return true }
        return turns.contains { turn in
            let s = turn.state.uppercased()
            return s == "RUNNING" || s == "QUEUED" || turn.codexRunning
        }
    }

    /// Computes a bounded expanded body height from the hosting pane height.
    static func clampedExpandedHeight(forPaneHeight paneHeight: CGFloat) -> CGFloat {
        guard paneHeight > 0 else { return maxExpandedListHeight }
        return min(maxExpandedListHeight, max(160, floor(paneHeight * 0.48)))
    }

    /// Resolves the actual expanded job list height so short lists fit tightly
    /// without dead vertical space while long lists cap at `maxHeight` and scroll.
    static func resolvedExpandedHeight(
        contentHeight: CGFloat,
        jobCount: Int,
        maxHeight: CGFloat
    ) -> CGFloat {
        let cap = max(44, maxHeight)
        if contentHeight > 0 {
            return min(ceil(contentHeight), cap)
        }
        let rows = max(1, jobCount)
        let estimated = CGFloat(rows) * 34 + CGFloat(max(0, rows - 1)) * 6
        return min(estimated, cap)
    }

    private var supersededRetryIDs: Set<String> {
        ManagedExperimentSelection.supersededRetryIDs(in: jobs)
    }

    /// Canonical non-superseded jobs, preserving active jobs first.
    private var canonicalJobs: [ManagedJob] {
        ManagedExperimentSelection.canonicalJobs(from: jobs)
    }

    /// First-class strategy experiments (`loop-exp`).
    private var experimentJobs: [ManagedJob] {
        ManagedExperimentSelection.experimentJobs(from: jobs)
    }

    private var activeSelectedExperimentRef: String? {
        externalSelectedExperimentRef?.wrappedValue ?? localSelectedExperimentRef
    }

    private func setSelectedExperimentRef(_ ref: String?) {
        if let externalSelectedExperimentRef {
            externalSelectedExperimentRef.wrappedValue = ref
        } else {
            localSelectedExperimentRef = ref
        }
    }

    /// Significant non-experiment jobs (long-running data prep / training `loop-job`s).
    private var significantOpsJobs: [ManagedJob] {
        canonicalJobs.filter { !$0.isExperiment && $0.shouldDisplayInPanel }
    }

    /// Short-lived or utility/build/diagnostic `loop-job`s tucked out of sight.
    private var hiddenMiscJobs: [ManagedJob] {
        canonicalJobs.filter { !$0.isExperiment && !$0.shouldDisplayInPanel }
    }

    /// All non-experiment ops jobs (significant + hidden misc) available behind the `Ops · N` toggle.
    private var allOpsJobs: [ManagedJob] {
        significantOpsJobs + hiddenMiscJobs
    }

    /// Primary jobs displayed by the panel (experiments take priority; otherwise significant ops jobs).
    private var displayJobs: [ManagedJob] {
        if !experimentJobs.isEmpty { return experimentJobs }
        if !significantOpsJobs.isEmpty { return significantOpsJobs }
        return canonicalJobs
    }

    private var supersededJobs: [ManagedJob] {
        let hidden = supersededRetryIDs
        return jobs.filter { hidden.contains($0.jobRef) }
    }

    private var activeJobs: [ManagedJob] { displayJobs.filter(\.isActive) }
    private var completedJobs: [ManagedJob] { displayJobs.filter { $0.status == .completed } }
    private var failedJobs: [ManagedJob] { displayJobs.filter { $0.status == .failed } }

    /// Experiment shown in the RUNTIME drawer.
    /// In `compactTelemetryOnly` mode this locks to the current primary experiment
    /// (`first(where: \.isActive) ?? last`) instead of tracking inline card selection.
    private var selectedExperiment: ManagedJob? {
        ManagedExperimentSelection.resolveTopPanelExperiment(
            from: experimentJobs,
            selectedRef: activeSelectedExperimentRef,
            compactTelemetryOnly: compactTelemetryOnly
        )
    }

    private var primaryJob: ManagedJob? {
        selectedExperiment ?? activeJobs.first ?? displayJobs.first
    }

    /// Overall progress fraction across canonical jobs (time-weighted when active, fallback to count).
    private var overallFraction: Double? {
        if let exp = selectedExperiment { return exp.timeWeightedProgressFraction }
        if displayJobs.count == 1 { return displayJobs[0].timeWeightedProgressFraction }
        guard !displayJobs.isEmpty else { return nil }
        let total = displayJobs.reduce(0.0) { acc, job in
            if job.status == .completed { return acc + 1.0 }
            return acc + (job.timeWeightedProgressFraction ?? 0.0)
        }
        return min(1.0, max(0.0, total / Double(displayJobs.count)))
    }

    private var overallProgressLabel: String {
        if displayJobs.count == 1, let job = displayJobs.first {
            if let text = job.progressText { return text }
            return job.isActive ? "Running…" : job.status.label
        }
        let done = completedJobs.count
        var parts = ["\(done)/\(displayJobs.count) jobs"]
        if !activeJobs.isEmpty { parts.append("\(activeJobs.count) running") }
        if !failedJobs.isEmpty { parts.append("\(failedJobs.count) failed") }
        if let f = overallFraction { parts.append("\(Int((f * 100).rounded()))%") }
        return parts.joined(separator: " · ")
    }

    private var totalCpuText: String? {
        let sum = activeJobs.compactMap(\.cpuPct).reduce(0, +)
        guard sum > 0 else { return nil }
        return sum >= 100 ? String(format: "%.1fc", sum / 100.0) : String(format: "%.0f%%", sum)
    }

    private var totalRssText: String? {
        let sum = activeJobs.compactMap(\.rssBytes).reduce(0, +)
        guard sum > 0 else { return nil }
        return ManagedJob.formatBytes(sum)
    }

    private var totalDiskIoText: String? {
        let values = activeJobs.compactMap(\.effectiveDiskIoBps)
        if !values.isEmpty {
            return ManagedJob.formatBytesPerSecond(values.reduce(0, +))
        }
        if !activeJobs.isEmpty && (totalCpuText != nil || totalRssText != nil) {
            return "—"
        }
        return nil
    }

    private var aggregateEtaText: String? {
        guard !activeJobs.isEmpty else { return nil }
        let etas = activeJobs.compactMap { telemetryTracker.smoothedEtaSeconds(for: $0) ?? $0.effectiveEtaSeconds }
        guard let maxEta = etas.max() else { return nil }
        return "ETA ~\(ManagedJob.formatElapsed(maxEta))"
    }

    private var masterTitle: String {
        if let customTitle = taskTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !customTitle.isEmpty {
            return customTitle
        }
        if let derived = Self.compactRuntimeTitle(
            prompts: [],
            fallbackTitle: turns.first?.title ?? turns.last?.title
        ) {
            return derived
        }
        if let exp = selectedExperiment {
            if !compactTelemetryOnly && experimentJobs.count > 1 {
                return "\(exp.name) (\(experimentJobs.count))"
            }
            return exp.name
        }
        if displayJobs.count == 1, let job = displayJobs.first { return job.name }
        if !activeJobs.isEmpty { return "\(activeJobs.count) running · \(displayJobs.count) jobs" }
        if !failedJobs.isEmpty { return "\(failedJobs.count) failed · \(displayJobs.count) jobs" }
        return "\(displayJobs.count) jobs completed"
    }

    private var masterStatus: ManagedJobStatus {
        if let exp = selectedExperiment { return exp.status }
        if !activeJobs.isEmpty { return .running }
        if !failedJobs.isEmpty { return .failed }
        if let first = displayJobs.first { return first.status }
        return .unknown
    }

    /// Headline KPI pill shown in the collapsed 32pt bar when an experiment has metrics.
    private var masterHeadlineKPI: ManagedJobHeroKPI? {
        selectedExperiment?.heroKPIs.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            masterBar

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    Divider()
                        .overlay(DS.Palette.divider.opacity(0.85))

                    if !experimentJobs.isEmpty {
                        experimentBoardContainer
                    } else {
                        if displayJobs.count > 1 {
                            expandedSummaryRow
                        }
                        expandedJobsContainer
                    }

                    if let cancelError {
                        cancelErrorRow(cancelError)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .move(edge: .top)),
                    removal: .opacity
                ))
            } else if let cancelError {
                cancelErrorRow(cancelError)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .loopGlassSurface(cornerRadius: Self.cornerRadius, elevated: expanded)
        .onAppear {
            telemetryTracker.record(jobs: jobs)
            if !didAutoExpand && !experimentJobs.isEmpty {
                didAutoExpand = true
                expanded = true
            }
        }
        .onChange(of: jobs) { _, latestJobs in
            telemetryTracker.record(jobs: latestJobs)
        }
        .onChange(of: experimentJobs.map(\.jobRef)) { _, refs in
            if !didAutoExpand && !refs.isEmpty {
                didAutoExpand = true
                expanded = true
            }
            if !compactTelemetryOnly, let current = activeSelectedExperimentRef, !refs.contains(current) {
                setSelectedExperimentRef(nil)
            }
        }
        .alert("Stop job?",
               isPresented: Binding(get: { cancelTarget != nil },
                                    set: { if !$0 { cancelTarget = nil } }),
               presenting: cancelTarget) { job in
            Button("Stop Job", role: .destructive) { stop(job) }
            Button("Cancel", role: .cancel) { cancelTarget = nil }
        } message: { job in
            Text("Send SIGTERM/SIGKILL to “\(job.name)” (\(job.jobRef)) on the task host? "
                 + "The agent resumes once the job is cancelled.")
        }
    }

    // MARK: - Experiment Telemetry Drawer (Compact top surface)

    private var experimentBoardMaxHeight: CGFloat {
        Self.resolvedTelemetryDrawerMaxHeight(
            paneMaxExpandedHeight: maxExpandedHeight,
            showOpsDrawer: showOpsDrawer
        )
    }

    private var resolvedExperimentBoardHeight: CGFloat {
        Self.resolvedExpandedHeight(
            contentHeight: expandedContentHeight,
            jobCount: max(2, experimentJobs.count),
            maxHeight: experimentBoardMaxHeight
        )
    }

    private var experimentBoardNeedsScroll: Bool {
        expandedContentHeight > experimentBoardMaxHeight + 1
    }

    @ViewBuilder
    private var experimentBoardContainer: some View {
        ScrollView(.vertical, showsIndicators: experimentBoardNeedsScroll) {
            VStack(alignment: .leading, spacing: 8) {
                if Self.shouldShowExperimentSelectorStrip(
                    compactTelemetryOnly: compactTelemetryOnly,
                    experimentCount: experimentJobs.count,
                    opsCount: allOpsJobs.count
                ) {
                    experimentSelectorStrip
                }

                if let exp = selectedExperiment {
                    ExperimentTelemetryCardView(
                        job: exp,
                        samples: telemetryTracker.samples(for: exp.jobRef),
                        smoothedEtaSeconds: telemetryTracker.smoothedEtaSeconds(for: exp),
                        isCancelling: cancelling.contains(exp.jobRef),
                        compactTelemetryOnly: compactTelemetryOnly,
                        onStop: Self.shouldShowStopInRuntimeChrome(
                            compactTelemetryOnly: compactTelemetryOnly,
                            hasCancelHandler: onCancel != nil,
                            isPrimaryJobActive: exp.isActive
                        ) ? { cancelTarget = exp } : nil
                    )
                }

                if showOpsDrawer && !allOpsJobs.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            Text("BACKGROUND OPS (\(allOpsJobs.count))")
                                .font(DS.Font.mono(8.5, weight: .semibold))
                                .tracking(0.7)
                                .foregroundStyle(DS.Palette.textTertiary)
                            Spacer(minLength: 0)
                        }
                        ForEach(allOpsJobs) { job in
                            ManagedJobDetailCardView(
                                job: job,
                                isCancelling: cancelling.contains(job.jobRef),
                                onStop: (onCancel != nil && job.isActive) ? { cancelTarget = job } : nil
                            )
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.trailing, experimentBoardNeedsScroll ? 4 : 0)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .onGeometryChange(for: CGFloat.self) { proxy in
                ceil(proxy.size.height)
            } action: { newHeight in
                if newHeight > 0, abs(expandedContentHeight - newHeight) > 0.5 {
                    expandedContentHeight = newHeight
                }
            }
        }
        .scrollDisabled(!experimentBoardNeedsScroll)
        .frame(height: resolvedExperimentBoardHeight, alignment: .top)
        .onChange(of: expanded) { _, isExpanded in
            if !isExpanded { expandedContentHeight = 0 }
        }
    }

    private var experimentSelectorStrip: some View {
        HStack(spacing: 6) {
            if experimentJobs.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(experimentJobs) { exp in
                            let isSelected = exp.jobRef == selectedExperiment?.jobRef
                            Button {
                                withAnimation(.snappy(duration: 0.18)) {
                                    setSelectedExperimentRef(exp.jobRef)
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    if exp.isActive {
                                        LayerSpinner(color: DS.Palette.running)
                                            .frame(width: 8, height: 8)
                                    } else {
                                        Circle()
                                            .fill(exp.status.color)
                                            .frame(width: 5.5, height: 5.5)
                                    }
                                    Text(exp.name)
                                        .font(DS.Font.mono(9.5, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(isSelected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                                        .lineLimit(1)
                                    if let firstKpi = exp.heroKPIs.first {
                                        Text(firstKpi.value)
                                            .font(DS.Font.mono(8.5, weight: .medium))
                                            .monospacedDigit()
                                            .foregroundStyle(kpiPolarityColor(firstKpi.polarity))
                                    } else if let elapsed = exp.elapsedText {
                                        Text(elapsed)
                                            .font(DS.Font.mono(8.5))
                                            .monospacedDigit()
                                            .foregroundStyle(DS.Palette.textTertiary)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isSelected ? DS.Palette.surfaceSecondary : Color.clear)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(
                                            isSelected ? DS.Palette.accent.opacity(0.45) : DS.Palette.border.opacity(0.6),
                                            lineWidth: 0.8
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                        }
                    }
                }
            } else {
                Spacer(minLength: 0)
            }

            if !allOpsJobs.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        showOpsDrawer.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "terminal")
                            .font(.system(size: 8))
                        Text("Ops · \(allOpsJobs.count)")
                            .font(DS.Font.mono(8.5, weight: .medium))
                            .monospacedDigit()
                    }
                    .foregroundStyle(showOpsDrawer ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule()
                            .fill(showOpsDrawer ? DS.Palette.surfaceSecondary : Color.primary.opacity(0.05))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(DS.Palette.border.opacity(0.65), lineWidth: 0.6)
                    )
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("展开或收起非实验后台任务")
            }
        }
    }

    private func cancelErrorRow(_ message: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
            Text(message)
                .font(DS.Font.meta)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button {
                self.cancelError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("Dismiss")
        }
        .foregroundStyle(DS.Palette.error)
    }

    private var expandedSummaryRow: some View {
        HStack(spacing: 8) {
            SegmentedProgressTrack(
                fraction: overallFraction,
                isActive: !activeJobs.isEmpty,
                isFailed: !failedJobs.isEmpty && activeJobs.isEmpty,
                lanes: primaryJob?.progressLanes ?? []
            )
            .frame(height: 5)

            Text(overallProgressLabel)
                .font(DS.Font.mono(9.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 2)
    }

    private var resolvedExpandedListHeight: CGFloat {
        Self.resolvedExpandedHeight(
            contentHeight: expandedContentHeight,
            jobCount: displayJobs.count,
            maxHeight: maxExpandedHeight
        )
    }

    private var expandedNeedsScroll: Bool {
        expandedContentHeight > maxExpandedHeight + 1
    }

    @ViewBuilder
    private var expandedJobsContainer: some View {
        ScrollView(.vertical, showsIndicators: expandedNeedsScroll) {
            VStack(alignment: .leading, spacing: 6) {
                expandedJobsRows
            }
            .padding(.trailing, expandedNeedsScroll ? 4 : 0)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .onGeometryChange(for: CGFloat.self) { proxy in
                ceil(proxy.size.height)
            } action: { newHeight in
                if newHeight > 0, abs(expandedContentHeight - newHeight) > 0.5 {
                    expandedContentHeight = newHeight
                }
            }
        }
        .scrollDisabled(!expandedNeedsScroll)
        .frame(height: resolvedExpandedListHeight, alignment: .top)
        .onChange(of: expanded) { _, isExpanded in
            if !isExpanded { expandedContentHeight = 0 }
        }
    }

    @ViewBuilder
    private var expandedJobsRows: some View {
        ForEach(displayJobs) { job in
            ManagedJobDetailCardView(
                job: job,
                isCancelling: cancelling.contains(job.jobRef),
                onStop: (onCancel != nil && job.isActive) ? { cancelTarget = job } : nil
            )
        }

        if !supersededJobs.isEmpty {
            Button {
                withAnimation(.easeInOut(duration: 0.14)) {
                    showSupersededRetries.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .rotationEffect(.degrees(showSupersededRetries ? 90 : 0))
                    Text("历史重试记录 (\(supersededJobs.count))")
                        .font(DS.Font.micro)
                }
                .foregroundStyle(DS.Palette.textTertiary)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .padding(.top, 2)

            if showSupersededRetries {
                ForEach(supersededJobs) { job in
                    ManagedJobDetailCardView(
                        job: job,
                        isCancelling: false,
                        onStop: nil
                    )
                    .opacity(0.72)
                }
            }
        }
    }

    // MARK: - Single-Line Glass Master Bar (32pt, flush with floating control buttons)

    private var masterBar: some View {
        HStack(spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    expanded.toggle()
                }
            } label: {
                ViewThatFits(in: .horizontal) {
                    masterBarContent(showTelemetry: true, showFullTelemetry: true)
                    masterBarContent(showTelemetry: true, showFullTelemetry: false)
                    masterBarContent(showTelemetry: false, showFullTelemetry: false)
                }
                .padding(.leading, 11)
                .padding(.trailing, hasTrailingControls ? 8 : 11)
                .frame(maxWidth: .infinity, minHeight: Self.barHeight, maxHeight: Self.barHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help(expanded ? "收起实验看板" : "展开实验看板")

            if Self.shouldShowOpsToggleInMasterBar(
                compactTelemetryOnly: compactTelemetryOnly,
                experimentCount: experimentJobs.count,
                opsCount: allOpsJobs.count
            ) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        if !expanded {
                            expanded = true
                            showOpsDrawer = true
                        } else {
                            showOpsDrawer.toggle()
                        }
                    }
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "terminal")
                            .font(.system(size: 8))
                        Text("Ops · \(allOpsJobs.count)")
                            .font(DS.Font.mono(8.5, weight: .medium))
                            .monospacedDigit()
                    }
                    .foregroundStyle(showOpsDrawer && expanded ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                    .padding(.horizontal, 6.5)
                    .frame(height: 19)
                    .background(
                        Capsule()
                            .fill(showOpsDrawer && expanded ? DS.Palette.surfaceSecondary : Color.primary.opacity(0.05))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(DS.Palette.border.opacity(0.65), lineWidth: 0.6)
                    )
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("展开或收起非实验后台任务")
                .padding(.trailing, hasTrailingControls ? 6 : 8)
            }

            if Self.shouldShowStopInRuntimeChrome(
                compactTelemetryOnly: compactTelemetryOnly,
                hasCancelHandler: onCancel != nil,
                isPrimaryJobActive: primaryJob?.isActive == true
            ), let job = primaryJob {
                stopButton(job: job, action: { cancelTarget = job })
                    .padding(.trailing, hasTrailingControls ? 6 : 8)
            }

            if hasTrailingControls {
                Rectangle()
                    .fill(Color.primary.opacity(0.14))
                    .frame(width: 1, height: 16)

                HStack(spacing: 2) {
                    trailingControls
                }
                .padding(.leading, 4)
                .padding(.trailing, 3)
            }
        }
        .frame(height: Self.barHeight)
    }

    private func masterBarContent(showTelemetry: Bool, showFullTelemetry: Bool) -> some View {
        HStack(spacing: 7) {
            if masterStatus.isActive {
                LayerSpinner(color: DS.Palette.running)
                    .frame(width: 11, height: 11)
            } else {
                StatusGlyphView(glyph: masterStatus.glyph, color: masterStatus.color, size: 10)
            }

            if !experimentJobs.isEmpty {
                Text("EXP")
                    .font(DS.Font.mono(8.5, weight: .bold))
                    .tracking(0.5)
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.accent.opacity(0.14)))
                    .fixedSize()
            }

            Text(masterTitle)
                .interfaceFont(size: 12, weight: .medium)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(2)

            if showTelemetry {
                if let kpi = masterHeadlineKPI, !masterStatus.isActive {
                    Text(kpi.value)
                        .font(DS.Font.mono(9.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(kpiPolarityColor(kpi.polarity))
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(kpiPolarityColor(kpi.polarity).opacity(0.12)))
                        .fixedSize()
                }
                if let eta = aggregateEtaText {
                    pillBadge(eta, icon: "hourglass", accent: DS.Palette.running)
                }
                if Self.shouldShowResourcePillsInMasterBar(expanded: expanded) {
                    if let cpu = totalCpuText {
                        pillBadge(cpu, icon: "cpu")
                    }
                    if let rss = totalRssText {
                        pillBadge(rss, icon: "memorychip")
                    }
                    if let diskIo = totalDiskIoText {
                        pillBadge(diskIo, icon: "internaldrive")
                    }
                }
            }

            Spacer(minLength: 4)

            if showFullTelemetry, let gate = primaryJob?.advisoryGate {
                advisoryGatePill(gate)
            }
            if showTelemetry, let anomalies = primaryJob?.anomalies, !anomalies.isEmpty {
                pillBadge("\(anomalies.count)", icon: "exclamationmark.triangle.fill", accent: DS.Palette.warning)
            }

            if displayJobs.count == 1, let job = primaryJob, job.isTerminal, let exit = job.exitCode, exit != 0 {
                Text("exit \(exit)")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.error)
                    .fixedSize()
            }

            cumulativeElapsedLabel

            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(DS.Palette.textSecondary)
                .rotationEffect(.degrees(expanded ? 180 : 0))
        }
    }

    @ViewBuilder
    private var cumulativeElapsedLabel: some View {
        if isTaskActive {
            SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { context in
                if let seconds = Self.cumulativeTaskElapsedSeconds(turns: turns, jobs: displayJobs, now: context.date) {
                    elapsedReadout(seconds)
                }
            }
        } else if let seconds = Self.cumulativeTaskElapsedSeconds(turns: turns, jobs: displayJobs) {
            elapsedReadout(seconds)
        }
    }

    private func elapsedReadout(_ seconds: Int) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: "clock")
                .font(.system(size: 8.5))
            Text(ManagedJob.formatElapsed(seconds))
                .font(DS.Font.mono(9.5, weight: .medium))
                .monospacedDigit()
        }
        .foregroundStyle(DS.Palette.textSecondary)
        .fixedSize()
        .help("当前任务累计运行时间")
    }

    private func pillBadge(_ text: String, icon: String, accent: Color? = nil) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 8))
            Text(text)
                .font(DS.Font.mono(9))
                .monospacedDigit()
        }
        .foregroundStyle(accent ?? DS.Palette.textSecondary)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Capsule()
            .fill((accent ?? Color.primary).opacity(accent != nil ? 0.10 : 0.045)))
        .fixedSize()
    }

    private func stopButton(job: ManagedJob, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "stop.circle")
                    .font(.system(size: 9.5))
                Text("Stop")
                    .font(DS.Font.mono(9, weight: .medium))
            }
            .foregroundStyle(DS.Palette.error)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(Capsule()
                .fill(DS.Palette.error.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(cancelling.contains(job.jobRef))
        .opacity(cancelling.contains(job.jobRef) ? 0.55 : 1)
        .help("Run loop-job cancel --job \(job.jobRef)")
    }

    private func stop(_ job: ManagedJob) {
        guard let onCancel else { return }
        cancelError = nil
        cancelling.insert(job.jobRef)
        Task { @MainActor in
            let message = await onCancel(job)
            cancelling.remove(job.jobRef)
            cancelError = message
        }
    }
}

extension ManagedJobsPanelView where TrailingControls == EmptyView {
    init(
        jobs: [ManagedJob],
        turns: [ObservedTask] = [],
        taskTitle: String? = nil,
        maxExpandedHeight: CGFloat = ManagedJobsPanelView<EmptyView>.maxExpandedListHeight,
        onCancel: (@MainActor (ManagedJob) async -> String?)? = nil,
        onAnnotateVerdict: (@MainActor (ManagedJob, String) async -> String?)? = nil,
        selectedExperimentRef: Binding<String?>? = nil,
        compactTelemetryOnly: Bool = false
    ) {
        self.init(
            jobs: jobs,
            turns: turns,
            taskTitle: taskTitle,
            maxExpandedHeight: maxExpandedHeight,
            onCancel: onCancel,
            onAnnotateVerdict: onAnnotateVerdict,
            selectedExperimentRef: selectedExperimentRef,
            compactTelemetryOnly: compactTelemetryOnly
        ) {
            EmptyView()
        }
    }
}

// MARK: - Compact Top Telemetry Card (RUNTIME Floating Drawer)

private struct ExperimentTelemetryCardView: View {
    let job: ManagedJob
    let samples: [ExperimentTelemetrySample]
    let smoothedEtaSeconds: Int?
    let isCancelling: Bool
    var compactTelemetryOnly: Bool = false
    let onStop: (() -> Void)?

    private var status: ManagedJobStatus { job.status }
    private var shouldShowComputeStrip: Bool {
        job.isActive || job.cpuPct != nil || job.rssBytes != nil || !samples.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !compactTelemetryOnly {
                boardHeader

                if job.fingerprint != nil || !job.baselineDeltas.isEmpty {
                    provenanceStrip
                }
            }

            if shouldShowComputeStrip {
                HostComputeTelemetryStrip(
                    job: job,
                    samples: samples,
                    smoothedEtaSeconds: smoothedEtaSeconds
                )
            }

            if !compactTelemetryOnly && job.isActive {
                TimeWeightedProgressBarView(
                    job: job,
                    smoothedEtaSeconds: smoothedEtaSeconds
                )
            }
        }
        .padding(.horizontal, compactTelemetryOnly ? 2 : 11)
        .padding(.vertical, compactTelemetryOnly ? 2 : 9)
        .background(
            Group {
                if !compactTelemetryOnly {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(DS.Palette.surface.opacity(0.92))
                }
            }
        )
        .overlay(
            Group {
                if !compactTelemetryOnly {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(DS.Palette.border.opacity(0.85), lineWidth: 0.8)
                }
            }
        )
    }

    // MARK: Board Header

    private var boardHeader: some View {
        HStack(spacing: 7) {
            if status.isActive {
                LayerSpinner(color: DS.Palette.running)
                    .frame(width: 10, height: 10)
            } else {
                StatusGlyphView(glyph: status.glyph, color: status.color, size: 9.5)
            }

            Text(job.name)
                .font(DS.Font.bodyEmphasis)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)

            if let gate = job.advisoryGate {
                advisoryGatePill(gate)
            }

            Spacer(minLength: 6)

            HStack(spacing: 8) {
                if let elapsed = job.elapsedText {
                    metaLabel(elapsed, icon: "clock")
                }
                if let eta = job.etaText {
                    metaLabel(eta, icon: "hourglass")
                }
                if status.isActive, let workers = job.workersText {
                    metaLabel(workers, icon: "square.grid.2x2")
                }
                if status.isActive, let cpu = job.cpuText {
                    metaLabel(cpu, icon: "cpu")
                }
                if status.isTerminal, let exit = job.exitCode, exit != 0 {
                    Text("exit \(exit)")
                        .font(DS.Font.mono(9, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.error)
                }

                if let onStop {
                    Button(action: onStop) {
                        HStack(spacing: 3) {
                            Image(systemName: "stop.circle").font(.system(size: 9))
                            Text("Stop").font(DS.Font.mono(8.5, weight: .medium))
                        }
                        .foregroundStyle(DS.Palette.error)
                        .padding(.horizontal, 6)
                        .frame(height: 19)
                        .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.error.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .disabled(isCancelling)
                    .opacity(isCancelling ? 0.55 : 1)
                }
            }
        }
    }

    private func metaLabel(_ text: String, icon: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 8))
            Text(text).font(DS.Font.mono(9)).monospacedDigit()
        }
        .foregroundStyle(DS.Palette.textTertiary)
    }

    // MARK: Provenance + Baseline Deltas

    private var provenanceStrip: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let fp = job.fingerprint {
                HStack(spacing: 6) {
                    if let tag = fp.tag {
                        Text("#\(tag)")
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.accent)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.accent.opacity(0.10)))
                    }
                    if let sha = fp.shortSha {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 8))
                            Text(fp.branch.map { "\($0)@\(sha)" } ?? sha)
                                .font(DS.Font.mono(8.5, weight: .medium))
                        }
                        .foregroundStyle(fp.dirty ? DS.Palette.warning : DS.Palette.textSecondary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                    }
                    if let hyp = fp.hypothesis {
                        Text(hyp)
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(hyp)
                    }
                    Spacer(minLength: 0)
                }
            }

            if !job.baselineDeltas.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("VS BASELINE")
                            .font(DS.Font.mono(8, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(DS.Palette.textTertiary)
                        ForEach(job.baselineDeltas) { item in
                            let color = item.isImprovement ? DS.Palette.success : DS.Palette.error
                            HStack(spacing: 3) {
                                Text(item.metric)
                                    .font(DS.Font.mono(8))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                Text(item.formattedDelta)
                                    .font(DS.Font.mono(8.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(color)
                            }
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.08)))
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Inline Conversation Experiment Card (Full-width Matrix, Lanes, KPI, Equity, Verdict)

/// Renders `loop-exp` experiment visualizations inline inside `ActivityView` at the exact
/// conversation reading width (`contentWidth`), synchronized with `ManagedJobsPanelView`
/// through `selectedExperimentRef`.
struct InlineExperimentCardView: View {
    let experiments: [ManagedJob]
    @Binding var selectedExperimentRef: String?
    let contentWidth: CGFloat
    var onCancel: (@MainActor (ManagedJob) async -> String?)? = nil
    var onAnnotateVerdict: (@MainActor (ManagedJob, String) async -> String?)? = nil

    static let sections: [InlineExperimentSection] = InlineExperimentSection.allCases

    /// Minimum horizontal width required to render `ARM × LATENCY MATRIX` without horizontal scrolling:
    /// 18pt row padding + 160pt ARM + N * 84pt latency + 56pt FILLS + 68pt GATE + (N + 2) * 8pt spacing.
    static func matrixMinimumWidth(latencyCount: Int) -> CGFloat {
        318 + CGFloat(max(0, latencyCount)) * 92
    }

    static func shouldUseHorizontalScrollForMatrix(latencyCount: Int, availableWidth: CGFloat) -> Bool {
        if latencyCount > 4 { return true }
        return availableWidth < matrixMinimumWidth(latencyCount: latencyCount)
    }

    static func heroKPIColumnCount(itemCount: Int, availableWidth: CGFloat) -> Int {
        guard itemCount > 0 else { return 1 }
        if availableWidth >= 560 && itemCount <= 6 {
            return itemCount
        }
        return min(itemCount, max(2, Int(floor(availableWidth / 132))))
    }

    @State private var sortLatency: String?
    @State private var sortAscending = false
    @State private var logOpen = false
    @State private var submittingVerdict: String?
    @State private var recordedVerdict: String?
    @State private var verdictError: String?
    @State private var cancelTarget: ManagedJob?
    @State private var cancelling: Set<String> = []
    @State private var cancelError: String?
    @StateObject private var telemetryTracker = ExperimentTelemetryTracker()

    static func usesStabilizedMultiTabHeight(experimentCount: Int) -> Bool {
        experimentCount > 1
    }

    private var selectedJob: ManagedJob? {
        ManagedExperimentSelection.resolveSelectedExperiment(
            from: experiments,
            selectedRef: selectedExperimentRef
        )
    }

    private var innerWidth: CGFloat {
        max(140, contentWidth - 22)
    }

    var body: some View {
        if let job = selectedJob {
            cardContent(for: job)
                .frame(width: contentWidth, alignment: .leading)
                .onAppear {
                    telemetryTracker.record(jobs: experiments)
                }
                .onChange(of: experiments) { _, latest in
                    telemetryTracker.record(jobs: latest)
                }
                .onChange(of: job.jobRef) { _, _ in
                    sortLatency = nil
                    sortAscending = false
                    logOpen = false
                    verdictError = nil
                    recordedVerdict = nil
                    cancelError = nil
                }
                .alert("Stop job?",
                       isPresented: Binding(get: { cancelTarget != nil },
                                            set: { if !$0 { cancelTarget = nil } }),
                       presenting: cancelTarget) { target in
                    Button("Stop Job", role: .destructive) { stop(target) }
                    Button("Cancel", role: .cancel) { cancelTarget = nil }
                } message: { target in
                    Text("Send SIGTERM/SIGKILL to “\(target.name)” (\(target.jobRef)) on the task host? "
                         + "The agent resumes once the job is cancelled.")
                }
        }
    }

    private func cardContent(for job: ManagedJob) -> some View {
        let hasLogTail = !job.logTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 10) {
            inlineHeader(for: job)

            if experiments.count > 1 {
                inlineExperimentSwitchPills(selectedRef: job.jobRef)
            }

            if Self.usesStabilizedMultiTabHeight(experimentCount: experiments.count) {
                ZStack(alignment: .topLeading) {
                    ForEach(experiments) { candidate in
                        tabBodyContent(for: candidate, isSizingProxy: true)
                            .hidden()
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    tabBodyContent(for: job, isSizingProxy: false)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            } else {
                tabBodyContent(for: job, isSizingProxy: false)
            }

            if logOpen && hasLogTail {
                ManagedJobLogTailView(logPath: job.logPath, logTail: job.logTail)
            }

            if let errorMessage = verdictError ?? cancelError {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                    Text(errorMessage)
                        .font(DS.Font.mono(8.5))
                        .lineLimit(2)
                }
                .foregroundStyle(DS.Palette.error)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DS.Palette.surface.opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DS.Palette.border.opacity(0.85), lineWidth: 0.8)
        )
    }

    private func tabBodyContent(for job: ManagedJob, isSizingProxy: Bool) -> some View {
        let heroKPIs = job.heroKPIs
        let matrix = job.armLatencyMatrix
        let isUninstrumented = heroKPIs.isEmpty && job.progressLanes.isEmpty && job.equityCurve.isEmpty
        let hasLogTail = !job.logTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let showFooter = !job.expectedArtifacts.isEmpty || hasLogTail || (onAnnotateVerdict != nil && job.isTerminal)

        return VStack(alignment: .leading, spacing: 10) {
            if !heroKPIs.isEmpty {
                heroKPIStrip(heroKPIs)
            }

            if let matrix {
                armLatencyMatrixSection(matrix)
            } else if !job.laneGroups.isEmpty {
                ManagedJobParallelSectionView(job: job, availableWidth: innerWidth)
            } else if isUninstrumented {
                uninstrumentedFallbackSection(for: job)
            }

            if !job.equityCurve.isEmpty || !job.anomalies.isEmpty {
                if isSizingProxy {
                    staticEquityAndAnomaliesSizingProxy(for: job)
                } else {
                    ManagedJobEquityAndAnomaliesView(job: job)
                }
            }

            if job.isActive {
                if isSizingProxy {
                    staticTimeWeightedProgressSizingProxy
                } else {
                    TimeWeightedProgressBarView(
                        job: job,
                        smoothedEtaSeconds: telemetryTracker.smoothedEtaSeconds(for: job)
                    )
                }
            }

            if showFooter {
                bottomFooterBar(for: job, hasLogTail: hasLogTail)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var staticTimeWeightedProgressSizingProxy: some View {
        VStack(alignment: .leading, spacing: 5) {
            Capsule()
                .fill(Color.clear)
                .frame(height: 8)
            Text("按时间预估 0%")
                .font(DS.Font.mono(9, weight: .bold))
                .lineLimit(1)
        }
    }

    private func staticEquityAndAnomaliesSizingProxy(for job: ManagedJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !job.equityCurve.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("EQUITY CURVE")
                        .font(DS.Font.mono(8.5, weight: .semibold))
                    Color.clear
                        .frame(height: 58)
                        .padding(.vertical, 4)
                }
            }
            if !job.anomalies.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("PROCESS ANOMALIES")
                        .font(DS.Font.mono(8.5, weight: .semibold))
                    Text("placeholder")
                        .font(DS.Font.mono(8.5, weight: .medium))
                        .padding(.vertical, 3)
                }
            }
        }
    }

    // MARK: Primary Experiment Title Row

    private func inlineHeader(for job: ManagedJob) -> some View {
        let status = job.status
        return HStack(spacing: 8) {
            if status.isActive {
                LayerSpinner(color: DS.Palette.running)
                    .frame(width: 11, height: 11)
            } else {
                StatusGlyphView(glyph: status.glyph, color: status.color, size: 10.5)
            }

            Text(job.name)
                .interfaceFont(size: 15, weight: .semibold)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            if let gate = job.advisoryGate {
                advisoryGatePill(gate)
                    .fixedSize()
            }

            Spacer(minLength: 6)

            HStack(spacing: 7) {
                if let elapsed = job.elapsedText {
                    HStack(spacing: 3) {
                        Image(systemName: "clock")
                            .font(.system(size: 8))
                        Text(elapsed)
                            .font(DS.Font.mono(9))
                            .monospacedDigit()
                    }
                    .foregroundStyle(DS.Palette.textTertiary)
                    .fixedSize()
                }

                if status.isTerminal, let exit = job.exitCode, exit != 0 {
                    Text("exit \(exit)")
                        .font(DS.Font.mono(9, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.error)
                        .fixedSize()
                }

                if onCancel != nil && job.isActive {
                    let isCancelling = cancelling.contains(job.jobRef)
                    Button {
                        cancelTarget = job
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "stop.circle").font(.system(size: 9))
                            Text("Stop").font(DS.Font.mono(8.5, weight: .medium))
                        }
                        .foregroundStyle(DS.Palette.error)
                        .padding(.horizontal, 6)
                        .frame(height: 19)
                        .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.error.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .disabled(isCancelling)
                    .opacity(isCancelling ? 0.55 : 1)
                    .fixedSize()
                }
            }
        }
    }

    // MARK: Dedicated Experiment Switch Pill Row

    private func inlineExperimentSwitchPills(selectedRef: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(experiments) { exp in
                    let isSelected = exp.jobRef == selectedRef
                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            selectedExperimentRef = exp.jobRef
                        }
                    } label: {
                        HStack(spacing: 4.5) {
                            if exp.isActive {
                                LayerSpinner(color: DS.Palette.running)
                                    .frame(width: 7.5, height: 7.5)
                            } else {
                                Circle()
                                    .fill(exp.status.color)
                                    .frame(width: 5, height: 5)
                            }
                            Text(exp.name)
                                .font(DS.Font.mono(9, weight: isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule()
                                .fill(isSelected ? DS.Palette.surfaceSecondary : Color.clear)
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    isSelected ? DS.Palette.accent.opacity(0.45) : DS.Palette.border.opacity(0.55),
                                    lineWidth: 0.75
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Hero KPI Strip (Full-width equal distribution)

    @ViewBuilder
    private func heroKPIStrip(_ kpis: [ManagedJobHeroKPI]) -> some View {
        let columnCount = Self.heroKPIColumnCount(itemCount: kpis.count, availableWidth: innerWidth)
        if columnCount == kpis.count {
            HStack(spacing: 6) {
                ForEach(kpis) { kpi in
                    heroKPICell(kpi)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: columnCount)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(kpis) { kpi in
                    heroKPICell(kpi)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func heroKPICell(_ kpi: ManagedJobHeroKPI) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(kpi.label)
                .font(DS.Font.mono(8, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(DS.Palette.textTertiary)
                .lineLimit(1)

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(kpi.value)
                    .font(DS.Font.mono(12.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(kpiPolarityColor(kpi.polarity))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(kpi.value)

                if let detail = kpi.detail {
                    Text(detail)
                        .font(DS.Font.mono(8.5))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(DS.Palette.surfaceSecondary.opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(DS.Palette.border.opacity(0.65), lineWidth: 0.7)
        )
    }

    // MARK: Arm × Latency Matrix (Full-width flush layout)

    private func sortedMatrixRows(_ matrix: ManagedJobArmMatrix) -> [ManagedJobArmMatrixRow] {
        guard let lat = sortLatency else { return matrix.rows }
        return matrix.rows.sorted { lhs, rhs in
            let lVal = lhs.cellsByLatency[lat].flatMap { ManagedJob.laneMetricDouble($0, keys: ["net_bp", "pnl_bp", "net_usd"]) }
            let rVal = rhs.cellsByLatency[lat].flatMap { ManagedJob.laneMetricDouble($0, keys: ["net_bp", "pnl_bp", "net_usd"]) }
            switch (lVal, rVal) {
            case let (a?, b?):
                return sortAscending ? (a < b) : (a > b)
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.armName < rhs.armName
            }
        }
    }

    private func armLatencyMatrixSection(_ matrix: ManagedJobArmMatrix) -> some View {
        let rows = sortedMatrixRows(matrix)
        let useHorizontalScroll = Self.shouldUseHorizontalScrollForMatrix(
            latencyCount: matrix.latencies.count,
            availableWidth: innerWidth
        )
        let scrollMinWidth = max(innerWidth, Self.matrixMinimumWidth(latencyCount: matrix.latencies.count))

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("ARM × LATENCY MATRIX")
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(DS.Palette.textTertiary)
                Text("\(matrix.rows.count) arms · \(matrix.latencies.joined(separator: " / "))")
                    .font(DS.Font.mono(8.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 0)
            }

            if useHorizontalScroll {
                ScrollView(.horizontal, showsIndicators: false) {
                    armLatencyMatrixTable(matrix: matrix, rows: rows)
                        .frame(minWidth: scrollMinWidth, alignment: .leading)
                }
            } else {
                armLatencyMatrixTable(matrix: matrix, rows: rows)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func armLatencyMatrixTable(
        matrix: ManagedJobArmMatrix,
        rows: [ManagedJobArmMatrixRow]
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header row
            HStack(spacing: 8) {
                Text("ARM")
                    .font(DS.Font.mono(8, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)

                ForEach(matrix.latencies, id: \.self) { lat in
                    Button {
                        withAnimation(.snappy(duration: 0.16)) {
                            if sortLatency == lat {
                                sortAscending.toggle()
                            } else {
                                sortLatency = lat
                                sortAscending = false
                            }
                        }
                    } label: {
                        HStack(spacing: 2) {
                            Text(lat.uppercased())
                                .font(DS.Font.mono(8, weight: .semibold))
                                .monospacedDigit()
                            if sortLatency == lat {
                                Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 7, weight: .bold))
                            }
                        }
                        .foregroundStyle(sortLatency == lat ? DS.Palette.accent : DS.Palette.textTertiary)
                        .frame(width: 84, alignment: .trailing)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }

                Text("FILLS")
                    .font(DS.Font.mono(8, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .frame(width: 56, alignment: .trailing)

                Text("GATE")
                    .font(DS.Font.mono(8, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .frame(width: 68, alignment: .trailing)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(DS.Palette.surfaceSecondary.opacity(0.9))

            Divider().overlay(DS.Palette.divider)

            ForEach(rows) { row in
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(laneStateColor(row.state))
                            .frame(width: 5.5, height: 5.5)
                        Text(row.armName)
                            .font(DS.Font.mono(9.5, weight: row.isBest ? .semibold : .medium))
                            .foregroundStyle(DS.Palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(row.armName)
                        if row.isBest {
                            Text("BEST")
                                .font(DS.Font.mono(7.5, weight: .bold))
                                .foregroundStyle(DS.Palette.success)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 3).fill(DS.Palette.success.opacity(0.14)))
                                .fixedSize()
                        }
                    }
                    .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)

                    ForEach(matrix.latencies, id: \.self) { lat in
                        matrixLatencyCell(row.cellsByLatency[lat])
                            .frame(width: 84, alignment: .trailing)
                    }

                    Group {
                        if let fills = row.fills {
                            Text("\(fills)")
                                .font(DS.Font.mono(9))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                        } else if let prog = row.progressText {
                            Text(prog)
                                .font(DS.Font.mono(8.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.running)
                        } else {
                            Text("—")
                                .font(DS.Font.mono(9))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                    }
                    .frame(width: 56, alignment: .trailing)

                    Group {
                        if let gate = row.advisoryGate {
                            advisoryGatePill(gate)
                        } else if row.state.isRunning {
                            Text("RUN")
                                .font(DS.Font.mono(8, weight: .semibold))
                                .foregroundStyle(DS.Palette.running)
                        } else {
                            Text("—")
                                .font(DS.Font.mono(8.5))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                    }
                    .frame(width: 68, alignment: .trailing)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
                .background(
                    row.isBest
                        ? DS.Palette.success.opacity(0.05)
                        : (row.state.isRunning ? DS.Palette.running.opacity(0.04) : Color.clear)
                )

                Divider().overlay(DS.Palette.divider.opacity(0.45))
            }
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary.opacity(0.42)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border.opacity(0.75), lineWidth: 0.75))
    }

    @ViewBuilder
    private func matrixLatencyCell(_ lane: ManagedJobLane?) -> some View {
        if let lane {
            if let bp = ManagedJob.laneMetricDouble(lane, keys: ["net_bp", "pnl_bp"]) {
                let color: Color = bp > 0 ? DS.Palette.success : (bp < 0 ? DS.Palette.error : DS.Palette.textSecondary)
                VStack(alignment: .trailing, spacing: 0.5) {
                    Text(String(format: "%+.2f bp", bp))
                        .font(DS.Font.mono(9.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(color)
                    if let usd = ManagedJob.laneMetricDouble(lane, keys: ["net_usd", "pnl_usd"]) {
                        let usdText = usd >= 0 ? String(format: "+$%.2f", usd) : String(format: "-$%.2f", abs(usd))
                        Text(usdText)
                            .font(DS.Font.mono(8))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                }
            } else if let usd = ManagedJob.laneMetricDouble(lane, keys: ["net_usd", "pnl_usd"]) {
                let color: Color = usd > 0 ? DS.Palette.success : (usd < 0 ? DS.Palette.error : DS.Palette.textSecondary)
                let usdText = usd >= 0 ? String(format: "+$%.2f", usd) : String(format: "-$%.2f", abs(usd))
                Text(usdText)
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(color)
            } else if let prog = lane.progressText {
                Text(prog)
                    .font(DS.Font.mono(8.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.running)
            } else {
                Text("—")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
        } else {
            Text("—")
                .font(DS.Font.mono(9))
                .foregroundStyle(DS.Palette.textTertiary)
        }
    }

    // MARK: Un-Instrumented Experiment Fallback

    private func uninstrumentedFallbackSection(for job: ManagedJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let cmd = job.compactCommandSummary {
                HStack(spacing: 5) {
                    Image(systemName: "terminal")
                        .font(.system(size: 8.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                    Text(cmd)
                        .font(DS.Font.mono(9))
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(job.command ?? cmd)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary.opacity(0.65)))
            }

            let preview = job.logPreviewLines(maxLines: 4)
            if !preview.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(preview.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(DS.Font.mono(9))
                            .foregroundStyle(DS.Palette.codeLogText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary.opacity(0.55)))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.divider.opacity(0.7), lineWidth: 0.6))
            }
        }
    }

    // MARK: Bottom Footer (Artifacts + Log Toggle + One-Click Verdict Bar)

    private func bottomFooterBar(for job: ManagedJob, hasLogTail: Bool) -> some View {
        HStack(spacing: 6) {
            if !job.expectedArtifacts.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(job.expectedArtifacts) { artifact in
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(artifact.path, forType: .string)
                            } label: {
                                HStack(spacing: 3.5) {
                                    Image(systemName: artifact.ok ? "doc.text.fill" : "circle.dashed")
                                        .font(.system(size: 8))
                                        .foregroundStyle(artifact.ok ? DS.Palette.success : DS.Palette.warning)
                                    Text(artifact.displayName)
                                        .font(DS.Font.mono(8.5))
                                        .foregroundStyle(DS.Palette.textSecondary)
                                        .lineLimit(1)
                                    if let bytes = artifact.bytesText {
                                        Text(bytes)
                                            .font(DS.Font.mono(8))
                                            .monospacedDigit()
                                            .foregroundStyle(DS.Palette.textTertiary)
                                    }
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .help("点击复制路径：\(artifact.path)")
                        }
                    }
                }
            }

            if hasLogTail {
                Button {
                    withAnimation(.snappy(duration: 0.16)) {
                        logOpen.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "doc.plaintext")
                            .font(.system(size: 8))
                        Text(logOpen ? "隐藏日志" : "日志")
                            .font(DS.Font.mono(8.5, weight: .medium))
                    }
                    .foregroundStyle(logOpen ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2.5)
                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                }
                .buttonStyle(.plain)
                .focusable(false)
            }

            Spacer(minLength: 4)

            if let onAnnotateVerdict, job.isTerminal {
                HStack(spacing: 4) {
                    verdictButton("PASS", tint: DS.Palette.success, job: job, action: onAnnotateVerdict)
                    verdictButton("MARGINAL", tint: DS.Palette.warning, job: job, action: onAnnotateVerdict)
                    verdictButton("NO_GO", tint: DS.Palette.error, job: job, action: onAnnotateVerdict)
                }
            }
        }
    }

    private func verdictButton(
        _ verdict: String,
        tint: Color,
        job: ManagedJob,
        action: @escaping @MainActor (ManagedJob, String) async -> String?
    ) -> some View {
        let isRecorded = recordedVerdict == verdict || job.advisoryGate?.status == verdict
        let isSubmitting = submittingVerdict == verdict
        return Button {
            verdictError = nil
            submittingVerdict = verdict
            Task { @MainActor in
                let err = await action(job, verdict)
                submittingVerdict = nil
                if let err {
                    verdictError = err
                } else {
                    recordedVerdict = verdict
                }
            }
        } label: {
            Text(isSubmitting ? "…" : verdict)
                .font(DS.Font.mono(8, weight: .semibold))
                .tracking(0.3)
                .foregroundStyle(isRecorded ? tint : DS.Palette.textSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isRecorded ? tint.opacity(0.16) : DS.Palette.surfaceSecondary.opacity(0.75))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(isRecorded ? tint.opacity(0.45) : DS.Palette.border.opacity(0.65), lineWidth: 0.7)
                )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(submittingVerdict != nil)
        .help("标记实验结论为 \(verdict) 并同步至 Flywheel 台账")
    }

    private func stop(_ job: ManagedJob) {
        guard let onCancel else { return }
        cancelError = nil
        cancelling.insert(job.jobRef)
        Task { @MainActor in
            let message = await onCancel(job)
            cancelling.remove(job.jobRef)
            cancelError = message
        }
    }
}

// MARK: - Live Telemetry History & EMA Time-Based Progress Tracker

struct ExperimentTelemetrySample: Identifiable, Sendable, Equatable {
    let id: UUID
    let timestamp: Date
    let cpuCores: Double
    let rssMB: Double
    let diskIoMBps: Double

    init(
        id: UUID = UUID(),
        timestamp: Date,
        cpuCores: Double,
        rssMB: Double,
        diskIoMBps: Double = 0
    ) {
        self.id = id
        self.timestamp = timestamp
        self.cpuCores = cpuCores
        self.rssMB = rssMB
        self.diskIoMBps = diskIoMBps
    }
}

@MainActor
final class ExperimentTelemetryTracker: ObservableObject {
    struct JobStepEMA {
        var lastDone: Int
        var lastStepAt: Date
        var emaStepSeconds: Double?
        var smoothedEta: Double?
        var lastUpdatedAt: String?
    }

    @Published private(set) var historyByJob: [String: [ExperimentTelemetrySample]] = [:]
    private var emaByJob: [String: JobStepEMA] = [:]
    private let maxSamples = 36

    func record(jobs: [ManagedJob], now: Date = Date()) {
        var didChangeHistory = false
        for job in jobs {
            let ref = job.jobRef
            guard !ref.isEmpty else { continue }

            // 1. Append CPU / RAM / Disk IO telemetry sample if values exist.
            if job.cpuPct != nil || job.rssBytes != nil || job.effectiveDiskIoBps != nil {
                let cpuCores = max(0, (job.cpuPct ?? 0) / 100.0)
                let rssMB = max(0, Double(job.rssBytes ?? 0) / 1_048_576.0)
                let diskIoMBps = max(0, (job.effectiveDiskIoBps ?? 0) / 1_048_576.0)
                var list = historyByJob[ref] ?? []
                let shouldAppend: Bool = {
                    guard let last = list.last else { return true }
                    if now.timeIntervalSince(last.timestamp) >= 1.2 { return true }
                    if abs(last.cpuCores - cpuCores) >= 0.05
                        || abs(last.rssMB - rssMB) >= 4.0
                        || abs(last.diskIoMBps - diskIoMBps) >= 1.0 {
                        return true
                    }
                    return false
                }()
                if shouldAppend {
                    list.append(ExperimentTelemetrySample(
                        timestamp: now,
                        cpuCores: cpuCores,
                        rssMB: rssMB,
                        diskIoMBps: diskIoMBps
                    ))
                    if list.count > maxSamples { list.removeFirst(list.count - maxSamples) }
                    historyByJob[ref] = list
                    didChangeHistory = true
                }
            }

            // 2. Update EMA step-time ETA smoother for active jobs.
            guard job.isActive else {
                emaByJob.removeValue(forKey: ref)
                continue
            }

            let done = job.progressDone ?? 0
            let total = job.progressTotal ?? 0
            let serverEta = job.effectiveEtaSeconds.map(Double.init)
            var state = emaByJob[ref] ?? JobStepEMA(
                lastDone: done,
                lastStepAt: now,
                emaStepSeconds: nil,
                smoothedEta: serverEta,
                lastUpdatedAt: job.updatedAt
            )

            if done > state.lastDone {
                let dt = max(0.5, now.timeIntervalSince(state.lastStepAt))
                let deltaSteps = Double(done - state.lastDone)
                let instStepSec = dt / deltaSteps
                if let prev = state.emaStepSeconds {
                    state.emaStepSeconds = 0.65 * prev + 0.35 * instStepSec
                } else {
                    state.emaStepSeconds = instStepSec
                }
                state.lastDone = done
                state.lastStepAt = now
            }

            let localEta: Double? = {
                guard let stepSec = state.emaStepSeconds, total > done else { return nil }
                return stepSec * Double(total - done)
            }()

            let blendedRaw: Double? = {
                switch (serverEta, localEta) {
                case let (s?, l?): return 0.55 * s + 0.45 * l
                case let (s?, nil): return s
                case let (nil, l?): return l
                case (nil, nil): return nil
                }
            }()

            if let raw = blendedRaw, raw.isFinite, raw >= 0 {
                if let prev = state.smoothedEta {
                    state.smoothedEta = 0.60 * prev + 0.40 * raw
                } else {
                    state.smoothedEta = raw
                }
            }
            state.lastUpdatedAt = job.updatedAt
            emaByJob[ref] = state
        }
        if didChangeHistory {
            objectWillChange.send()
        }
    }

    func samples(for jobRef: String) -> [ExperimentTelemetrySample] {
        historyByJob[jobRef] ?? []
    }

    func smoothedEtaSeconds(for job: ManagedJob) -> Int? {
        guard job.isActive else { return nil }
        if let smoothed = emaByJob[job.jobRef]?.smoothedEta, smoothed.isFinite, smoothed >= 0 {
            return Int(smoothed.rounded())
        }
        return job.effectiveEtaSeconds
    }
}

// MARK: - Live Host Compute Telemetry & Performance Release Strip

private struct HostComputeTelemetryStrip: View {
    let job: ManagedJob
    let samples: [ExperimentTelemetrySample]
    let smoothedEtaSeconds: Int?

    // Airy, low-saturation semantic palette designed for transparent glass cards
    private static let cpuCoolTint = Color(red: 0.25, green: 0.56, blue: 0.90)
    private static let cpuWarmTint = Color(red: 0.85, green: 0.57, blue: 0.28)
    private static let memoryTint = Color(red: 0.46, green: 0.51, blue: 0.88)
    private static let diskIoTint = Color(red: 0.20, green: 0.68, blue: 0.58)

    private var cpuCores: Double {
        max(0, (job.cpuPct ?? 0) / 100.0)
    }

    private var totalCoreSlots: Int {
        if let maxW = job.maxWorkers, maxW >= 4 { return min(16, maxW) }
        let inferred = Int(ceil(max(cpuCores, 8.0)))
        return min(16, max(12, inferred))
    }

    private var cpuSaturation: Double {
        min(1.0, cpuCores / Double(max(1, totalCoreSlots)))
    }

    private var cpuAccentColor: Color {
        guard job.isActive else { return DS.Palette.textTertiary }
        return cpuSaturation >= 0.90 ? Self.cpuWarmTint : Self.cpuCoolTint
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            cpuReleaseCard
            memoryTelemetryCard
            diskIoTelemetryCard
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Card 1 — CPU

    private var cpuReleaseCard: some View {
        telemetryCardShell {
            // Row 1: Header (14pt)
            HStack(spacing: 5) {
                Circle()
                    .fill(cpuAccentColor.opacity(job.isActive ? 0.85 : 0.45))
                    .frame(width: 5, height: 5)
                Text("CPU")
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(DS.Palette.textSecondary)
                Spacer(minLength: 2)
                if job.isActive {
                    Text("\(Int((cpuSaturation * 100).rounded()))%")
                        .font(DS.Font.mono(8.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(cpuAccentColor.opacity(0.9))
                } else if let workers = job.workersText {
                    Text(workers)
                        .font(DS.Font.mono(8))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }
            }
            .frame(height: 14)

            // Row 2: Primary readout (22pt)
            HStack(alignment: .lastTextBaseline, spacing: 4) {
                Text(job.cpuText ?? (job.isActive ? "0.0c" : "—"))
                    .font(DS.Font.mono(15, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textPrimary)
                Text("/ \(totalCoreSlots)c")
                    .font(DS.Font.mono(8.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 0)
            }
            .frame(height: 22)

            // Row 3: Meter (18pt)
            CoreReleaseEqualizerView(
                activeCores: cpuCores,
                totalSlots: totalCoreSlots,
                isActive: job.isActive,
                accentColor: cpuAccentColor
            )
            .frame(height: 18)

            // Row 4: Sparkline (18pt)
            sparklineSlot(
                values: samples.map(\.cpuCores),
                color: cpuAccentColor,
                hasSignal: samples.count >= 2
            )
        }
    }

    // MARK: Card 2 — Memory

    private var memoryTelemetryCard: some View {
        let rssGB = Double(job.rssBytes ?? 0) / 1_073_741_824.0
        let ratio = min(1.0, max(0.04, rssGB / 32.0))
        let memTint = Self.memoryTint

        return telemetryCardShell {
            // Row 1: Header (14pt)
            HStack(spacing: 4.5) {
                Image(systemName: "memorychip")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(memTint.opacity(0.85))
                Text("内存")
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(DS.Palette.textSecondary)
                Spacer(minLength: 0)
                if job.rssBytes != nil {
                    Text("\(Int((ratio * 100).rounded()))%")
                        .font(DS.Font.mono(8.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }
            }
            .frame(height: 14)

            // Row 2: Primary readout (22pt)
            HStack(alignment: .lastTextBaseline, spacing: 4) {
                Text(job.rssText ?? "—")
                    .font(DS.Font.mono(15, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textPrimary)
                Spacer(minLength: 0)
            }
            .frame(height: 22)

            // Row 3: Meter (18pt)
            airyBarMeter(ratio: job.rssBytes != nil ? ratio : 0, tint: memTint)
                .frame(height: 18)

            // Row 4: Sparkline (18pt)
            sparklineSlot(
                values: samples.map(\.rssMB),
                color: memTint,
                hasSignal: samples.count >= 2
            )
        }
    }

    // MARK: Card 3 — Disk I/O

    private var diskIoTelemetryCard: some View {
        let ioBps = job.effectiveDiskIoBps
        let ioMBps = (ioBps ?? 0) / 1_048_576.0
        // Smooth logarithmic scale up to 512 MB/s workstation NVMe headroom
        let ratio: Double = {
            guard let ioBps, ioBps > 0 else { return 0 }
            let normalized = log1p(ioMBps) / log1p(512.0)
            return min(1.0, max(0.05, normalized))
        }()
        let ioTint = Self.diskIoTint
        let ioValues = samples.map(\.diskIoMBps)
        let hasIoSignal = samples.count >= 2 && ioValues.contains(where: { $0 > 0 })

        return telemetryCardShell {
            // Row 1: Header (14pt)
            HStack(spacing: 4.5) {
                Image(systemName: "internaldrive")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(ioTint.opacity(0.85))
                Text("磁盘 IO")
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(DS.Palette.textSecondary)
                Spacer(minLength: 2)
                if let breakdown = job.diskIoBreakdownText {
                    Text(breakdown)
                        .font(DS.Font.mono(7.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                }
            }
            .frame(height: 14)

            // Row 2: Primary readout (22pt)
            HStack(alignment: .lastTextBaseline, spacing: 4) {
                Text(job.diskIoText ?? "—")
                    .font(DS.Font.mono(15, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(ioBps != nil ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                Spacer(minLength: 0)
            }
            .frame(height: 22)

            // Row 3: Meter (18pt)
            airyBarMeter(ratio: ratio, tint: ioTint)
                .frame(height: 18)

            // Row 4: Sparkline (18pt)
            sparklineSlot(
                values: ioValues,
                color: ioTint,
                hasSignal: hasIoSignal
            )
        }
    }

    // MARK: Shared Card Anatomy Helpers

    private func telemetryCardShell<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.02))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.075), lineWidth: 0.6)
        )
    }

    private func airyBarMeter(ratio: Double, tint: Color) -> some View {
        GeometryReader { geo in
            let clamped = min(1.0, max(0.0, ratio))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.06))
                if clamped > 0 {
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [tint.opacity(0.55), tint.opacity(0.85)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(4, geo.size.width * clamped))
                        .animation(.easeOut(duration: 0.3), value: clamped)
                }
            }
            .frame(height: 4.5)
            .frame(maxHeight: .infinity, alignment: .center)
        }
    }

    @ViewBuilder
    private func sparklineSlot(values: [Double], color: Color, hasSignal: Bool) -> some View {
        if hasSignal {
            telemetrySparkline(values: values, color: color)
                .frame(height: 18)
        } else {
            ZStack(alignment: .bottom) {
                Color.clear
                Capsule()
                    .fill(Color.primary.opacity(0.07))
                    .frame(height: 1)
                    .padding(.bottom, 3)
            }
            .frame(height: 18)
        }
    }

    private func telemetrySparkline(values: [Double], color: Color) -> some View {
        let minVal = max(0, (values.min() ?? 0) * 0.85)
        let maxVal = max(minVal + 0.1, (values.max() ?? 1) * 1.12)
        return Chart {
            ForEach(Array(values.enumerated()), id: \.offset) { idx, val in
                AreaMark(
                    x: .value("T", idx),
                    yStart: .value("Base", minVal),
                    yEnd: .value("Val", val)
                )
                .interpolationMethod(.catmullRom)
                .foregroundStyle(
                    LinearGradient(
                        colors: [color.opacity(0.18), color.opacity(0.01)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                LineMark(
                    x: .value("T", idx),
                    y: .value("Val", val)
                )
                .interpolationMethod(.catmullRom)
                .foregroundStyle(color.opacity(0.75))
                .lineStyle(StrokeStyle(lineWidth: 1.2))
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: minVal...maxVal)
    }
}

// MARK: - Animated Multi-Core Performance Release Equalizer

private struct CoreReleaseEqualizerView: View {
    let activeCores: Double
    let totalSlots: Int
    let isActive: Bool
    let accentColor: Color

    var body: some View {
        SwiftUI.TimelineView(.animation(minimumInterval: isActive ? (1.0 / 16.0) : 1.0, paused: !isActive)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            GeometryReader { geo in
                let slots = max(4, totalSlots)
                let spacing: CGFloat = 2.5
                let barWidth = max(2, (geo.size.width - spacing * CGFloat(slots - 1)) / CGFloat(slots))
                HStack(alignment: .bottom, spacing: spacing) {
                    ForEach(0..<slots, id: \.self) { idx in
                        let slotLoad = max(0.0, min(1.0, activeCores - Double(idx)))
                        let isSlotBusy = isActive && slotLoad > 0.05
                        let harmonic: Double = {
                            guard isSlotBusy else { return 0.0 }
                            let speed = 2.4 + Double(idx % 5) * 0.4
                            let phase = Double(idx) * 0.85
                            return 0.74 + 0.26 * (0.5 + 0.5 * sin(t * speed + phase))
                        }()
                        let normalizedHeight = isSlotBusy
                            ? max(0.28, min(1.0, slotLoad * harmonic))
                            : 0.16
                        let barHeight = max(2.5, geo.size.height * normalizedHeight)
                        let barGradient: LinearGradient = {
                            if !isSlotBusy {
                                return LinearGradient(
                                    colors: [Color.primary.opacity(0.08), Color.primary.opacity(0.04)],
                                    startPoint: .bottom,
                                    endPoint: .top
                                )
                            }
                            return LinearGradient(
                                colors: [accentColor.opacity(0.32), accentColor.opacity(0.78)],
                                startPoint: .bottom,
                                endPoint: .top
                            )
                        }()

                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(barGradient)
                            .frame(width: barWidth, height: barHeight)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
        }
    }
}

// MARK: - Energy-Shimmer Time-Weighted Progress Bar

private struct TimeWeightedProgressBarView: View {
    let job: ManagedJob
    let smoothedEtaSeconds: Int?

    var body: some View {
        SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { tick in
            let estimate = job.liveTimeEstimate(now: tick.date, smoothedEtaSeconds: smoothedEtaSeconds)
            let fraction = min(1.0, max(0.02, estimate.fraction ?? job.progressFraction ?? 0.08))
            let pct = Int((fraction * 100).rounded())

            VStack(alignment: .leading, spacing: 5) {
                SwiftUI.TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !job.isActive)) { anim in
                    let phase = anim.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.2) / 2.2
                    GeometryReader { geo in
                        let totalWidth = max(1, geo.size.width)
                        let fillWidth = max(10, totalWidth * fraction)
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(DS.Palette.surfaceSecondary)
                                .overlay(Capsule().strokeBorder(DS.Palette.border.opacity(0.75), lineWidth: 0.6))

                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [DS.Palette.accent, DS.Palette.running, DS.Palette.success.opacity(0.9)],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(width: fillWidth)
                                .overlay(alignment: .leading) {
                                    if job.isActive {
                                        let shimmerWidth = max(36, fillWidth * 0.30)
                                        let offsetX = (fillWidth + shimmerWidth) * phase - shimmerWidth
                                        LinearGradient(
                                            colors: [.clear, Color.white.opacity(0.38), .clear],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                        .frame(width: shimmerWidth)
                                        .offset(x: offsetX)
                                    }
                                }
                                .clipShape(Capsule())
                                .shadow(color: DS.Palette.running.opacity(0.28), radius: 4, y: 0)
                                .animation(.easeOut(duration: 0.35), value: fraction)
                        }
                    }
                }
                .frame(height: 8)

                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Text(job.isTimeWeightedProgress ? "按时间预估" : "进度")
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.running)
                        Text("\(pct)%")
                            .font(DS.Font.mono(9, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textPrimary)
                        if let label = job.progressLabel, label != job.name {
                            Text("· \(label)")
                                .font(DS.Font.mono(8.5))
                                .foregroundStyle(DS.Palette.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 6)

                    HStack(spacing: 5) {
                        if let done = job.progressDone, let total = job.progressTotal, total > 0 {
                            Text("\(done)/\(total) 任务")
                                .font(DS.Font.mono(8.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                        if let rem = estimate.remaining {
                            Text("· 剩余 ~\(ManagedJob.formatElapsed(rem))")
                                .font(DS.Font.mono(8.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.running)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Segmented horizontal progress track

private struct SegmentedProgressTrack: View {
    let fraction: Double?
    let isActive: Bool
    let isFailed: Bool
    let lanes: [ManagedJobLane]

    var body: some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(DS.Palette.surface)
                    .overlay(Capsule().strokeBorder(DS.Palette.border.opacity(0.7), lineWidth: 0.5))

                if let fraction {
                    let fillColor: Color = isFailed
                        ? DS.Palette.error
                        : (fraction >= 1.0 && !isActive ? DS.Palette.success : DS.Palette.running)
                    Capsule()
                        .fill(fillColor)
                        .frame(width: max(fraction > 0 ? 4 : 0, width * min(1, max(0, fraction))))
                        .animation(.easeOut(duration: 0.25), value: fraction)
                } else if isActive {
                    Capsule()
                        .fill(DS.Palette.running.opacity(0.45))
                        .frame(width: width * 0.28)
                }
            }
        }
    }
}

// MARK: - Non-experiment Ops Job Detail Card

private struct ManagedJobDetailCardView: View {
    let job: ManagedJob
    let isCancelling: Bool
    let onStop: (() -> Void)?

    private var status: ManagedJobStatus { job.status }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                StatusGlyphView(glyph: status.glyph, color: status.color, size: 9)
                Text(status.label)
                    .font(DS.Font.mono(9, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(status.color)
                Text(job.name)
                    .font(DS.Font.bodyEmphasis)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    if let elapsed = job.elapsedText {
                        metaText(elapsed, icon: "clock")
                    }
                    if let eta = job.etaText {
                        metaText(eta, icon: "hourglass")
                    }
                    if status.isActive, let cpu = job.cpuText {
                        metaText(cpu, icon: "cpu")
                    }
                    if status.isActive, let rss = job.rssText {
                        metaText(rss, icon: "memorychip")
                    }
                    if status.isTerminal, let exit = job.exitCode {
                        Text("exit \(exit)")
                            .font(DS.Font.mono(9.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(exit == 0 ? DS.Palette.success : DS.Palette.error)
                    }
                    if let onStop {
                        Button(action: onStop) {
                            HStack(spacing: 3) {
                                Image(systemName: "stop.circle").font(.system(size: 9.5))
                                Text("Stop").font(DS.Font.mono(9, weight: .medium))
                            }
                            .foregroundStyle(DS.Palette.error)
                            .padding(.horizontal, 6)
                            .frame(height: 19)
                            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.error.opacity(0.10)))
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .disabled(isCancelling)
                        .opacity(isCancelling ? 0.55 : 1)
                    }
                }
            }

            if job.isActive && !job.laneGroups.isEmpty {
                ManagedJobParallelSectionView(job: job)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(DS.Palette.surface.opacity(0.82)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(DS.Palette.border.opacity(0.75), lineWidth: 0.8))
    }

    private func metaText(_ text: String, icon: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 8.5))
            Text(text).font(DS.Font.mono(9.5)).monospacedDigit()
        }
        .foregroundStyle(DS.Palette.textTertiary)
    }
}

// MARK: - Reusable Parallel Lanes & Worker Grid

struct ManagedJobParallelSectionView: View {
    let job: ManagedJob
    var availableWidth: CGFloat? = nil

    static func laneLabelColumnWidth(for lanes: [ManagedJobLane], availableWidth: CGFloat?) -> CGFloat {
        let maxChars = lanes.map(\.label.count).max() ?? 16
        let maxAllowed: CGFloat = availableWidth.map { max(140, min(240, floor($0 * 0.34))) } ?? 220
        return min(maxAllowed, max(180, CGFloat(maxChars) * 6.4))
    }

    @State private var selectedGroup: String?
    @State private var showComparisonTable = false
    @State private var sortMetricKey: String?
    @State private var sortAscending = false

    private var groups: [String] { job.laneGroups }
    private var activeGroup: String? {
        if let selectedGroup, groups.contains(selectedGroup) { return selectedGroup }
        return groups.first
    }

    private var lanesInActiveGroup: [ManagedJobLane] {
        guard let activeGroup else { return [] }
        return job.progressLanes.filter { $0.group == activeGroup }
    }

    private var comparisonMetricKeys: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        let preferred = ["net_bp", "boot_p05", "net_usd", "fills", "inflight_pct", "maker_pct", "sharpe", "max_dd"]
        let allKeys = Set(lanesInActiveGroup.flatMap { $0.metrics.map(\.key) })
        for pref in preferred {
            if let match = allKeys.first(where: { $0.lowercased() == pref }), seen.insert(match).inserted {
                ordered.append(match)
            }
        }
        for key in allKeys.sorted() where seen.insert(key).inserted {
            ordered.append(key)
        }
        return Array(ordered.prefix(6))
    }

    private var sortedComparisonLanes: [ManagedJobLane] {
        guard let key = sortMetricKey else { return lanesInActiveGroup }
        return lanesInActiveGroup.sorted { lhs, rhs in
            let lVal = lhs.metrics.first(where: { $0.key == key }).flatMap { ManagedJob.parseNumericMetric($0.value) }
            let rVal = rhs.metrics.first(where: { $0.key == key }).flatMap { ManagedJob.parseNumericMetric($0.value) }
            switch (lVal, rVal) {
            case let (a?, b?):
                return sortAscending ? (a < b) : (a > b)
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.label < rhs.label
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("PARALLEL EXECUTION")
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(DS.Palette.textTertiary)

                let lanes = lanesInActiveGroup
                let runningCount = lanes.filter(\.state.isRunning).count
                let queuedCount = lanes.filter(\.state.isQueued).count
                let doneCount = lanes.filter(\.state.isDone).count
                let pipelineSummary: String = queuedCount > 0
                    ? "\(runningCount) running · \(queuedCount) queued · \(doneCount)/\(lanes.count) done"
                    : "\(runningCount) running · \(doneCount)/\(lanes.count) done"
                Text(pipelineSummary)
                    .font(DS.Font.mono(8.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)

                Spacer(minLength: 4)

                if !comparisonMetricKeys.isEmpty && lanes.count >= 2 {
                    Button {
                        showComparisonTable.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: showComparisonTable ? "list.bullet" : "tablecells")
                                .font(.system(size: 8))
                            Text(showComparisonTable ? "泳道视图" : "多臂对比表")
                                .font(DS.Font.mono(8.5, weight: .medium))
                        }
                        .foregroundStyle(showComparisonTable ? DS.Palette.running : DS.Palette.textSecondary)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(RoundedRectangle(cornerRadius: 4)
                            .fill(showComparisonTable ? DS.Palette.running.opacity(0.10) : DS.Palette.surfaceSecondary))
                        .overlay(RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(showComparisonTable ? DS.Palette.running.opacity(0.35) : DS.Palette.border, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }

                if groups.count > 1 {
                    HStack(spacing: 3) {
                        ForEach(groups, id: \.self) { group in
                            let selected = group == activeGroup
                            Button {
                                selectedGroup = group
                            } label: {
                                Text(groupDisplayName(group))
                                    .font(DS.Font.mono(8.5, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(RoundedRectangle(cornerRadius: 4)
                                        .fill(selected ? DS.Palette.surfaceSecondary : Color.clear))
                                    .overlay(RoundedRectangle(cornerRadius: 4)
                                        .strokeBorder(selected ? DS.Palette.border : Color.clear, lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                        }
                    }
                }
            }

            if showComparisonTable && !comparisonMetricKeys.isEmpty {
                multiArmComparisonTable
            } else if activeGroup == "worker" {
                workerGrid(lanesInActiveGroup)
            } else {
                laneRows(lanesInActiveGroup)
            }
        }
    }

    private var multiArmComparisonTable: some View {
        let keys = comparisonMetricKeys
        let minTableWidth: CGFloat = 16 + 140 + 58 + CGFloat(keys.count) * 78 + 72 + CGFloat(keys.count + 2) * 8
        let fitsWithoutScroll = availableWidth.map { $0 >= minTableWidth && keys.count <= 4 } ?? false
        let tableContent = VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("ARM / LANE")
                    .font(DS.Font.mono(8, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .frame(minWidth: 140, maxWidth: .infinity, alignment: .leading)

                Text("STATE")
                    .font(DS.Font.mono(8, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .frame(width: 58, alignment: .leading)

                ForEach(keys, id: \.self) { key in
                    Button {
                        withAnimation(.snappy(duration: 0.16)) {
                            if sortMetricKey == key {
                                sortAscending.toggle()
                            } else {
                                sortMetricKey = key
                                sortAscending = false
                            }
                        }
                    } label: {
                        HStack(spacing: 2) {
                            Text(key)
                                .font(DS.Font.mono(8, weight: .semibold))
                                .lineLimit(1)
                            if sortMetricKey == key {
                                Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 7, weight: .bold))
                            }
                        }
                        .foregroundStyle(sortMetricKey == key ? DS.Palette.running : DS.Palette.textTertiary)
                        .frame(width: 78, alignment: .trailing)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }

                Text("GATE")
                    .font(DS.Font.mono(8, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .frame(width: 72, alignment: .trailing)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(DS.Palette.surfaceSecondary.opacity(0.9))

            Divider().overlay(DS.Palette.divider)

            ForEach(sortedComparisonLanes) { lane in
                let lookup = Dictionary(uniqueKeysWithValues: lane.metrics.map { ($0.key, $0) })
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Circle().fill(laneStateColor(lane.state)).frame(width: 5.5, height: 5.5)
                        Text(lane.label)
                            .font(DS.Font.mono(9, weight: .semibold))
                            .foregroundStyle(DS.Palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(minWidth: 140, maxWidth: .infinity, alignment: .leading)

                    Text(lane.progressText ?? lane.state.label)
                        .font(DS.Font.mono(8.5))
                        .monospacedDigit()
                        .foregroundStyle(laneStateColor(lane.state))
                        .lineLimit(1)
                        .frame(width: 58, alignment: .leading)

                    ForEach(keys, id: \.self) { key in
                        if let row = lookup[key] {
                            Text(row.value)
                                .font(DS.Font.mono(9, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(metricAccent(for: row))
                                .lineLimit(1)
                                .frame(width: 78, alignment: .trailing)
                        } else {
                            Text("—")
                                .font(DS.Font.mono(9))
                                .foregroundStyle(DS.Palette.textTertiary)
                                .frame(width: 78, alignment: .trailing)
                        }
                    }

                    Group {
                        if let gate = lane.advisoryGate {
                            advisoryGatePill(gate)
                        } else {
                            Text("—")
                                .font(DS.Font.mono(8.5))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                    }
                    .frame(width: 72, alignment: .trailing)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(lane.state.isRunning ? DS.Palette.running.opacity(0.05) : Color.clear)

                Divider().overlay(DS.Palette.divider.opacity(0.5))
            }
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border.opacity(0.8), lineWidth: 0.8))

        return Group {
            if fitsWithoutScroll {
                tableContent
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    tableContent
                        .frame(minWidth: max(availableWidth ?? minTableWidth, minTableWidth), alignment: .leading)
                }
            }
        }
    }

    private func groupDisplayName(_ group: String) -> String {
        switch group {
        case "worker": return "按核心"
        case "symbol": return "按标的"
        case "arm": return "按配置臂"
        case "plan": return "按计划"
        case "stage": return "按阶段"
        default: return group.uppercased()
        }
    }

    private func workerGrid(_ lanes: [ManagedJobLane]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 6)],
                  alignment: .leading,
                  spacing: 6) {
            ForEach(lanes) { lane in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(laneStateColor(lane.state))
                            .frame(width: 6, height: 6)
                        Text(lane.label)
                            .font(DS.Font.mono(9, weight: .semibold))
                            .foregroundStyle(DS.Palette.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        if let elapsed = lane.elapsedText {
                            Text(elapsed)
                                .font(DS.Font.mono(8.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                    }
                    Text(lane.current ?? lane.state.label)
                        .font(DS.Font.mono(9))
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let fraction = lane.fraction {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(DS.Palette.surface)
                                Capsule()
                                    .fill(laneStateColor(lane.state))
                                    .frame(width: max(fraction > 0 ? 3 : 0, geo.size.width * fraction))
                            }
                        }
                        .frame(height: 3)
                    }
                    if !lane.metrics.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(lane.metrics.prefix(2)) { row in
                                Text("\(row.key) \(row.value)")
                                    .font(DS.Font.mono(8))
                                    .monospacedDigit()
                                    .foregroundStyle(metricAccent(for: row))
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(DS.Palette.surfaceSecondary.opacity(lane.state.isRunning ? 0.95 : 0.55)))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(lane.state.isRunning ? DS.Palette.running.opacity(0.35) : DS.Palette.border.opacity(0.6), lineWidth: 0.8))
            }
        }
    }

    private func laneRows(_ lanes: [ManagedJobLane]) -> some View {
        let labelColumnWidth = Self.laneLabelColumnWidth(for: lanes, availableWidth: availableWidth)
        let maxCountChars = lanes.compactMap { lane -> Int? in
            guard let total = lane.total, total > 0, lane.done != nil else { return nil }
            return "\(total)/\(total)".count
        }.max() ?? 0
        let countColumnWidth: CGFloat? = maxCountChars > 0 ? CGFloat(maxCountChars) * 6.0 : nil

        return VStack(alignment: .leading, spacing: 4.5) {
            ForEach(lanes) { lane in
                let stateTint = laneStateColor(lane.state)
                HStack(spacing: 9) {
                    ZStack {
                        if lane.state.isRunning {
                            Circle()
                                .fill(stateTint.opacity(0.28))
                                .frame(width: 11, height: 11)
                        }
                        Circle()
                            .fill(stateTint)
                            .frame(width: 6, height: 6)
                    }
                    .frame(width: 11, height: 11)

                    Text(lane.label)
                        .font(DS.Font.mono(9.5, weight: .semibold))
                        .foregroundStyle(lane.state.isQueued ? DS.Palette.textTertiary : DS.Palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(width: labelColumnWidth, alignment: .leading)
                        .help(lane.label)

                    if let fraction = lane.fraction {
                        GeometryReader { geo in
                            let fillWidth = max(fraction > 0 ? 4 : 0, geo.size.width * min(1, max(0, fraction)))
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(DS.Palette.surface)
                                    .overlay(Capsule().strokeBorder(DS.Palette.border.opacity(0.65), lineWidth: 0.5))
                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            colors: lane.state.isDone
                                                ? [DS.Palette.success.opacity(0.85), DS.Palette.success]
                                                : [DS.Palette.accent, stateTint],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                                    .frame(width: fillWidth)
                                    .animation(.easeOut(duration: 0.28), value: fraction)
                            }
                        }
                        .frame(minWidth: 48, maxWidth: .infinity)
                        .frame(height: 5.5)
                    } else if lane.state.isQueued {
                        HStack(spacing: 0) {
                            Text("QUEUED")
                                .font(DS.Font.mono(8, weight: .semibold))
                                .foregroundStyle(DS.Palette.textTertiary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(RoundedRectangle(cornerRadius: 3).fill(DS.Palette.surface))
                            Spacer(minLength: 4)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Spacer(minLength: 4)
                    }

                    HStack(spacing: 7) {
                        if let done = lane.done, let total = lane.total, total > 0 {
                            Text("\(done)/\(total)")
                                .font(DS.Font.mono(9, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(lane.state.isRunning ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                                .lineLimit(1)
                                .frame(minWidth: countColumnWidth, alignment: .trailing)
                        }

                        if let fraction = lane.fraction {
                            Text("\(Int((fraction * 100).rounded()))%")
                                .font(DS.Font.mono(9, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(lane.state.isRunning ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                                .lineLimit(1)
                                .frame(minWidth: 28, alignment: .trailing)
                        } else if lane.done == nil || (lane.total ?? 0) <= 0 {
                            Text(lane.current ?? lane.state.label)
                                .font(DS.Font.mono(9, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(lane.state.isRunning ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                                .lineLimit(1)
                        }

                        if let elapsed = lane.elapsedText {
                            Text(elapsed)
                                .font(DS.Font.mono(8.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textTertiary)
                                .lineLimit(1)
                        }

                        ForEach(lane.metrics.prefix(3)) { row in
                            HStack(spacing: 2.5) {
                                Text(row.key)
                                    .font(DS.Font.mono(8))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                Text(row.value)
                                    .font(DS.Font.mono(8.5, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(metricAccent(for: row))
                            }
                            .lineLimit(1)
                        }

                        if let gate = lane.advisoryGate {
                            advisoryGatePill(gate)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(DS.Palette.surfaceSecondary.opacity(lane.state.isQueued ? 0.30 : (lane.state.isRunning ? 0.72 : 0.52)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            lane.state.isRunning ? stateTint.opacity(0.28) : DS.Palette.border.opacity(0.45),
                            lineWidth: 0.7
                        )
                )
            }
        }
    }
}

// MARK: - Reusable Equity Sparkline & Anomalies

private struct ManagedJobEquityAndAnomaliesView: View {
    let job: ManagedJob

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !job.equityCurve.isEmpty {
                let curve = job.equityCurve
                let lastVal = curve.last ?? 0
                let strokeColor = lastVal >= 0 ? DS.Palette.success : DS.Palette.error
                let anomalyIndices = Set(job.anomalies.compactMap(\.pointIndex))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("EQUITY CURVE")
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .tracking(0.8)
                            .foregroundStyle(DS.Palette.textTertiary)
                        if let minV = curve.min(), let maxV = curve.max() {
                            Text(String(format: "min %.2f · max %.2f · end %.2f", minV, maxV, lastVal))
                                .font(DS.Font.mono(8.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                        }
                        Spacer(minLength: 0)
                    }

                    Chart {
                        RuleMark(y: .value("Zero", 0.0))
                            .foregroundStyle(DS.Palette.border)
                            .lineStyle(StrokeStyle(lineWidth: 0.7, dash: [3, 3]))

                        ForEach(Array(curve.enumerated()), id: \.offset) { idx, val in
                            AreaMark(
                                x: .value("Step", idx),
                                yStart: .value("Zero", 0.0),
                                yEnd: .value("Equity", val)
                            )
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [strokeColor.opacity(0.22), strokeColor.opacity(0.02)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )

                            LineMark(
                                x: .value("Step", idx),
                                y: .value("Equity", val)
                            )
                            .foregroundStyle(strokeColor)
                            .lineStyle(StrokeStyle(lineWidth: 1.5))

                            if anomalyIndices.contains(idx) {
                                PointMark(
                                    x: .value("Step", idx),
                                    y: .value("Equity", val)
                                )
                                .foregroundStyle(DS.Palette.warning)
                                .symbolSize(34)
                            }
                        }
                    }
                    .chartXAxis(.hidden)
                    .chartYAxis {
                        AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) {
                            AxisValueLabel()
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                    }
                    .frame(height: 58)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary.opacity(0.65)))
                }
            }

            if !job.anomalies.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 8.5))
                            .foregroundStyle(DS.Palette.warning)
                        Text("PROCESS ANOMALIES (\(job.anomalies.count))")
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(DS.Palette.warning)
                        Spacer(minLength: 0)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(job.anomalies) { item in
                                let isError = item.severity.lowercased() == "error" || item.severity.lowercased() == "critical"
                                let tint = isError ? DS.Palette.error : DS.Palette.warning
                                HStack(spacing: 4) {
                                    Circle().fill(tint).frame(width: 5, height: 5)
                                    Text(item.label)
                                        .font(DS.Font.mono(8.5, weight: .medium))
                                        .foregroundStyle(DS.Palette.textPrimary)
                                    if let detail = item.detail, !detail.isEmpty {
                                        Text(detail)
                                            .font(DS.Font.mono(8))
                                            .foregroundStyle(DS.Palette.textTertiary)
                                    }
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 4).fill(tint.opacity(0.10)))
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(tint.opacity(0.30), lineWidth: 0.7))
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct ManagedJobLogTailView: View {
    let logPath: String?
    let logTail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let path = logPath, !path.isEmpty {
                    Text(path)
                        .font(DS.Font.mono(9))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(path)
                    CopyButton(text: path, label: "Copy path")
                }
                Spacer(minLength: 0)
                CopyButton(text: logTail, label: "Copy log")
            }
            ScrollView(.vertical) {
                Text(logTail)
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.codeLogText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DS.Palette.divider, lineWidth: 1))
        }
    }
}

// MARK: - Shared Styling Helpers

private func laneStateColor(_ state: ManagedJobLaneState) -> Color {
    switch state {
    case .running: return DS.Palette.running
    case .done: return DS.Palette.success
    case .failed: return DS.Palette.error
    case .cancelled: return DS.Palette.warning
    case .queued, .idle: return DS.Palette.textTertiary.opacity(0.55)
    }
}

private func kpiPolarityColor(_ polarity: ManagedJobKPIPolarity) -> Color {
    switch polarity {
    case .positive: return DS.Palette.success
    case .negative: return DS.Palette.error
    case .neutral: return DS.Palette.textPrimary
    }
}

private func advisoryGatePill(_ gate: ManagedJobAdvisoryGate) -> some View {
    let color: Color = {
        switch gate.status {
        case "PASS": return DS.Palette.success
        case "MARGINAL": return DS.Palette.warning
        default: return DS.Palette.error
        }
    }()
    return Text(gate.summary)
        .font(DS.Font.mono(8.5, weight: .semibold))
        .tracking(0.4)
        .foregroundStyle(color)
        .padding(.horizontal, 5.5)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.14)))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(color.opacity(0.35), lineWidth: 0.7))
}

private func metricAccent(for row: ManagedJobDisplayRow) -> Color {
    let key = row.key.lowercased()
    guard key.contains("pnl") || key.contains("net_bp") || key.contains("net_usd")
            || key.contains("return") || key.contains("sharpe") || key.contains("boot_p") else {
        return DS.Palette.textPrimary
    }
    if let number = ManagedJob.parseNumericMetric(row.value) {
        if number > 0 { return DS.Palette.success }
        if number < 0 { return DS.Palette.error }
    }
    return DS.Palette.textPrimary
}

// MARK: - Host-side cancellation & verdict annotation

/// Runs the documented agent-side `loop-job cancel` on the task's host.
/// Returns a human-readable error, or `nil` on success.
enum ManagedJobCancellation {
    static func cancel(_ job: ManagedJob, on target: ExecutionTarget) async -> String? {
        let ref = job.jobRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty else { return "This job has no job reference." }
        let escaped = ref.replacingOccurrences(of: "'", with: "'\\''")
        let script = "PATH=\"$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH\"; "
            + "loop-job cancel --job '\(escaped)'"

        let executable: String
        let arguments: [String]
        switch target {
        case .local:
            executable = "/bin/sh"
            arguments = ["-lc", script]
        case .ssh(let alias):
            executable = "/usr/bin/ssh"
            arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-T", alias, script]
        }

        let output = await Task.detached(priority: .userInitiated) {
            DispatchClient.runProcess(executable: executable, arguments: arguments, stdinData: nil)
        }.value

        if output.status == 0 { return nil }
        let error = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return error.isEmpty ? "loop-job cancel exited \(output.status)" : error
    }
}

/// Runs `loop-exp note <job_ref> --verdict <verdict>` on the task's host so
/// one-click PASS / MARGINAL / NO_GO decisions sync directly into Flywheel Stage 03.
enum ManagedJobVerdictAnnotation {
    static func annotate(_ job: ManagedJob, verdict: String, on target: ExecutionTarget) async -> String? {
        let ref = job.jobRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty else { return "This experiment has no reference." }
        let normalized = verdict.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard ["PASS", "MARGINAL", "NO_GO"].contains(normalized) else {
            return "Unsupported verdict: \(verdict)"
        }
        let escapedRef = ref.replacingOccurrences(of: "'", with: "'\\''")
        let script = "PATH=\"$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH\"; "
            + "loop-exp note '\(escapedRef)' --verdict '\(normalized)'"

        let executable: String
        let arguments: [String]
        switch target {
        case .local:
            executable = "/bin/sh"
            arguments = ["-lc", script]
        case .ssh(let alias):
            executable = "/usr/bin/ssh"
            arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-T", alias, script]
        }

        let output = await Task.detached(priority: .userInitiated) {
            DispatchClient.runProcess(executable: executable, arguments: arguments, stdinData: nil)
        }.value

        if output.status == 0 { return nil }
        let error = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return error.isEmpty ? "loop-exp note exited \(output.status)" : error
    }
}
