import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Restored Loop macOS-inspired task detail layout powered by native iOS 26 / 27 Liquid Glass:
/// - Floating top bar (`<` + `RUNTIME` master capsule + native morphing `...` `Menu`) inside `.safeAreaBar(edge: .top)` + `GlassEffectContainer`
/// - Full 120Hz native iOS interactive left-edge swipe-back gesture preserved via `InteractivePopGestureEnabler`
/// - Pure `systemBackground` Linear content canvas & subtle semantic content cards (`PROMPT`, `LOOP-EXP`, `PLAN`, `EXECUTION`, `OUTPUT`)
/// - Unified single-capsule Gemini-style bottom Liquid Glass input bar inside `.safeAreaBar(edge: .bottom)` with zero scroll-offset `PreferenceKey` jank.
public struct RemoteTaskDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: RemoteHubStore
    let initialTask: ObservedTask

    @State private var task: ObservedTask
    @State private var priorTurns: [ObservedTask] = []
    @State private var priorTurnActivities: [String: [RemoteActivityMessage]] = [:]
    @State private var priorTurnTranscripts: [String: RemoteTranscriptSnapshot] = [:]
    @State private var expandedPriorPrompts: Set<String> = []
    @State private var activityMessages: [RemoteActivityMessage] = []
    @State private var cachedTranscript = RemoteTranscriptSnapshot()
    @State private var activityCursor: String? = nil
    @State private var activityUnavailableOnHub = false
    @State private var expandPrompt = false
    @State private var expandAllSteps = false
    @State private var expandBlockerDetails = false

    @State private var customReply: String = ""
    @State private var pendingLiveReply: String? = nil
    @State private var isSubmittingAction = false
    @State private var actionFeedback: String?
    @State private var showRuntimeDrawer = false
    @State private var showCancelConfirm = false

    @FocusState private var replyFocused: Bool

    public init(store: RemoteHubStore, initialTask: ObservedTask) {
        self.store = store
        self.initialTask = initialTask
        self._task = State(initialValue: initialTask)
    }

    private var allTurns: [ObservedTask] {
        priorTurns + [task]
    }

    private var threadJobs: [ManagedJob] {
        var byRef: [String: ManagedJob] = [:]
        var order: [String] = []
        for turn in allTurns {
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
        RemoteManagedJobCanon.canonicalJobs(from: threadJobs)
            .filter { $0.isExperiment && $0.shouldDisplayInPanel }
    }

    private var threadTitle: String {
        priorTurns.first?.remoteDisplayTitle ?? store.threadTitle(for: task)
    }

    private var canSendReply: Bool {
        task.readOnly != true && task.observationId == nil
    }

    private var inputPlaceholder: String {
        if task.remoteStatus == .waitingInput {
            return "回复以继续任务…"
        }
        if task.remoteStatus.isLive {
            return "向当前任务发送指令…"
        }
        return "继续追问或发送新指令…"
    }

    private func rebuildCachedTranscript(for targetTask: ObservedTask, messages: [RemoteActivityMessage]) {
        let next = RemoteTranscriptBuilder.build(
            from: messages,
            isTerminal: !targetTask.remoteStatus.isLive,
            hasBlocker: targetTask.blocker != nil
        )
        if next != cachedTranscript {
            cachedTranscript = next
        }
    }

    private func applyTaskUpdate(_ next: ObservedTask) {
        let prevTerminal = !task.remoteStatus.isLive
        let prevHasBlocker = task.blocker != nil
        task = next
        let nextTerminal = !next.remoteStatus.isLive
        let nextHasBlocker = next.blocker != nil
        if (prevTerminal != nextTerminal || prevHasBlocker != nextHasBlocker) && !activityMessages.isEmpty {
            rebuildCachedTranscript(for: next, messages: activityMessages)
        }
    }

    public var body: some View {
        let snap = cachedTranscript

        ZStack(alignment: .top) {
            RemoteSemanticSurface.canvas.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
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

                    // 0. Earlier conversation turns in the same thread (parentTaskId / tmux_session chain)
                    if !priorTurns.isEmpty {
                        ForEach(Array(priorTurns.enumerated()), id: \.element.taskRef) { idx, prior in
                            priorTurnSection(prior, turnNumber: idx + 1)
                        }

                        turnDivider(
                            turnNumber: priorTurns.count + 1,
                            title: task.remoteDisplayTitle,
                            status: task.remoteStatus
                        )
                    }

                    // 1. User Prompt (cleanly unwrapped, collapsible when long)
                    if let firstPrompt = snap.userPrompts.last ?? store.optimisticPrompt(for: task.taskRef) {
                        promptCard(firstPrompt)
                    }

                    // 2. Inline Loop macOS `loop-exp` Experiment Board ONLY (`loop-job` ops stay tucked in top RUNTIME drawer)
                    if !experimentJobs.isEmpty {
                        RemoteExperimentCardView(experiments: experimentJobs)
                    }

                    // 3. Blocker alert banner (if present)
                    if let blocker = task.blocker {
                        blockerCard(code: blocker.code, message: blocker.message)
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
                                .equatable()
                        }
                    }

                    // 10. 0ms optimistic live reply bubble while background send_input is in flight
                    if let pendingReply = pendingLiveReply {
                        promptCard(pendingReply)
                        liveActivityPill("正在发送到 \(task.normalizedNodeID)…")
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)

            // Tap-outside dismiss layer + floating RUNTIME drawer overlay (decoupled from safeAreaBar so expanding Ops never shifts or freezes layout)
            if showRuntimeDrawer {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .zIndex(15)
                    .onTapGesture {
                        withAnimation(RemoteMotion.snappy) {
                            showRuntimeDrawer = false
                        }
                    }

                RemoteRuntimeDrawerView(task: task, jobs: threadJobs)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .zIndex(20)
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .background(InteractivePopGestureEnabler())
        #endif
        .safeAreaBar(edge: .top) {
            floatingTopMasterBar
        }
        .safeAreaBar(edge: .bottom) {
            if canSendReply {
                RemoteNativeGlassInputBar(
                    placeholder: inputPlaceholder,
                    text: $customReply,
                    isFocused: $replyFocused,
                    isSubmitting: isSubmittingAction,
                    leadingIcon: "plus",
                    leadingMenu: {
                        detailMenuItems
                    },
                    onSend: {
                        let trimmed = customReply.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        customReply = ""
                        replyFocused = false
                        Task {
                            await performSendInput(trimmed)
                        }
                    }
                )
            }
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
    }

    // MARK: - Restored Loop macOS-Style Floating Top Bar (Genuine iOS 27 Liquid Glass)

    private var floatingTopMasterBar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    RemoteHaptics.lightImpact()
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Back")

                RemoteRuntimeBarView(
                    task: task,
                    turns: allTurns,
                    jobs: threadJobs,
                    threadTitle: threadTitle,
                    isExpanded: $showRuntimeDrawer
                )

                Menu {
                    detailMenuItems
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Actions")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 0)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var detailMenuItems: some View {
        Section("\(task.taskRef) · \(task.normalizedNodeID)") {
            Button {
                withAnimation(RemoteMotion.smooth) {
                    showRuntimeDrawer.toggle()
                }
            } label: {
                Label(
                    showRuntimeDrawer ? "Hide Runtime Telemetry" : "Runtime Telemetry",
                    systemImage: "gauge.with.dots.needle.67percent"
                )
            }

            Button {
                Task {
                    if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                        withAnimation(RemoteMotion.rowAction) { applyTaskUpdate(fresh) }
                    }
                    if let execRef = task.executionRef, !execRef.isEmpty,
                       let page = try? await store.fetchActivity(taskRef: task.taskRef, executionRef: execRef, after: activityCursor) {
                        acceptActivityPage(page)
                    }
                }
            } label: {
                Label("Refresh Task", systemImage: "arrow.clockwise")
            }
        }

        Section {
            Button {
                copyToPasteboard(task.taskRef)
            } label: {
                Label("Copy Task ID", systemImage: "doc.on.doc")
            }
        }

        if task.canRemoteArchive {
            Section {
                let archived = store.isArchived(task)
                Button {
                    if archived {
                        store.unarchiveTask(task)
                        actionFeedback = "Restored from archive"
                    } else {
                        store.archiveTask(task)
                        dismiss()
                    }
                } label: {
                    Label(
                        archived ? "Unarchive Task" : "Archive Task",
                        systemImage: archived ? "tray.and.arrow.up" : "archivebox"
                    )
                }
            }
        }

        if task.remoteStatus.isLive {
            Section {
                Button(role: .destructive) {
                    showCancelConfirm = true
                } label: {
                    Label("Cancel Task", systemImage: "stop.circle")
                }
            }
        }
    }

    // MARK: - Header & Live Transcript Sections (Restored Original Linear Card Styling)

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

                if !priorTurns.isEmpty {
                    Text("· \(priorTurns.count + 1) turns")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if store.isArchived(task) {
                    Text("· Archived")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            Text(priorTurns.first?.remoteDisplayTitle ?? store.threadTitle(for: task))
                .font(.system(size: 20, weight: .bold))
                .tracking(-0.2)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func turnDivider(turnNumber: Int, title: String, status: RemoteTaskStatus) -> some View {
        HStack(spacing: 7) {
            LinearStatusGlyph(status: status, size: 12)
            Text("TURN \(turnNumber)")
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
                .tracking(0.4)
            Text("·")
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private func priorTurnSection(_ prior: ObservedTask, turnNumber: Int) -> some View {
        let priorSnap = priorTurnTranscripts[prior.taskRef] ?? RemoteTranscriptSnapshot()
        let priorOutput: String? = {
            if !priorSnap.assistantEntries.isEmpty {
                return priorSnap.assistantEntries.map(\.markdown).joined(separator: "\n\n")
            }
            if let summary = prior.finalResult?.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
               !summary.isEmpty {
                return summary
            }
            return nil
        }()

        VStack(alignment: .leading, spacing: 12) {
            if turnNumber > 1 {
                turnDivider(turnNumber: turnNumber, title: prior.remoteDisplayTitle, status: prior.remoteStatus)
            }

            if let prompt = priorSnap.userPrompts.last {
                priorPromptCard(prompt, turnRef: prior.taskRef)
            }

            if let priorOutput {
                VStack(alignment: .leading, spacing: 8) {
                    Text("OUTPUT")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .tracking(0.4)
                    RemoteMarkdownView(markdown: priorOutput)
                        .equatable()
                }
            } else if let blocker = prior.blocker {
                blockerCard(code: blocker.code, message: blocker.message)
            }
        }
        .padding(.bottom, 6)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 0.5)
        }
    }

    private func priorPromptCard(_ prompt: String, turnRef: String) -> some View {
        let isLong = prompt.count > 180 || prompt.components(separatedBy: .newlines).count > 4
        let isExpanded = expandedPriorPrompts.contains(turnRef)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("PROMPT")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .tracking(0.4)
                Spacer()
                if isLong {
                    Button {
                        withAnimation(RemoteMotion.snappy) {
                            if isExpanded {
                                expandedPriorPrompts.remove(turnRef)
                            } else {
                                expandedPriorPrompts.insert(turnRef)
                            }
                        }
                    } label: {
                        Text(isExpanded ? "Collapse" : "More")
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
                .lineLimit(isLong && !isExpanded ? 4 : nil)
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
                        withAnimation(RemoteMotion.snappy) {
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
                        withAnimation(RemoteMotion.snappy) {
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
                            withAnimation(RemoteMotion.snappy) {
                                expandAllSteps = true
                            }
                        } label: {
                            Text("… \(hiddenCount) earlier steps …")
                                .font(.system(size: 12, weight: .medium, design: .monospaced).monospacedDigit())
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

    private func blockerCard(code: String, message: String) -> some View {
        let lines = message
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let headline = lines.first ?? message
        let details = lines.dropFirst().joined(separator: "\n")

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(code.replacingOccurrences(of: "_", with: " "))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(LoopPalette.warning)
                Spacer()
                if !details.isEmpty {
                    Button {
                        withAnimation(RemoteMotion.snappy) {
                            expandBlockerDetails.toggle()
                        }
                    } label: {
                        Text(expandBlockerDetails ? "Hide details" : "Details")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(LoopPalette.warning)
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(headline)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if expandBlockerDetails, !details.isEmpty {
                Text(details)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.top, 2)
            }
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

    // MARK: - Continuous Real-Time Detail + SSE Activity Sync Loop

    private func mergeSnapshotFromStore(_ fresh: ObservedTask) {
        let preservedJobs = fresh.jobs.isEmpty && !task.jobs.isEmpty ? task.jobs : fresh.jobs
        let merged: ObservedTask
        if preservedJobs != fresh.jobs {
            merged = ObservedTask(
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
            merged = fresh
        }
        applyTaskUpdate(merged)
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
            let merged = Array(byID.values.sorted { ($0.ordinal, $0.id) < ($1.ordinal, $1.id) }.suffix(400))
            if merged != activityMessages {
                activityMessages = merged
                rebuildCachedTranscript(for: task, messages: merged)
            }
        }
        if let next = page.nextCursor, !next.isEmpty {
            activityCursor = next
        }
    }

    private func loadPriorConversationTurns() async {
        var chain = store.conversationTurns(for: task, includeArchived: true)
        if let idx = chain.firstIndex(where: { $0.taskRef == task.taskRef }) {
            chain[idx] = task
        } else {
            chain.append(task)
        }

        // Walk up `parentTaskId` even if the ancestor aged out of the recent cache.
        var seenRefs = Set(chain.map(\.taskRef))
        for _ in 0..<8 {
            guard let parentRef = chain.first?.parentTaskId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !parentRef.isEmpty,
                  !seenRefs.contains(parentRef) else {
                break
            }
            if let parentTask = try? await store.fetchTaskDetail(parentRef) {
                chain.insert(parentTask, at: 0)
                seenRefs.insert(parentTask.taskRef)
            } else {
                break
            }
        }

        let earlier = chain.filter { $0.taskRef != task.taskRef }
        guard !earlier.isEmpty else {
            if !priorTurns.isEmpty { priorTurns = [] }
            return
        }

        // Fetch details & activities for all prior turns concurrently and commit once to avoid N layout jumps.
        let storeRef = store
        let hydrated = await withTaskGroup(
            of: (Int, ObservedTask, [RemoteActivityMessage], RemoteTranscriptSnapshot).self
        ) { group in
            for (idx, initialTurn) in earlier.enumerated() {
                group.addTask {
                    var turn = initialTurn
                    if turn.executionRef == nil || turn.finalResult == nil {
                        if let detailed = try? await storeRef.fetchTaskDetail(turn.taskRef) {
                            turn = detailed
                        }
                    }
                    var sortedMsgs: [RemoteActivityMessage] = []
                    if let execRef = turn.executionRef, !execRef.isEmpty,
                       let page = try? await storeRef.fetchActivity(taskRef: turn.taskRef, executionRef: execRef, after: nil, limit: 240),
                       !page.items.isEmpty {
                        sortedMsgs = page.items.sorted { ($0.ordinal, $0.id) < ($1.ordinal, $1.id) }
                    }
                    let snap = RemoteTranscriptBuilder.build(
                        from: sortedMsgs,
                        isTerminal: true,
                        hasBlocker: turn.blocker != nil
                    )
                    return (idx, turn, sortedMsgs, snap)
                }
            }

            var results: [(Int, ObservedTask, [RemoteActivityMessage], RemoteTranscriptSnapshot)] = []
            results.reserveCapacity(earlier.count)
            for await item in group {
                results.append(item)
            }
            return results.sorted { $0.0 < $1.0 }
        }

        guard !Task.isCancelled else { return }
        var finalTurns: [ObservedTask] = []
        finalTurns.reserveCapacity(hydrated.count)
        var nextActivities = priorTurnActivities
        var nextTranscripts = priorTurnTranscripts
        for (_, turn, msgs, snap) in hydrated {
            finalTurns.append(turn)
            if !msgs.isEmpty {
                nextActivities[turn.taskRef] = msgs
            }
            nextTranscripts[turn.taskRef] = snap
        }
        priorTurns = finalTurns
        priorTurnActivities = nextActivities
        priorTurnTranscripts = nextTranscripts
    }

    private func runLiveDetailAndActivityLoop() async {
        // Yield once so UINavigationController commits its first 120Hz push animation frame cleanly.
        await Task.yield()

        // Optimistic pending dispatch hasn't received its real Hub taskRef yet; wait for promotion.
        if task.taskRef.hasPrefix("tsk_pending_") {
            await loadPriorConversationTurns()
            return
        }

        let currentRef = task.taskRef
        let initialExecRef = task.executionRef

        // Fetch task detail, initial activity (when executionRef is already known), and prior turns in parallel!
        async let freshDetailReq: ObservedTask? = try? await store.fetchTaskDetail(currentRef)
        async let initialActivityReq: RemoteActivityPage? = {
            guard let execRef = initialExecRef, !execRef.isEmpty else { return nil }
            return try? await store.fetchActivity(taskRef: currentRef, executionRef: execRef, after: nil, limit: 240)
        }()
        async let priorTurnsWork: Void = loadPriorConversationTurns()

        let (freshDetail, initialActivity, _) = await (freshDetailReq, initialActivityReq, priorTurnsWork)
        guard !Task.isCancelled else { return }

        if let freshDetail {
            applyTaskUpdate(freshDetail)
        }

        if let initialActivity {
            acceptActivityPage(initialActivity)
        } else if let execRef = task.executionRef, !execRef.isEmpty {
            if let page = try? await store.fetchActivity(taskRef: task.taskRef, executionRef: execRef, after: nil, limit: 240) {
                acceptActivityPage(page)
            }
        } else {
            activityUnavailableOnHub = true
        }

        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                while !Task.isCancelled {
                    let live = task.remoteStatus.isLive || task.remoteStatus == .waitingInput
                    guard live else { break }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled else { break }
                    if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                        applyTaskUpdate(fresh)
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
                            .buttonStyle(.plain)
                            .disabled(isSubmittingAction)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func copyToPasteboard(_ value: String) {
        #if os(iOS)
        UIPasteboard.general.string = value
        RemoteHaptics.lightImpact()
        #endif
    }

    private func performSendInput(_ text: String) async {
        // 0ms immediate haptic & optimistic feedback; Hub/P620 latency runs asynchronously in background.
        RemoteHaptics.success()

        let isLiveOrWaiting = task.remoteStatus == .waitingInput || task.remoteStatus.isLive
        if isLiveOrWaiting {
            withAnimation(RemoteMotion.snappy) {
                pendingLiveReply = text
                actionFeedback = nil
            }
            do {
                _ = try await store.sendInput(taskRef: task.taskRef, input: text, node: task.normalizedNodeID)
                withAnimation(RemoteMotion.snappy) {
                    pendingLiveReply = nil
                    actionFeedback = "已发送"
                }
                if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                    withAnimation(RemoteMotion.snappy) {
                        applyTaskUpdate(fresh)
                    }
                }
            } catch {
                RemoteHaptics.error()
                withAnimation(RemoteMotion.snappy) {
                    pendingLiveReply = nil
                    if customReply.isEmpty { customReply = text }
                    actionFeedback = error.localizedDescription
                }
            }
            return
        }

        // Terminal task (completed / failed / cancelled): start a 0ms optimistic follow-up turn.
        let previousTask = task
        let previousMessages = activityMessages
        let previousTranscript = cachedTranscript
        let previousCursor = activityCursor
        let title = threadTitle

        let (optimisticChild, resolution) = store.submitFollowUpOptimistically(
            parentTask: previousTask,
            prompt: text,
            threadTitle: title
        )

        let optimisticMessages = [
            RemoteActivityMessage(
                id: "optimistic_user_\(optimisticChild.taskRef)",
                ordinal: 1,
                timestampMs: Int64(Date().timeIntervalSince1970 * 1000),
                kind: "user",
                text: text,
                role: "user",
                itemType: "message"
            )
        ]
        let optimisticTranscript = RemoteTranscriptBuilder.build(
            from: optimisticMessages,
            isTerminal: false,
            hasBlocker: false
        )

        withAnimation(RemoteMotion.snappy) {
            if !priorTurns.contains(where: { $0.taskRef == previousTask.taskRef }) {
                priorTurns.append(previousTask)
            }
            if !previousMessages.isEmpty {
                priorTurnActivities[previousTask.taskRef] = previousMessages
            }
            priorTurnTranscripts[previousTask.taskRef] = RemoteTranscriptBuilder.build(
                from: previousMessages,
                isTerminal: true,
                hasBlocker: previousTask.blocker != nil
            )
            task = optimisticChild
            activityMessages = optimisticMessages
            cachedTranscript = optimisticTranscript
            activityCursor = nil
            activityUnavailableOnHub = false
            actionFeedback = nil
        }

        switch await resolution.value {
        case .success(let response):
            let promoted = store.liveSnapshot(for: response.taskRef)
                ?? store.makeOptimisticTask(
                    taskRef: response.taskRef,
                    title: title,
                    node: response.node ?? previousTask.normalizedNodeID,
                    provider: response.provider ?? previousTask.routing.provider.identifier,
                    project: response.workspace ?? previousTask.project,
                    parentTaskId: previousTask.taskRef,
                    activity: "已提交至 \(response.node ?? previousTask.normalizedNodeID)，等待执行…",
                    readOnly: false
                )
            withAnimation(RemoteMotion.snappy) {
                applyTaskUpdate(promoted)
            }
        case .failure(let error):
            RemoteHaptics.error()
            withAnimation(RemoteMotion.snappy) {
                priorTurns.removeAll { $0.taskRef == previousTask.taskRef }
                task = previousTask
                activityMessages = previousMessages
                cachedTranscript = previousTranscript
                activityCursor = previousCursor
                if customReply.isEmpty { customReply = text }
                actionFeedback = error.localizedDescription
            }
        }
    }

    private func performCancel() async {
        isSubmittingAction = true
        defer { isSubmittingAction = false }
        do {
            _ = try await store.cancelTask(taskRef: task.taskRef)
            RemoteHaptics.warning()
            withAnimation(RemoteMotion.snappy) {
                actionFeedback = "Cancellation requested"
            }
            if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                withAnimation(RemoteMotion.snappy) {
                    applyTaskUpdate(fresh)
                }
            }
        } catch {
            RemoteHaptics.error()
            actionFeedback = error.localizedDescription
        }
    }
}

#if os(iOS)
/// Preserves UIKit's native 120Hz interactive left-edge swipe-to-pop parallax gesture
/// while `.toolbar(.hidden, for: .navigationBar)` is active on `RemoteTaskDetailView`.
private struct InteractivePopGestureEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> PopGestureHostController {
        PopGestureHostController()
    }

    func updateUIViewController(_ uiViewController: PopGestureHostController, context: Context) {}

    final class PopGestureHostController: UIViewController, UIGestureRecognizerDelegate {
        private weak var previousDelegate: UIGestureRecognizerDelegate?
        private weak var attachedNavigationController: UINavigationController?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let nav = navigationController,
                  let pop = nav.interactivePopGestureRecognizer else { return }
            attachedNavigationController = nav
            if pop.delegate !== self {
                previousDelegate = pop.delegate
                pop.delegate = self
            }
            pop.isEnabled = true
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if let nav = attachedNavigationController,
               let pop = nav.interactivePopGestureRecognizer,
               pop.delegate === self {
                pop.delegate = previousDelegate
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            (attachedNavigationController?.viewControllers.count ?? 0) > 1
        }
    }
}
#endif
