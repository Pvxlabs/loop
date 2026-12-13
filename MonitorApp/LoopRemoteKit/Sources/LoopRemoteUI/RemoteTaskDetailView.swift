import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Restored Loop macOS-inspired task detail layout powered by native iOS 26 / 27 Liquid Glass:
/// - Floating top bar (`<` + `RUNTIME` master capsule + `terminal` + native morphing `...` `Menu`) inside `.safeAreaBar(edge: .top)` + `GlassEffectContainer`
/// - Full 120Hz native iOS interactive left-edge swipe-back gesture preserved via `InteractivePopGestureEnabler`
/// - Pure `systemBackground` Linear content canvas & subtle semantic content cards (`PROMPT`, `LOOP-EXP`, `PLAN`, `EXECUTION`, `OUTPUT`)
/// - Unified single-capsule Gemini-style bottom Liquid Glass input bar inside `.safeAreaBar(edge: .bottom)` with zero scroll-offset `PreferenceKey` jank.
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
    @State private var showPaneSheet = false
    @State private var showCancelConfirm = false
    @State private var paneSnapshot: RemotePaneSnapshot?
    @State private var isLoadingPane = false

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

    private var canSendReply: Bool {
        task.remoteStatus == .waitingInput || task.remoteStatus.isLive
    }

    public var body: some View {
        let snap = transcript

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
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)

            // Tap-outside dismiss layer when floating RUNTIME telemetry drawer is expanded
            if showRuntimeDrawer {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation(RemoteMotion.smooth) {
                            showRuntimeDrawer = false
                        }
                    }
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
                    placeholder: task.remoteStatus == .waitingInput ? "回复以继续任务…" : "向当前任务发送指令…",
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
                        Task {
                            await performSendInput(trimmed)
                            customReply = ""
                        }
                    }
                )
            }
        }
        .sheet(isPresented: $showPaneSheet) {
            paneSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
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
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        RemoteHaptics.lightImpact()
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Back")

                    RemoteRuntimeBarView(task: task, isExpanded: $showRuntimeDrawer)

                    Button {
                        RemoteHaptics.lightImpact()
                        showRuntimeDrawer = false
                        showPaneSheet = true
                        Task { await loadPane() }
                    } label: {
                        Image(systemName: "terminal")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Terminal Pane")

                    Menu {
                        detailMenuItems
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                            .contentShape(Circle())
                    }
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Actions")
                }

                if showRuntimeDrawer {
                    RemoteRuntimeDrawerView(task: task)
                        .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .top)).combined(with: .move(edge: .top)))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 6)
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
                showPaneSheet = true
                Task { await loadPane() }
            } label: {
                Label("Peek Terminal Pane", systemImage: "terminal")
            }

            Button {
                Task {
                    if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                        withAnimation(RemoteMotion.rowAction) { task = fresh }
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

            if let attach = task.attachNewCommand ?? task.attachCommand ?? task.tmuxSession.map({ "tmux new -As \($0)" }),
               !attach.isEmpty {
                Button {
                    copyToPasteboard(attach)
                } label: {
                    Label("Copy tmux Command", systemImage: "apple.terminal")
                }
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
        if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
            task = fresh
        }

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

    // MARK: - Peek Pane Sheet

    private var paneSheet: some View {
        NavigationStack {
            Group {
                if isLoadingPane && paneSnapshot == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView([.vertical, .horizontal]) {
                        Text(paneSnapshot?.captured ?? "No pane output")
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(.primary.opacity(0.9))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                }
            }
            .background(RemoteSemanticSurface.canvas)
            .navigationTitle("Terminal Pane")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { showPaneSheet = false }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await loadPane() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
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
            RemoteHaptics.success()
            withAnimation(RemoteMotion.snappy) {
                actionFeedback = "Input sent"
            }
            if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                withAnimation(RemoteMotion.snappy) {
                    task = fresh
                }
            }
        } catch {
            RemoteHaptics.error()
            actionFeedback = error.localizedDescription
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
                    task = fresh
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
