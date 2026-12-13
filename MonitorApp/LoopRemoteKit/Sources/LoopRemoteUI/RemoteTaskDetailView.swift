import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

private struct DetailScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Loop macOS-inspired live task detail view for high-frequency mobile monitoring & unblocking:
/// - Real-time SSE (`/v1/tasks/{ref}/activity/stream`) + 2s detail/job telemetry sync
/// - Clean coalesced execution feed & step plan (`RemoteTranscriptBuilder`) — zero raw `Tool result` dumps
/// - Federated remote terminal tail fallback when native activity lives on a peer node
/// - Floating `<` + macOS `RUNTIME` master bar + unified 24pt translucent Liquid Glass popovers
/// - Unified Gemini iOS-style floating glass input bar that auto-hides while scrolling.
public struct RemoteTaskDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: RemoteHubStore
    let initialTask: ObservedTask

    @State private var task: ObservedTask
    @State private var activityMessages: [RemoteActivityMessage] = []
    @State private var activityCursor: String? = nil
    @State private var activityUnavailableOnHub = false
    @State private var liveInlinePane: String? = nil
    @State private var expandPrompt = false
    @State private var expandAllSteps = false

    @State private var customReply: String = ""
    @State private var isSubmittingAction = false
    @State private var actionFeedback: String?
    @State private var showRuntimeDrawer = false
    @State private var showActionPopover = false
    @State private var showPaneSheet = false
    @State private var showCancelConfirm = false
    @State private var paneSnapshot: RemotePaneSnapshot?
    @State private var isLoadingPane = false

    // Scroll-aware auto-hide state for bottom Gemini input bar
    @State private var isInputHiddenForScroll = false
    @State private var lastScrollOffset: CGFloat? = nil
    @State private var scrollRestoreTask: Task<Void, Never>? = nil
    @FocusState private var replyFocused: Bool

    public init(store: RemoteHubStore, initialTask: ObservedTask) {
        self.store = store
        self.initialTask = initialTask
        self._task = State(initialValue: initialTask)
    }

    private var visibleJobs: [ManagedJob] {
        task.jobs.filter(\.shouldDisplayInPanel)
    }

    private var experimentJobs: [ManagedJob] {
        visibleJobs.filter(\.isExperiment)
    }

    private var opsJobs: [ManagedJob] {
        visibleJobs.filter { !$0.isExperiment }
    }

    private var transcript: RemoteTranscriptSnapshot {
        RemoteTranscriptBuilder.build(
            from: activityMessages,
            isTerminal: !task.remoteStatus.isLive
        )
    }

    private var shouldShowComposer: Bool {
        let eligible = task.remoteStatus == .waitingInput || task.remoteStatus.isLive
        guard eligible else { return false }
        if replyFocused { return true }
        return !isInputHiddenForScroll
    }

    public var body: some View {
        let snap = transcript

        ZStack(alignment: .bottom) {
            linearCanvasBackground.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Spacer().frame(height: 52)

                    headerSection

                    if let feedback = actionFeedback {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                            Text(feedback)
                                .font(.footnote.weight(.medium))
                        }
                        .foregroundStyle(LoopPalette.accent)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }

                    // 1. User Prompt (cleanly unwrapped, collapsible when long)
                    if let firstPrompt = snap.userPrompts.last {
                        promptCard(firstPrompt)
                    }

                    // 2. Inline Loop macOS `loop-exp` Experiment Board / `loop-job` Cards
                    if !experimentJobs.isEmpty {
                        RemoteExperimentCardView(experiments: experimentJobs)
                    } else if !opsJobs.isEmpty {
                        VStack(spacing: 10) {
                            ForEach(opsJobs) { job in
                                RemoteManagedJobCardView(job: job)
                            }
                        }
                    }

                    // 3. Blocker alert banner (if present)
                    if let blocker = task.blocker {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(blocker.code.replacingOccurrences(of: "_", with: " "))
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(LoopPalette.warning)
                            RemoteMarkdownView(markdown: blocker.message)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(LoopPalette.warning.opacity(0.08))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(LoopPalette.warning.opacity(0.24), lineWidth: 0.75)
                        )
                    }

                    // 4. Structured WAITING_INPUT decision options
                    if let pending = task.effectivePendingQuestion {
                        decisionSection(pending)
                    }

                    // 5. Live Step Plan Checklist (`Plan · X/Y`)
                    if !snap.planSteps.isEmpty {
                        planSection(snap.planSteps)
                    }

                    // 6. Coalesced Live Execution Feed (`Explored 3 files`, `Ran 2 commands`, zero raw `Tool result`)
                    if !snap.executionFeed.isEmpty {
                        executionFeedSection(snap.executionFeed)
                    }

                    // 7. Live pulse status bar while running
                    if task.remoteStatus.isLive,
                       let liveStatus = snap.liveHeadline ?? task.cleanLiveActivityLabel {
                        liveActivityPill(liveStatus)
                    }

                    // 8. Federated remote terminal stream fallback when native activity lives on a peer node
                    if activityUnavailableOnHub,
                       let paneText = liveInlinePane?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !paneText.isEmpty {
                        inlineTerminalCard(paneText)
                    }

                    // 9. Streaming / Final Assistant Output (Markdown + Tables)
                    let outputMarkdown: String? = {
                        if !snap.assistantEntries.isEmpty {
                            return snap.assistantEntries.map(\.markdown).joined(separator: "\n\n")
                        }
                        if let summary = task.finalResult?.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !summary.isEmpty {
                            return summary
                        }
                        return nil
                    }()

                    if let outputMarkdown {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("OUTPUT")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .tracking(0.4)
                            RemoteMarkdownView(markdown: outputMarkdown)
                        }
                    }

                    Spacer().frame(height: 92)
                }
                .padding(.horizontal, 18)
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .preference(
                                key: DetailScrollOffsetKey.self,
                                value: geo.frame(in: .named("detailScroll")).minY
                            )
                    }
                )
            }
            .coordinateSpace(name: "detailScroll")
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        if abs(value.translation.height) > abs(value.translation.width) {
                            hideInputWhileScrolling()
                        }
                    }
            )
            .onPreferenceChange(DetailScrollOffsetKey.self) { newOffset in
                handleScrollOffsetChange(newOffset)
            }

            // Tap-outside backdrop for open RUNTIME drawer or `...` glass popover
            if showRuntimeDrawer || showActionPopover {
                Color.black.opacity(0.04)
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation(RemoteMotion.popover) {
                            showRuntimeDrawer = false
                            showActionPopover = false
                        }
                    }
                    .transition(.opacity)
            }

            // Floating Loop macOS-style top bar (`<` + `RUNTIME` pill + `terminal` + `...`)
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        triggerLightHaptic()
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                            .background(LinearGlassCircle())
                    }
                    .buttonStyle(RemoteBouncyButtonStyle())

                    RemoteRuntimeBarView(task: task, isExpanded: $showRuntimeDrawer)
                        .onChange(of: showRuntimeDrawer) { _, expanded in
                            if expanded { showActionPopover = false }
                        }

                    Button {
                        triggerLightHaptic()
                        withAnimation(RemoteMotion.popover) {
                            showRuntimeDrawer = false
                            showActionPopover = false
                        }
                        showPaneSheet = true
                        Task { await loadPane() }
                    } label: {
                        Image(systemName: "terminal")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                            .background(LinearGlassCircle())
                    }
                    .buttonStyle(RemoteBouncyButtonStyle())

                    Button {
                        triggerLightHaptic()
                        withAnimation(RemoteMotion.popover) {
                            showRuntimeDrawer = false
                            showActionPopover.toggle()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(showActionPopover ? LoopPalette.accent : Color.primary)
                            .frame(width: 36, height: 36)
                            .background(LinearGlassCircle())
                    }
                    .buttonStyle(RemoteBouncyButtonStyle())
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)

                if showRuntimeDrawer {
                    RemoteRuntimeDrawerView(task: task)
                        .padding(.horizontal, 14)
                        .transition(.opacity.combined(with: .scale(scale: 0.93, anchor: .top)).combined(with: .move(edge: .top)))
                }

                if showActionPopover {
                    HStack {
                        Spacer()
                        detailActionPopover
                            .padding(.trailing, 14)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.88, anchor: .topTrailing)))
                }

                Spacer()
            }

            // Unified Gemini iOS-style floating glass input bar (auto-hides while scrolling)
            if shouldShowComposer {
                RemoteGeminiInputBar(
                    placeholder: task.remoteStatus == .waitingInput ? "回复以继续任务…" : "向当前任务发送指令…",
                    text: $customReply,
                    isFocused: $replyFocused,
                    isSubmitting: isSubmittingAction,
                    leadingIcon: "plus",
                    leadingActive: showActionPopover,
                    onLeadingTap: {
                        withAnimation(RemoteMotion.popover) {
                            showRuntimeDrawer = false
                            showActionPopover.toggle()
                        }
                    },
                    onSend: {
                        let trimmed = customReply.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        Task {
                            await performSendInput(trimmed)
                            customReply = ""
                        }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
                .transition(.move(edge: .bottom).combined(with: .scale(scale: 0.94, anchor: .bottom)).combined(with: .opacity))
            }
        }
        .animation(RemoteMotion.popover, value: shouldShowComposer)
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .sheet(isPresented: $showPaneSheet) {
            paneSheet
        }
        .confirmationDialog("Cancel task?", isPresented: $showCancelConfirm, titleVisibility: .visible) {
            Button("Cancel Task", role: .destructive) {
                Task { await performCancel() }
            }
            Button("Keep Running", role: .cancel) {}
        }
        .onChange(of: store.lastSyncedAt) { _, _ in
            if let live = store.liveSnapshot(for: task.taskRef) {
                mergeSnapshotFromStore(live)
            }
        }
        .task(id: task.taskRef) {
            await runLiveDetailAndActivityLoop()
        }
        .onDisappear {
            scrollRestoreTask?.cancel()
        }
    }

    // MARK: - Header & Live Transcript Sections

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if task.remoteStatus.isLive {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(LoopPalette.success)
                            .frame(width: 6, height: 6)
                        Text("LIVE")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(LoopPalette.success)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(LoopPalette.success.opacity(0.12)))
                }

                Text(task.normalizedNodeID)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(ProviderDisplay.name(for: task.routing.provider.identifier ?? task.routing.surface.identifier))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)

                if let progress = task.progressPercent, progress > 0, task.remoteStatus != .completed {
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text("\(Int(progress.rounded()))%")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced).monospacedDigit())
                        .foregroundStyle(LoopPalette.accent)
                }

                if store.isArchived(task) {
                    Text("· Archived")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            Text(task.remoteDisplayTitle)
                .font(.system(size: 20, weight: .bold))
                .tracking(-0.2)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func promptCard(_ prompt: String) -> some View {
        let isLong = prompt.count > 180 || prompt.components(separatedBy: .newlines).count > 4
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("PROMPT")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .tracking(0.4)
                Spacer()
                if isLong {
                    Button {
                        withAnimation(RemoteMotion.rowAction) {
                            expandPrompt.toggle()
                        }
                    } label: {
                        Text(expandPrompt ? "Collapse" : "More")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(LoopPalette.accent)
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(prompt)
                .font(.system(size: 14))
                .foregroundStyle(.primary.opacity(0.88))
                .lineSpacing(3)
                .lineLimit(isLong && !expandPrompt ? 4 : nil)
                .textSelection(.enabled)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
        )
    }

    private func planSection(_ steps: [RemotePlanStep]) -> some View {
        let doneCount = steps.filter { $0.state == .completed }.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("PLAN")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .tracking(0.4)
                Spacer()
                Text("\(doneCount)/\(steps.count)")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced).monospacedDigit())
                    .foregroundStyle(LoopPalette.accent)
            }

            VStack(alignment: .leading, spacing: 7) {
                ForEach(steps) { step in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Group {
                            switch step.state {
                            case .completed:
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(LoopPalette.accent)
                            case .inProgress:
                                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                                    .foregroundStyle(LoopPalette.warning)
                            case .pending:
                                Image(systemName: "circle")
                                    .foregroundStyle(Color.secondary.opacity(0.45))
                            }
                        }
                        .font(.system(size: 13.5, weight: .medium))

                        Text(step.title)
                            .font(.system(size: 13.5, weight: step.state == .inProgress ? .semibold : .regular))
                            .foregroundStyle(step.state == .completed ? .secondary : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.primary.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.75)
            )
        }
    }

    private func executionFeedSection(_ items: [RemoteExecutionFeedItem]) -> some View {
        let shouldFold = items.count > 6 && !expandAllSteps
        let displayed: [RemoteExecutionFeedItem] = shouldFold
            ? Array(items.prefix(2)) + Array(items.suffix(3))
            : items
        let hiddenCount = max(0, items.count - 5)

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("EXECUTION")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .tracking(0.4)
                Spacer()
                if items.count > 6 {
                    Button {
                        withAnimation(RemoteMotion.rowAction) {
                            expandAllSteps.toggle()
                        }
                    } label: {
                        Text(expandAllSteps ? "Fold" : "\(items.count) steps")
                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(LoopPalette.accent)
                    }
                    .buttonStyle(.plain)
                }
            }

            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(displayed.enumerated()), id: \.element.id) { idx, item in
                    if shouldFold && idx == 2 {
                        Button {
                            withAnimation(RemoteMotion.rowAction) {
                                expandAllSteps = true
                            }
                        } label: {
                            Text("… \(hiddenCount) earlier steps …")
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 22)
                                .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: item.kind.symbolName)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(item.kind == .error ? LoopPalette.error : .secondary)
                            .frame(width: 14)

                        Text(item.label)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(item.kind == .error ? LoopPalette.error : .primary)

                        if let detail = item.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.system(size: 12.5, design: item.kind == .thinking ? .default : .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.primary.opacity(0.025))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.75)
            )
        }
    }

    private func liveActivityPill(_ statusText: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(statusText)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(LoopPalette.accent.opacity(0.06))
        )
    }

    private func inlineTerminalCard(_ captured: String) -> some View {
        let lines = captured
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .suffix(14)
            .joined(separator: "\n")

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("LIVE TERMINAL")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .tracking(0.4)
                Spacer()
                Button {
                    showPaneSheet = true
                    Task { await loadPane() }
                } label: {
                    Text("Full Pane")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(LoopPalette.accent)
                }
                .buttonStyle(.plain)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                Text(lines)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.86))
                    .textSelection(.enabled)
                    .padding(11)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
        }
    }

    // MARK: - Continuous Real-Time Detail + SSE Activity Sync Loop

    private func mergeSnapshotFromStore(_ fresh: ObservedTask) {
        let preservedJobs = fresh.jobs.isEmpty && !task.jobs.isEmpty ? task.jobs : fresh.jobs
        if preservedJobs != fresh.jobs {
            // Keep rich detail `jobs` until the next `fetchTaskDetail` completes
            task = ObservedTask(
                schemaVersion: fresh.schemaVersion,
                taskRef: fresh.taskRef,
                executionRef: fresh.executionRef ?? task.executionRef,
                project: fresh.project,
                title: fresh.title,
                host: fresh.host,
                state: fresh.state,
                stage: fresh.stage,
                executionState: fresh.executionState,
                executionStage: fresh.executionStage,
                model: fresh.model,
                reasoning: fresh.reasoning,
                currentActivity: fresh.currentActivity,
                blocker: fresh.blocker,
                timestamps: fresh.timestamps,
                elapsedSeconds: fresh.elapsedSeconds ?? task.elapsedSeconds,
                codexRunning: fresh.codexRunning,
                retryRequired: fresh.retryRequired,
                mutationBoundary: fresh.mutationBoundary,
                routing: fresh.routing,
                phases: fresh.phases,
                progressPercent: fresh.progressPercent,
                progressBasis: fresh.progressBasis,
                recentEvents: fresh.recentEvents,
                hostOperations: fresh.hostOperations,
                hostOperationsHasMore: fresh.hostOperationsHasMore,
                finalResult: fresh.finalResult ?? task.finalResult,
                artifacts: fresh.artifacts,
                artifactsStatus: fresh.artifactsStatus,
                menuState: fresh.menuState,
                observationId: fresh.observationId,
                nativeConversation: fresh.nativeConversation,
                codexUri: fresh.codexUri,
                observationFreshness: fresh.observationFreshness,
                observationLivenessReason: fresh.observationLivenessReason,
                observationLivenessValidUntil: fresh.observationLivenessValidUntil,
                executionMode: fresh.executionMode,
                tmuxSession: fresh.tmuxSession,
                attachCommand: fresh.attachCommand,
                attachNewCommand: fresh.attachNewCommand,
                parentTaskId: fresh.parentTaskId,
                pendingQuestion: fresh.pendingQuestion ?? task.pendingQuestion,
                jobs: preservedJobs,
                capsuleId: fresh.capsuleId,
                capsuleName: fresh.capsuleName,
                callbackChat: fresh.callbackChat,
                readOnly: fresh.readOnly
            )
        } else {
            task = fresh
        }
    }

    private func acceptActivityPage(_ page: RemoteActivityPage) {
        if page.availability == "UNAVAILABLE" {
            activityUnavailableOnHub = true
            return
        }
        activityUnavailableOnHub = false
        if !page.items.isEmpty {
            var byID = Dictionary(uniqueKeysWithValues: activityMessages.map { ($0.id, $0) })
            for item in page.items where item.revision >= (byID[item.id]?.revision ?? -1) {
                byID[item.id] = item
            }
            let merged = byID.values.sorted { ($0.ordinal, $0.id) < ($1.ordinal, $1.id) }
            if merged != activityMessages {
                activityMessages = Array(merged.suffix(400))
            }
        }
        if let next = page.nextCursor, !next.isEmpty {
            activityCursor = next
        }
    }

    private func runLiveDetailAndActivityLoop() async {
        // 1. Immediate fresh detail fetch
        if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
            task = fresh
        }

        // 2. Initial activity fetch if executionRef exists
        if let execRef = task.executionRef, !execRef.isEmpty {
            if let page = try? await store.fetchActivity(taskRef: task.taskRef, executionRef: execRef, after: nil, limit: 240) {
                acceptActivityPage(page)
            }
        } else {
            activityUnavailableOnHub = true
        }

        if activityUnavailableOnHub, task.remoteStatus.isLive {
            if let snap = try? await store.fetchPane(taskRef: task.taskRef, lines: 48) {
                liveInlinePane = snap.captured
            }
        }

        // 3. Concurrent SSE activity stream + 2s detail/job heartbeat while live
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                while !Task.isCancelled {
                    let live = task.remoteStatus.isLive || task.remoteStatus == .waitingInput
                    guard live else { break }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled else { break }
                    if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                        task = fresh
                    }
                    if activityUnavailableOnHub {
                        if let snap = try? await store.fetchPane(taskRef: task.taskRef, lines: 48) {
                            liveInlinePane = snap.captured
                        }
                    }
                }
            }

            group.addTask { @MainActor in
                while !Task.isCancelled {
                    let live = task.remoteStatus.isLive || task.remoteStatus == .waitingInput
                    guard live else { break }
                    guard !activityUnavailableOnHub,
                          let execRef = task.executionRef,
                          !execRef.isEmpty else {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        continue
                    }

                    if let stream = await store.streamActivity(
                        taskRef: task.taskRef,
                        executionRef: execRef,
                        after: activityCursor,
                        limit: 200
                    ) {
                        do {
                            for try await page in stream {
                                guard !Task.isCancelled else { return }
                                acceptActivityPage(page)
                                if activityUnavailableOnHub { break }
                            }
                            try? await Task.sleep(nanoseconds: 250_000_000)
                            continue
                        } catch {
                            // Fall through to HTTP delta poll on proxy/cellular timeout
                        }
                    }

                    try? await Task.sleep(nanoseconds: 1_400_000_000)
                    guard !Task.isCancelled else { break }
                    if let page = try? await store.fetchActivity(
                        taskRef: task.taskRef,
                        executionRef: execRef,
                        after: activityCursor,
                        limit: 200
                    ) {
                        acceptActivityPage(page)
                    }
                }

                // Final tail sweep once task transitions to terminal
                if !Task.isCancelled,
                   !activityUnavailableOnHub,
                   let execRef = task.executionRef,
                   !execRef.isEmpty,
                   let page = try? await store.fetchActivity(
                       taskRef: task.taskRef,
                       executionRef: execRef,
                       after: activityCursor,
                       limit: 200
                   ) {
                    acceptActivityPage(page)
                }
            }
        }
    }

    // MARK: - Scroll-Aware Auto-Hide Logic

    private func handleScrollOffsetChange(_ newOffset: CGFloat) {
        guard let previous = lastScrollOffset else {
            lastScrollOffset = newOffset
            return
        }
        let delta = abs(newOffset - previous)
        lastScrollOffset = newOffset

        guard delta > 2.0 else { return }
        hideInputWhileScrolling()
    }

    private func hideInputWhileScrolling() {
        guard !replyFocused else { return }

        if !isInputHiddenForScroll {
            withAnimation(RemoteMotion.popover) {
                isInputHiddenForScroll = true
            }
        }

        scrollRestoreTask?.cancel()
        scrollRestoreTask = Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(RemoteMotion.popover) {
                    isInputHiddenForScroll = false
                }
            }
        }
    }

    // MARK: - Unified Translucent Liquid Glass Detail Overflow Popover

    private var detailActionPopover: some View {
        RemoteGlassPopoverContainer(maxWidth: 244) {
            RemotePopoverSectionHeader(title: "\(task.taskRef) · \(task.normalizedNodeID)")

            RemotePopoverRow(title: "Runtime Telemetry", icon: "gauge.with.dots.needle.67percent") {
                withAnimation(RemoteMotion.popover) {
                    showActionPopover = false
                    showRuntimeDrawer = true
                }
            }

            RemotePopoverRow(title: "Peek Terminal Pane", icon: "terminal") {
                withAnimation(RemoteMotion.popover) {
                    showActionPopover = false
                    showPaneSheet = true
                }
                Task { await loadPane() }
            }

            RemotePopoverRow(title: "Refresh Task", icon: "arrow.clockwise") {
                withAnimation(RemoteMotion.popover) { showActionPopover = false }
                Task {
                    if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                        withAnimation(RemoteMotion.rowAction) { task = fresh }
                    }
                    if let execRef = task.executionRef, !execRef.isEmpty,
                       let page = try? await store.fetchActivity(taskRef: task.taskRef, executionRef: execRef, after: activityCursor) {
                        acceptActivityPage(page)
                    }
                }
            }

            if task.canRemoteArchive {
                RemotePopoverDivider()
                let archived = store.isArchived(task)
                RemotePopoverRow(
                    title: archived ? "Unarchive Task" : "Archive Task",
                    icon: archived ? "tray.and.arrow.up" : "archivebox"
                ) {
                    withAnimation(RemoteMotion.popover) {
                        showActionPopover = false
                    }
                    if archived {
                        store.unarchiveTask(task)
                        actionFeedback = "Restored from archive"
                    } else {
                        store.archiveTask(task)
                        dismiss()
                    }
                }
            }

            if task.remoteStatus.isLive {
                RemotePopoverDivider()
                RemotePopoverRow(title: "Cancel Task", icon: "stop.circle", destructive: true) {
                    withAnimation(RemoteMotion.popover) {
                        showActionPopover = false
                        showCancelConfirm = true
                    }
                }
            }
        }
    }

    // MARK: - Decision Options Section

    private func decisionSection(_ pending: PendingQuestion) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(pending.effectiveQuestions) { item in
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.header?.isEmpty == false ? item.header!.uppercased() : "DECISION")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(LoopPalette.accent)
                        .tracking(0.4)

                    Text(item.question)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineSpacing(3)

                    VStack(spacing: 7) {
                        ForEach(item.options) { option in
                            let recommended = StructuredOptionParser.isRecommended(option)
                            Button {
                                Task { await performSendInput(option.label) }
                            } label: {
                                HStack(alignment: .center, spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2.5) {
                                        Text(option.label)
                                            .font(.system(size: 14.5, weight: recommended ? .semibold : .medium))
                                            .foregroundStyle(.primary)
                                            .multilineTextAlignment(.leading)
                                        if let desc = option.description, !desc.isEmpty {
                                            Text(desc)
                                                .font(.system(size: 12.5))
                                                .foregroundStyle(.secondary)
                                                .multilineTextAlignment(.leading)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    Image(systemName: "arrow.up.circle.fill")
                                        .font(.system(size: 19))
                                        .foregroundStyle(recommended ? LoopPalette.accent : Color.secondary.opacity(0.45))
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(recommended ? LoopPalette.accent.opacity(0.08) : Color.primary.opacity(0.035))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(
                                            recommended ? LoopPalette.accent.opacity(0.28) : Color.primary.opacity(0.07),
                                            lineWidth: 0.75
                                        )
                                )
                            }
                            .buttonStyle(RemoteBouncyButtonStyle(pressedScale: 0.98))
                            .disabled(isSubmittingAction)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Peek Pane Sheet

    private var paneSheet: some View {
        NavigationStack {
            Group {
                if isLoadingPane && paneSnapshot == nil {
                    ProgressView()
                } else {
                    ScrollView([.vertical, .horizontal]) {
                        Text(paneSnapshot?.captured ?? "No pane output")
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(.primary.opacity(0.9))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                    .background(linearCanvasBackground)
                }
            }
            .navigationTitle("Terminal Pane")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { showPaneSheet = false }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await loadPane() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private var linearCanvasBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        LoopPalette.canvas
        #endif
    }

    private func triggerLightHaptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    private func loadPane() async {
        isLoadingPane = true
        defer { isLoadingPane = false }
        paneSnapshot = try? await store.fetchPane(taskRef: task.taskRef, lines: 120)
    }

    private func performSendInput(_ text: String) async {
        isSubmittingAction = true
        defer { isSubmittingAction = false }
        do {
            _ = try await store.sendInput(taskRef: task.taskRef, input: text)
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
            withAnimation(RemoteMotion.rowAction) {
                actionFeedback = "Input sent"
            }
            if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                withAnimation(RemoteMotion.rowAction) {
                    task = fresh
                }
            }
        } catch {
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            #endif
            actionFeedback = error.localizedDescription
        }
    }

    private func performCancel() async {
        isSubmittingAction = true
        defer { isSubmittingAction = false }
        do {
            _ = try await store.cancelTask(taskRef: task.taskRef)
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            #endif
            withAnimation(RemoteMotion.rowAction) {
                actionFeedback = "Cancellation requested"
            }
            if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                withAnimation(RemoteMotion.rowAction) {
                    task = fresh
                }
            }
        } catch {
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            #endif
            actionFeedback = error.localizedDescription
        }
    }
}
