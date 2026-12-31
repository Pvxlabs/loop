import AppKit
import SwiftUI

// MARK: - New Task Home View (Codex Desktop style)

struct NewTaskHomeView: View {
    @ObservedObject var store: MonitorStore
    @EnvironmentObject var dispatch: DispatchStore

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 40)

            VStack(spacing: 14) {
                Image(systemName: "terminal")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(DS.Palette.textTertiary)
                Text("我们要构建什么？")
                    .interfaceFont(size: 24, weight: .semibold)
                    .foregroundStyle(DS.Palette.textPrimary)
            }
            .padding(.bottom, 32)

            Spacer(minLength: 24)

            TaskComposerCard(store: store, mode: .newTask)
                .frame(maxWidth: 680)
                .padding(.horizontal, 24)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DS.Palette.surface)
        .task {
            await dispatch.probeSelectedTargetIfNeeded()
        }
    }
}

// MARK: - Follow-up Dock View (bottom of existing task)

struct TaskFollowUpDockView: View {
    @ObservedObject var store: MonitorStore
    let task: ObservedTask
    var threadIdentity: String? = nil

    var body: some View {
        let resolvedThreadID = threadIdentity ?? store.threadIdentity(for: task)
        Group {
            if task.isExternalSession {
                HStack(spacing: 10) {
                    Image(systemName: "eye")
                        .font(.system(size: 11))
                        .foregroundStyle(DS.Palette.textTertiary)
                    Text("外部终端会话（只读）— 请在终端或 tmux 中继续交互")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                    Spacer()
                    if task.tmuxAttachCommand != nil {
                        OpenTmuxButton(task: task)
                    }
                }
                .frame(maxWidth: ActivityMarkdownView.readingWidth)
                .padding(.horizontal, 32)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(DS.Palette.surface)
            } else {
                TaskComposerCard(store: store, mode: .followUp(task, threadIdentity: resolvedThreadID))
                    .frame(maxWidth: 740)
                    .padding(.horizontal, 32)
                    .padding(.top, 4)
                    .padding(.bottom, 14)
                    .frame(maxWidth: .infinity)
                    .background(DS.Palette.surface)
            }
        }
    }
}

// MARK: - Composer (Dual-layer for New Task, ChatGPT-style single-line expanding pill for Follow-up)

struct ComposerDraftRestore: Equatable {
    let id: UUID
    let text: String
    let attachments: [ComposerAttachment]
    let capsuleID: String?
    let workspace: String?
    let readOnly: Bool

    init(
        id: UUID = UUID(),
        text: String,
        attachments: [ComposerAttachment] = [],
        capsuleID: String? = nil,
        workspace: String? = nil,
        readOnly: Bool = false
    ) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.capsuleID = capsuleID
        self.workspace = workspace
        self.readOnly = readOnly
    }

    var hasExplicitBinding: Bool {
        if readOnly {
            return true
        }
        if let capsuleID = capsuleID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !capsuleID.isEmpty,
           capsuleID.caseInsensitiveCompare("auto") != .orderedSame {
            return true
        }
        if let workspace = workspace?.trimmingCharacters(in: .whitespacesAndNewlines),
           !workspace.isEmpty {
            return true
        }
        return false
    }
}

struct PreparedNewTaskSubmission {
    let finalPrompt: String
    let finalAttachments: [ComposerAttachment]
    let rawDraftText: String
    let rawDraftAttachments: [ComposerAttachment]
    let submittedBinding: NewTaskSubmissionBinding
    let webTabID: UUID?
    let consumedPinIDs: Set<UUID>
    let consumedConsoleErrorIDs: Set<UUID>

    var hasWebContext: Bool {
        !consumedPinIDs.isEmpty || !consumedConsoleErrorIDs.isEmpty
    }
}

/// Reference-backed identity tracker stored inside SwiftUI `@State` so async submission
/// completion closures can observe live `targetTask` / thread switches across re-renders.
@MainActor
final class ComposerTargetIdentityTracker {
    var currentKey: String?
    var inFlightSubmissionID: UUID?
}

struct TaskComposerCard: View {
    enum Mode {
        case newTask
        case followUp(ObservedTask, threadIdentity: String)
    }

    @ObservedObject var store: MonitorStore
    @EnvironmentObject var dispatch: DispatchStore
    @EnvironmentObject var supervisor: SupervisorStore
    @EnvironmentObject private var webPreview: WebPreviewStore
    let mode: Mode
    /// Reports the accepted task reference so the hosting workspace pane can switch to
    /// the newly created turn. Nil keeps the original in-place behaviour.
    var onTaskCreated: ((String) -> Void)? = nil
    /// Optional intercept for `.newTask` so the host pane can run an immediate 0ms in-place
    /// launch animation before `submitNewTaskReference` resolves.
    var onSubmitNewTask: ((String, [ComposerAttachment]) -> Void)? = nil
    /// Prepared new-task intercept preserving synchronously captured capsule/workspace bindings
    /// and web preview annotation state across snapshot capture and launch recovery.
    var onSubmitPreparedNewTask: ((PreparedNewTaskSubmission) -> Void)? = nil
    /// Restores a draft if an intercepted launch fails.
    var restoredDraft: ComposerDraftRestore? = nil
    /// UI surface from which this composer was invoked (e.g. Design Preview split).
    var entrySurface: LoopEntrySurface = .standardConversation

    init(
        store: MonitorStore,
        mode: Mode,
        onTaskCreated: ((String) -> Void)? = nil,
        onSubmitNewTask: ((String, [ComposerAttachment]) -> Void)? = nil,
        onSubmitPreparedNewTask: ((PreparedNewTaskSubmission) -> Void)? = nil,
        restoredDraft: ComposerDraftRestore? = nil,
        entrySurface: LoopEntrySurface = .standardConversation
    ) {
        _store = ObservedObject(wrappedValue: store)
        self.mode = mode
        self.onTaskCreated = onTaskCreated
        self.onSubmitNewTask = onSubmitNewTask
        self.onSubmitPreparedNewTask = onSubmitPreparedNewTask
        self.restoredDraft = restoredDraft
        self.entrySurface = entrySurface
    }

    @State private var text = ""
    @State private var attachments: [ComposerAttachment] = []
    @State private var editorHeight: CGFloat = 28
    @State private var isEditorFocused = false
    @State private var activeAdoptedDraft: AdoptedCruiseDraft? = nil
    @State private var hasBoundAdoptedDraft = false
    @State private var isSubmissionInFlight = false
    @State private var hostMenuHovering = false
    @State private var sendButtonHovering = false
    @State private var stopButtonHovering = false
    @State private var showMidFlightChoicePopover = false
    @State private var midFlightSelectedOption: FollowUpExecutionMode = .steerNow
    @State private var cruiseButtonHovering = false
    @State private var usageStripHovering = false
    @State private var usagePopoverOpen = false
    @State private var learnStatusBanner: String? = nil
    @State private var learnBannerClearTask: Task<Void, Never>? = nil
    @State private var targetTracker = ComposerTargetIdentityTracker()
    @State private var lastAppliedRestoredDraftID: UUID? = nil
    @ObservedObject private var turnStore = ConversationTurnStore.shared
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed

    /// Recognizes `/learn ...`, `学习：...`, or `学一下：...` direct-teaching prompts.
    static func extractLearnSkillPayload(from raw: String, hasAttachments: Bool) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower == "/learn" || trimmed == "学习" || trimmed == "学一下" {
            return hasAttachments ? "" : nil
        }
        let prefixes = ["/learn ", "/learn\n", "学习：", "学习:", "学一下：", "学一下:"]
        for prefix in prefixes {
            if lower.hasPrefix(prefix) {
                let remainder = String(trimmed.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !remainder.isEmpty || hasAttachments {
                    return remainder
                }
            }
        }
        return nil
    }

    static func shouldResetBindingOnNewTaskAppear(
        hasStagedDraft: Bool,
        hasBoundAdoptedDraft: Bool,
        restoredDraft: ComposerDraftRestore?
    ) -> Bool {
        !hasStagedDraft && !hasBoundAdoptedDraft && restoredDraft?.hasExplicitBinding != true
    }

    static func mergeFailedDraftText(draftText: String, currentText: String) -> String {
        guard !draftText.isEmpty else { return currentText }
        return currentText.isEmpty ? draftText : "\(draftText)\n\(currentText)"
    }

    static func mergeFailedDraftAttachments(
        draftAttachments: [ComposerAttachment],
        currentAttachments: [ComposerAttachment]
    ) -> [ComposerAttachment] {
        guard !draftAttachments.isEmpty else { return currentAttachments }
        guard !currentAttachments.isEmpty else { return draftAttachments }
        var seen = Set<UUID>()
        var merged: [ComposerAttachment] = []
        merged.reserveCapacity(draftAttachments.count + currentAttachments.count)
        for item in draftAttachments where seen.insert(item.id).inserted {
            merged.append(item)
        }
        for item in currentAttachments where seen.insert(item.id).inserted {
            merged.append(item)
        }
        return merged
    }

    private var followUpPartition: MonitorStore.ThreadTurnPartition? {
        guard case .followUp(let task, _) = mode else { return nil }
        return store.threadTurnPartition(for: task)
    }

    private var activeFollowUpTask: ObservedTask? {
        followUpPartition?.primaryTurn
    }

    private var queuedFollowUpTurns: [ObservedTask] {
        followUpPartition?.queuedBehindActive ?? []
    }

    private var pendingQueuedFollowUpForActiveThread: PendingFollowUp? {
        guard case .followUp(_, let threadID) = mode,
              let pending = turnStore.pendingFollowUp,
              pending.isQueuedBehindRunning,
              pending.threadIdentity == threadID else {
            return nil
        }
        if let assigned = pending.assignedTaskRef,
           queuedFollowUpTurns.contains(where: { $0.taskRef == assigned }) {
            return nil
        }
        return pending
    }

    private var pendingAssignedTaskRefForActiveThread: String? {
        guard case .followUp(_, let threadID) = mode,
              !isSubmissionInFlight,
              !dispatch.isSubmitting,
              let pending = turnStore.pendingFollowUp,
              !pending.isQueuedBehindRunning,
              pending.threadIdentity == threadID,
              let assigned = pending.assignedTaskRef,
              !assigned.isEmpty else {
            return nil
        }
        return assigned
    }

    private var isFollowUpTurnBusy: Bool {
        if pendingAssignedTaskRefForActiveThread != nil { return true }
        guard let task = activeFollowUpTask else { return false }
        if MonitorStore.isTurnTerminal(task) { return false }
        return task.monitorStatus == .running ||
            ["QUEUED", "DISPATCHING", "RUNNING"].contains(task.state)
    }

    private var activeThreadKey: String {
        switch mode {
        case .newTask: return "newTask"
        case .followUp(_, let threadID): return threadID
        }
    }

    private var currentTargetIdentity: String {
        switch mode {
        case .newTask:
            return "__new_task__"
        case .followUp(let task, _):
            return PaneComposerView.submissionTargetIdentity(for: task, in: store)
        }
    }

    private var hasNonEmptyText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasWebAnnotationContext: Bool {
        webPreview.hasActiveComposableContext
    }

    private var isWaitingForUserInput: Bool {
        guard pendingAssignedTaskRefForActiveThread == nil,
              let task = activeFollowUpTask,
              isFollowUpTurnBusy else { return false }
        return task.stage == "WAITING_INPUT" || task.pendingQuestion != nil
    }

    private var hasContentToSend: Bool {
        hasNonEmptyText || !attachments.isEmpty || hasWebAnnotationContext
    }

    private var canSend: Bool {
        if isWaitingForUserInput {
            return hasNonEmptyText && !isSubmissionInFlight && !dispatch.isSubmitting
        }
        return hasContentToSend &&
            !isSubmissionInFlight &&
            !dispatch.isSubmitting
    }

    /// Circular send button lights up with theme accent color as soon as the
    /// user clicks into the conversation box or types any text.
    private var isSendHighlighted: Bool {
        canSend || isEditorFocused || hasContentToSend
    }

    private var isFollowUpTurnStopped: Bool {
        guard !isFollowUpTurnBusy, let task = activeFollowUpTask else { return false }
        let stoppedStates = ["CANCELLED", "STOPPED"]
        return stoppedStates.contains(task.state.uppercased()) ||
            stoppedStates.contains(task.executionState.uppercased())
    }

    private var isCancellingActiveTask: Bool {
        if let assigned = pendingAssignedTaskRefForActiveThread,
           dispatch.isCancelling(assigned) {
            return true
        }
        guard let task = activeFollowUpTask else { return false }
        return dispatch.isCancelling(task.taskRef)
    }

    /// True only while the active agent turn is genuinely running & connected.
    /// Immediately stops if the observer disconnects, authority is non-LIVE, or the
    /// agent pauses for user input / completes / cancels.
    private var isAgentActivelyThinking: Bool {
        guard isFollowUpTurnBusy, let task = activeFollowUpTask else { return false }
        if pendingAssignedTaskRefForActiveThread != nil {
            return !isCancellingActiveTask
        }
        guard store.errorCategory == nil else { return false }
        if let liveness = store.health?.authorityLiveness, liveness.uppercased() != "LIVE" {
            return false
        }
        if task.stage == "WAITING_INPUT" || task.pendingQuestion != nil {
            return false
        }
        if isCancellingActiveTask {
            return false
        }
        return true
    }

    var body: some View {
        Group {
            switch mode {
            case .newTask:
                newTaskCard
            case .followUp(let task, let threadID):
                followUpPill(for: task, threadIdentity: threadID)
            }
        }
        .background {
            if isFollowUpTurnBusy && !isCancellingActiveTask && !showMidFlightChoicePopover {
                Button("") { cancelActiveTask() }
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: activeThreadKey) { _ in
            showMidFlightChoicePopover = false
            if dispatch.submitError != nil {
                dispatch.submitError = nil
            }
        }
        .onChange(of: currentTargetIdentity) { _, newIdentity in
            showMidFlightChoicePopover = false
            targetTracker.currentKey = newIdentity
            if targetTracker.inFlightSubmissionID != nil {
                targetTracker.inFlightSubmissionID = nil
                isSubmissionInFlight = false
            }
        }
        .onChange(of: isFollowUpTurnBusy) { _, busy in
            if !busy && showMidFlightChoicePopover {
                showMidFlightChoicePopover = false
            }
        }
        .onChange(of: hasContentToSend) { _, hasContent in
            if !hasContent && showMidFlightChoicePopover {
                showMidFlightChoicePopover = false
            }
        }
        .onAppear {
            targetTracker.currentKey = currentTargetIdentity
            if let restoredDraft, text.isEmpty, attachments.isEmpty {
                applyRestoredDraft(restoredDraft)
            }
            consumeStagedCruiseDraftIfNeeded()
        }
        .onChange(of: restoredDraft?.id) {
            guard let restoredDraft else { return }
            applyRestoredDraft(restoredDraft)
        }
        .onChange(of: store.stagedCruiseDraft?.id) {
            consumeStagedCruiseDraftIfNeeded()
        }
        .onChange(of: isPaneDimmed) {
            if !isPaneDimmed {
                consumeStagedCruiseDraftIfNeeded()
            }
        }
        .onChange(of: dispatch.selectedTarget) {
            if case .newTask = mode, hasBoundAdoptedDraft, let draft = activeAdoptedDraft {
                _ = dispatch.applyAdoptedCruiseDraft(draft, capsules: store.capsules)
            }
        }
        .onChange(of: text) {
            if case .newTask = mode,
               hasBoundAdoptedDraft,
               !isSubmissionInFlight,
               !dispatch.isSubmitting,
               text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               attachments.isEmpty,
               !webPreview.hasActiveComposableContext {
                activeAdoptedDraft = nil
                hasBoundAdoptedDraft = false
                dispatch.resetNewTaskSubmissionBinding()
            }
        }
    }

    // MARK: ChatGPT-style ultra-clean single-line follow-up composer (grows upward with content)

    private func followUpPill(for task: ObservedTask, threadIdentity: String) -> some View {
        let effectiveTask = activeFollowUpTask ?? task
        let isMultiline = editorHeight > 36
        let followUpPlaceholder: String = {
            if isWaitingForUserInput { return "输入回复或选择上方选项…" }
            if isFollowUpTurnBusy { return "追加指令或纠偏…" }
            return "回复 \(effectiveTask.providerDisplayName)…"
        }()
        let showCompanionStop = isFollowUpTurnBusy && !isWaitingForUserInput && hasContentToSend

        return VStack(alignment: .leading, spacing: 6) {
            if let learnMsg = learnStatusBanner {
                Text(learnMsg)
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.accent)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
            } else if let error = dispatch.submitError {
                Text(error)
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.error)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
            }

            if !queuedFollowUpTurns.isEmpty || pendingQueuedFollowUpForActiveThread != nil {
                QueuedFollowUpStrip(
                    queuedTurns: queuedFollowUpTurns,
                    pendingFollowUp: pendingQueuedFollowUpForActiveThread,
                    turnStore: turnStore,
                    dispatch: dispatch,
                    onSteerNow: { queuedTask in
                        Task {
                            _ = await dispatch.promoteQueuedFollowUp(queuedTask, monitor: store)
                        }
                    },
                    onCancelAndRestore: { queuedTask in
                        Task {
                            if let restored = await dispatch.cancelQueuedFollowUp(queuedTask, monitor: store) {
                                let clean = restored.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !clean.isEmpty {
                                    text = Self.mergeFailedDraftText(draftText: clean, currentText: text)
                                    isEditorFocused = true
                                }
                            }
                        }
                    }
                )
                .padding(.horizontal, 4)
            }

            VStack(alignment: .leading, spacing: 6) {
                if webPreview.hasActiveComposableContext {
                    WebPreviewPinStrip(webPreview: webPreview)
                        .padding(.horizontal, 4)
                        .padding(.top, 2)
                }

                if !attachments.isEmpty {
                    ComposerAttachmentStrip(attachments: $attachments)
                        .padding(.horizontal, 4)
                        .padding(.top, 2)
                }

                HStack(alignment: isMultiline ? .bottom : .center, spacing: 8) {
                    ComposerAttachButton(compact: true) {
                        appendPickedAttachments()
                    }
                    .padding(.bottom, isMultiline ? 2 : 0)

                    EnterToSendTextEditor(
                        text: $text,
                        dynamicHeight: $editorHeight,
                        isFocused: $isEditorFocused,
                        placeholder: followUpPlaceholder,
                        minHeight: 28,
                        maxHeight: 168,
                        verticalInset: 5,
                        onSubmit: { handlePrimarySubmit() },
                        onCommandSubmit: { handleCommandSubmit() },
                        onOptionSubmit: { handleOptionSubmit() },
                        onInterceptNavigationKey: { keyCode, flags in
                            handleChoiceNavigationKey(keyCode: keyCode, flags: flags)
                        },
                        onEscape: {
                            if showMidFlightChoicePopover {
                                showMidFlightChoicePopover = false
                            } else if isFollowUpTurnBusy && !isCancellingActiveTask {
                                cancelActiveTask()
                            }
                        }
                    )
                    .frame(height: editorHeight)

                    ModelEffortSelectorButton(
                        dispatch: dispatch,
                        fixedProvider: normalizedProviderID(for: effectiveTask),
                        taskContext: ComposerTaskModelContext(task: effectiveTask, threadIdentity: threadIdentity),
                        compact: true,
                        isThinkingActive: isAgentActivelyThinking
                    )
                    .padding(.bottom, isMultiline ? 2 : 0)

                    if showCompanionStop {
                        companionStopButton(diameter: 24)
                            .padding(.bottom, isMultiline ? 3 : 0)
                    }

                    sendButton
                        .nativeFloatingPopover(isPresented: $showMidFlightChoicePopover, preferredEdge: .maxY) {
                            MidFlightSubmitChoicePopover(
                                selectedOption: $midFlightSelectedOption,
                                onSelect: { chosen in
                                    showMidFlightChoicePopover = false
                                    triggerSubmit(executionMode: chosen)
                                }
                            )
                        }
                        .padding(.bottom, isMultiline ? 1 : 0)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(DS.Palette.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(DS.Palette.border, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.015), radius: 4, y: 1)
        }
    }

    // MARK: New Task full composer card

    private var newTaskCard: some View {
        VStack(spacing: 16) {
            VStack(spacing: 0) {
                contextStrip
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                    .padding(.bottom, 14)
                    .background(contextStripBackground)
                    .overlay {
                        PanelShape(radius: 14, corners: [.topLeft, .topRight])
                            .strokeBorder(DS.Palette.border.opacity(0.75), lineWidth: 1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, -10)
                    .zIndex(0)

                VStack(alignment: .leading, spacing: 8) {
                    if webPreview.hasActiveComposableContext {
                        WebPreviewPinStrip(webPreview: webPreview)
                    }

                    if !attachments.isEmpty {
                        ComposerAttachmentStrip(attachments: $attachments)
                    }

                    EnterToSendTextEditor(
                        text: $text,
                        dynamicHeight: $editorHeight,
                        isFocused: $isEditorFocused,
                        placeholder: "Start a Loop",
                        minHeight: 38,
                        maxHeight: 160,
                        verticalInset: 6,
                        onSubmit: { handlePrimarySubmit() },
                        onCommandSubmit: { handleCommandSubmit() }
                    )
                    .frame(height: editorHeight)

                    HStack(spacing: 8) {
                        ComposerAttachButton(compact: false) {
                            appendPickedAttachments()
                        }
                        readOnlyTogglePill
                        if !dispatch.effectiveNewTaskReadOnly {
                            isolationModePill
                        }

                        if let learnMsg = learnStatusBanner {
                            Text(learnMsg)
                                .font(DS.Font.micro)
                                .foregroundStyle(DS.Palette.accent)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if let error = dispatch.submitError {
                            Text(error)
                                .font(DS.Font.micro)
                                .foregroundStyle(DS.Palette.error)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 8)
                        cliSelector
                        sendButton
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)
                .background(RoundedRectangle(cornerRadius: 16).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(DS.Palette.border, lineWidth: 1))
                .shadow(color: .black.opacity(0.022), radius: 5, y: 1.5)
                .zIndex(1)
            }

            cruiseProposalStrip
        }
        .task {
            consumeStagedCruiseDraftIfNeeded()
            if Self.shouldResetBindingOnNewTaskAppear(
                hasStagedDraft: store.stagedCruiseDraft != nil,
                hasBoundAdoptedDraft: hasBoundAdoptedDraft,
                restoredDraft: restoredDraft
            ) {
                dispatch.resetNewTaskSubmissionBinding()
            }
            await store.refreshCapsules()
            if hasBoundAdoptedDraft && dispatch.selectedProject.isEmpty,
               let activeDraft = activeAdoptedDraft {
                _ = dispatch.applyAdoptedCruiseDraft(activeDraft, capsules: store.capsules)
            }
            await store.refreshCruise()
        }
    }

    private var readOnlyTogglePill: some View {
        let isReadOnly = dispatch.effectiveNewTaskReadOnly
        return Button {
            guard !dispatch.boundAdoptedDraftReadOnly else { return }
            withAnimation(.easeOut(duration: 0.14)) {
                dispatch.readOnlyMode.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isReadOnly ? "eye.fill" : "eye")
                    .font(.system(size: 10.5, weight: .medium))
                Text("只读")
                    .font(DS.Font.micro)
            }
            .foregroundStyle(isReadOnly ? DS.Palette.accent : DS.Palette.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(
                    isReadOnly
                        ? DS.Palette.accent.opacity(0.12)
                        : DS.Palette.surfaceSecondary
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    isReadOnly
                        ? DS.Palette.accent.opacity(0.38)
                        : DS.Palette.border.opacity(0.8),
                    lineWidth: 1
                )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("只读模式")
    }

    private var isolationModePill: some View {
        let highlighted = dispatch.isolationMode == .worktree
        return Menu {
            ForEach(WorkspaceIsolationMode.allCases) { mode in
                Button {
                    dispatch.isolationMode = mode
                } label: {
                    if dispatch.isolationMode == mode {
                        Label(mode.label, systemImage: "checkmark")
                    } else {
                        Text(mode.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: dispatch.isolationMode == .shared ? "folder" : "arrow.triangle.branch")
                    .font(.system(size: 10.5, weight: .medium))
                Text(dispatch.isolationMode.label)
                    .font(DS.Font.micro)
            }
            .foregroundStyle(highlighted ? DS.Palette.accent : DS.Palette.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(
                    highlighted
                        ? DS.Palette.accent.opacity(0.12)
                        : DS.Palette.surfaceSecondary
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    highlighted
                        ? DS.Palette.accent.opacity(0.38)
                        : DS.Palette.border.opacity(0.8),
                    lineWidth: 1
                )
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("工作区隔离模式")
    }

    private func companionStopButton(diameter: CGFloat) -> some View {
        Button {
            showMidFlightChoicePopover = false
            cancelActiveTask()
        } label: {
            ZStack {
                Circle()
                    .fill(stopButtonHovering ? DS.Palette.error.opacity(0.18) : DS.Palette.surfaceSecondary)
                    .frame(width: diameter, height: diameter)
                    .overlay(
                        Circle().strokeBorder(
                            stopButtonHovering ? DS.Palette.error.opacity(0.45) : DS.Palette.border,
                            lineWidth: 1
                        )
                    )
                if isCancellingActiveTask {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.55)
                } else {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(stopButtonHovering ? DS.Palette.error : DS.Palette.textSecondary)
                }
            }
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { stopButtonHovering = $0 }
        .disabled(isCancellingActiveTask)
        .help("停止当前执行轮次")
    }

    private var sendButton: some View {
        let hasMidFlightContent = isWaitingForUserInput ? hasNonEmptyText : hasContentToSend
        let runningMode = isFollowUpTurnBusy && !hasMidFlightContent
        let stoppedMode = !runningMode && isFollowUpTurnStopped && !hasContentToSend
        let isActionMode = runningMode || stoppedMode
        let buttonDisabled: Bool = {
            if runningMode { return isCancellingActiveTask }
            if stoppedMode { return dispatch.isSubmitting }
            return !canSend
        }()

        let circleFill: Color = {
            if runningMode {
                return sendButtonHovering ? DS.Palette.accent : DS.Palette.accent.opacity(0.45)
            }
            if stoppedMode {
                return DS.Palette.accent
            }
            if isSendHighlighted {
                return DS.Palette.accent.opacity(canSend ? (sendButtonHovering ? 0.92 : 1.0) : 0.85)
            }
            return sendButtonHovering ? DS.Palette.hover : DS.Palette.surfaceSecondary
        }()

        let helpText: String = {
            if runningMode { return "点击停止当前任务（或按 Esc 取消）" }
            if stoppedMode { return "点击恢复继续执行" }
            if isFollowUpTurnBusy && !isWaitingForUserInput {
                return "追加指令（Enter 选择 · ⌘Enter 马上追加 · ⌥Enter 按顺序执行）"
            }
            return "发送（Enter · Shift+Enter 换行）"
        }()

        return Button {
            if runningMode {
                cancelActiveTask()
            } else if stoppedMode {
                resumeStoppedTask()
            } else {
                handlePrimarySubmit()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(circleFill)
                    .frame(width: 28, height: 28)
                    .overlay(
                        Circle().strokeBorder(
                            !isActionMode && !isSendHighlighted && sendButtonHovering ? DS.Palette.border : Color.clear,
                            lineWidth: 1
                        )
                    )
                if isSubmissionInFlight || dispatch.isSubmitting || (runningMode && isCancellingActiveTask) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.65)
                } else if runningMode {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(sendButtonHovering ? 1.0 : 0.78))
                } else if stoppedMode {
                    Image(systemName: sendButtonHovering ? "play.fill" : "stop.fill")
                        .font(.system(size: sendButtonHovering ? 10 : 9.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .offset(x: sendButtonHovering ? 0.5 : 0)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(
                            isSendHighlighted
                                ? Color.white
                                : (sendButtonHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                        )
                }
            }
            .animation(.easeOut(duration: 0.14), value: isSendHighlighted)
            .animation(.easeOut(duration: 0.14), value: canSend)
            .animation(.easeOut(duration: 0.14), value: runningMode)
            .animation(.easeOut(duration: 0.14), value: stoppedMode)
            .animation(.easeOut(duration: 0.14), value: sendButtonHovering)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { sendButtonHovering = $0 }
        .disabled(buttonDisabled)
        .help(helpText)
    }

    private func cancelActiveTask() {
        guard let task = activeFollowUpTask, isFollowUpTurnBusy, !isCancellingActiveTask else { return }
        let overrideRef = pendingAssignedTaskRefForActiveThread
        Task {
            _ = await dispatch.cancelTask(task, monitor: store, overrideTaskRef: overrideRef)
        }
    }

    private func resumeStoppedTask() {
        guard case .followUp(let task, let threadID) = mode,
              isFollowUpTurnStopped,
              !dispatch.isSubmitting else { return }
        Task {
            if let created = await dispatch.submitFollowUpReference(
                task: task,
                threadIdentity: threadID,
                prompt: "继续执行",
                attachments: [],
                monitor: store
            ) {
                onTaskCreated?(created)
            }
        }
    }

    private var contextStrip: some View {
        HStack(spacing: 6) {
            Menu {
                Button {
                    dispatch.selectedTarget = .local
                    Task { await dispatch.probeSelectedTargetIfNeeded() }
                } label: {
                    Label("此计算机", systemImage: dispatch.selectedTarget == .local ? "checkmark" : "laptopcomputer")
                }

                Menu("SSH") {
                    if dispatch.hosts.isEmpty {
                        Text("尚未配置 SSH 主机")
                    } else {
                        ForEach(dispatch.hosts) { host in
                            Button {
                                dispatch.selectedTarget = .ssh(alias: host.alias)
                                Task { await dispatch.probeSelectedTargetIfNeeded() }
                            } label: {
                                let selected = dispatch.selectedTarget == .ssh(alias: host.alias)
                                let status = host.isReachable == true ? "● " : (host.isReachable == false ? "○ " : "")
                                Label("\(status)\(host.alias)", systemImage: selected ? "checkmark" : "network")
                            }
                        }
                    }
                    Divider()
                    Button {
                        openSSHManagement()
                    } label: {
                        Label("管理 SSH 主机…", systemImage: "gearshape")
                    }
                }

                Divider()
                Button {
                    openSSHManagement()
                } label: {
                    Label("配置 SSH 到 P620…", systemImage: "terminal")
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: dispatch.selectedTarget.isSSH ? "network" : "laptopcomputer")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(hostMenuHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    Text(dispatch.selectedTarget.displayName)
                        .interfaceFont(size: 12.5, weight: .medium)
                        .foregroundStyle(DS.Palette.textPrimary)
                    if let host = dispatch.currentHostProfile, let reachable = host.isReachable {
                        Circle()
                            .fill(reachable ? DS.Palette.success : DS.Palette.error)
                            .frame(width: 6, height: 6)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(hostMenuHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                }
                .padding(.horizontal, 7)
                .frame(height: 22)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hostMenuHovering ? DS.Palette.hover : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(hostMenuHovering ? DS.Palette.border.opacity(0.8) : Color.clear, lineWidth: 1)
            )
            .onHover { hostMenuHovering = $0 }
            .help("选择目标运行主机")

            cruiseSafariButton

            Button {
                usagePopoverOpen.toggle()
            } label: {
                HStack(spacing: 6) {
                    Spacer(minLength: 8)

                    if dispatch.probingLocal || dispatch.probingHostID != nil {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.65)
                    }

                    composerUsageValue
                }
                .padding(.trailing, 6)
                .frame(maxWidth: .infinity)
                .frame(height: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { usageStripHovering = $0 }
            .help(usageStripTooltip)
            .nativeFloatingPopover(isPresented: $usagePopoverOpen, preferredEdge: .maxY) {
                ComposerUsagePopoverView(supervisor: supervisor)
            }
        }
        .frame(height: 22)
    }

    private var contextStripBackground: some View {
        let summary = supervisor.featuredUsageSummary
        let fraction = summary.configured
            ? CGFloat(max(0, min(1, (summary.remainingPercent ?? 0) / 100.0)))
            : 0
        let tint = usageTint(configured: summary.configured, remainingPercent: summary.remainingPercent)
        let active = usageStripHovering || usagePopoverOpen

        return ZStack(alignment: .leading) {
            PanelShape(radius: 14, corners: [.topLeft, .topRight])
                .fill(DS.Palette.surfaceSecondary)

            if fraction > 0 {
                GeometryReader { geo in
                    let fillWidth = geo.size.width * fraction
                    ZStack(alignment: .trailing) {
                        LinearGradient(
                            colors: [
                                tint.opacity(active ? 0.10 : 0.06),
                                tint.opacity(active ? 0.20 : 0.13)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        if fraction < 0.995 {
                            Rectangle()
                                .fill(tint.opacity(active ? 0.34 : 0.22))
                                .frame(width: 1)
                        }
                    }
                    .frame(width: fillWidth, height: geo.size.height)
                    .animation(.easeOut(duration: 0.25), value: fraction)
                }
                .allowsHitTesting(false)
            }
        }
        .clipShape(PanelShape(radius: 14, corners: [.topLeft, .topRight]))
    }

    private var usageStripTooltip: String {
        let summary = supervisor.featuredUsageSummary
        if summary.configured {
            return "\(summary.plan.displayName) 剩余 \(summary.valueLabel) · 点击查看全部套餐用量"
        }
        return "点击查看全部套餐用量"
    }

    @ViewBuilder
    private var composerUsageValue: some View {
        let summary = supervisor.featuredUsageSummary
        let active = usageStripHovering || usagePopoverOpen
        if summary.configured {
            Text(summary.valueLabel)
                .font(DS.Font.mono(10.5))
                .monospacedDigit()
                .foregroundStyle(active ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                .lineLimit(1)
        }
    }

    private func usageTint(configured: Bool, remainingPercent: Double?) -> Color {
        guard configured, let pct = remainingPercent else {
            return DS.Palette.textTertiary.opacity(0.35)
        }
        if pct <= 15 { return DS.Palette.error }
        if pct <= 35 { return DS.Palette.stale }
        return DS.Palette.success
    }

    private var cruiseSafariButton: some View {
        let isActive = store.isCruiseActiveOrRunning
        return Button {
            store.toggleCruiseActivation(capsuleID: "auto")
        } label: {
            SafariCruiseIconView(
                isActive: isActive,
                isHovering: cruiseButtonHovering,
                size: 16
            )
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(cruiseButtonHovering ? DS.Palette.hover : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(cruiseButtonHovering ? DS.Palette.border.opacity(0.8) : Color.clear, lineWidth: 1)
        )
        .onHover { cruiseButtonHovering = $0 }
        .help("后台巡航")
        .accessibilityLabel("后台巡航")
    }

    @ViewBuilder
    private var cruiseProposalStrip: some View {
        let pending = Array(store.pendingCruiseProposals(for: "auto").prefix(3))
        if let feedback = store.cruiseSkillFeedback {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                Text(feedback)
                    .interfaceFont(size: 11.5, weight: .medium)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(DS.Palette.surface))
            .overlay(Capsule().strokeBorder(DS.Palette.border, lineWidth: 1))
            .transition(.opacity)
        }
        if !pending.isEmpty {
            CruiseProposalOrbStrip(
                proposals: pending,
                learningProposalID: store.learningProposalID,
                onAdopt: { proposal in
                    adoptCruiseProposal(proposal)
                },
                onLearnSkill: { proposal in
                    Task {
                        _ = await store.learnSkillFromCruiseProposal(proposal, sshAlias: p620AliasForLearning)
                    }
                },
                onDismiss: { proposal in
                    Task {
                        await store.decideCruiseProposal(id: proposal.id, decision: "dismiss")
                    }
                }
            )
            .transition(.opacity)
        }
    }

    private var cliSelector: some View {
        ModelEffortSelectorButton(
            dispatch: dispatch,
            fixedProvider: nil,
            compact: false
        )
    }

    private func normalizedProviderID(for task: ObservedTask) -> String {
        let raw = task.providerText.lowercased()
        if raw.contains("pi") { return "pi" }
        return (raw.contains("agy") || raw.contains("gemini")) ? "agy" : "claude"
    }

    private func appendPickedAttachments() {
        let picked = ComposerAttachment.pickViaOpenPanel()
        guard !picked.isEmpty else { return }
        for item in picked where !attachments.contains(where: { $0.url == item.url }) {
            attachments.append(item)
        }
    }

    private func applyRestoredDraft(_ restored: ComposerDraftRestore) {
        guard lastAppliedRestoredDraftID != restored.id else { return }
        lastAppliedRestoredDraftID = restored.id
        text = Self.mergeFailedDraftText(draftText: restored.text, currentText: text)
        attachments = Self.mergeFailedDraftAttachments(
            draftAttachments: restored.attachments,
            currentAttachments: attachments
        )
        if restored.hasExplicitBinding {
            hasBoundAdoptedDraft = true
            let resolvedCapsuleID: String = {
                if let capsuleID = restored.capsuleID?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !capsuleID.isEmpty {
                    return capsuleID
                }
                return dispatch.selectedCapsuleID
            }()
            let resolvedWorkspace = restored.workspace?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? dispatch.selectedProject
            dispatch.restoreNewTaskSubmissionBindingIfUnchangedOrDefault(
                NewTaskSubmissionBinding(
                    capsuleID: resolvedCapsuleID,
                    workspace: resolvedWorkspace,
                    readOnly: restored.readOnly
                )
            )
        }
    }

    private func applyAdoptedCruiseDraft(_ draft: AdoptedCruiseDraft) {
        activeAdoptedDraft = draft
        hasBoundAdoptedDraft = true
        isSubmissionInFlight = false
        text = draft.actionPrompt
        _ = dispatch.applyAdoptedCruiseDraft(draft, capsules: store.capsules)
        isEditorFocused = true
    }

    private func consumeStagedCruiseDraftIfNeeded() {
        guard case .newTask = mode, !isPaneDimmed else { return }
        guard let staged = store.consumeStagedCruiseDraft() else { return }
        applyAdoptedCruiseDraft(staged)
    }

    private func adoptCruiseProposal(_ proposal: CruiseProposal) {
        let draft = store.makeAdoptedCruiseDraft(for: proposal)
        applyAdoptedCruiseDraft(draft)
        Task {
            await store.decideCruiseProposal(id: proposal.id, decision: "adopt")
        }
    }

    private var p620AliasForLearning: String {
        if let host = dispatch.hosts.first(where: {
            $0.alias.lowercased().contains("p620") || $0.hostname.lowercased().contains("p620")
        }) {
            return host.alias
        }
        return "p620"
    }

    private func showLearnBanner(_ message: String) {
        learnBannerClearTask?.cancel()
        learnStatusBanner = message
        learnBannerClearTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled else { return }
            if learnStatusBanner == message {
                learnStatusBanner = nil
            }
        }
    }

    private func handlePrimarySubmit() {
        guard canSend else { return }
        if isWaitingForUserInput {
            showMidFlightChoicePopover = false
            triggerSubmit(executionMode: .standard)
            return
        }
        if isFollowUpTurnBusy {
            if showMidFlightChoicePopover {
                let chosen = midFlightSelectedOption
                showMidFlightChoicePopover = false
                triggerSubmit(executionMode: chosen)
            } else {
                midFlightSelectedOption = .steerNow
                showMidFlightChoicePopover = true
            }
            return
        }
        triggerSubmit(executionMode: .standard)
    }

    private func handleCommandSubmit() {
        guard canSend else { return }
        showMidFlightChoicePopover = false
        let modeToUse: FollowUpExecutionMode = (isFollowUpTurnBusy && !isWaitingForUserInput) ? .steerNow : .standard
        triggerSubmit(executionMode: modeToUse)
    }

    private func handleOptionSubmit() {
        guard canSend else { return }
        showMidFlightChoicePopover = false
        let modeToUse: FollowUpExecutionMode = (isFollowUpTurnBusy && !isWaitingForUserInput) ? .queueInOrder : .standard
        triggerSubmit(executionMode: modeToUse)
    }

    private func handleChoiceNavigationKey(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        guard showMidFlightChoicePopover else { return false }
        if keyCode == 126 || keyCode == 125 || keyCode == 48 {
            midFlightSelectedOption = (midFlightSelectedOption == .steerNow) ? .queueInOrder : .steerNow
            return true
        }
        return false
    }

    private func triggerSubmit(executionMode: FollowUpExecutionMode = .standard) {
        showMidFlightChoicePopover = false
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let capturedEntrySurface = entrySurface
        let capturedTabID: UUID = {
            if case .designPreview(let paneID, _) = capturedEntrySurface {
                return paneID
            }
            return webPreview.activeTabID
        }()
        let capturedTab = webPreview.tab(for: capturedTabID)
        let capturedPageURL = capturedTab.resolvedURL?.absoluteString ?? capturedTab.urlString
        let capturedViewport = capturedTab.viewportPreset
        let capturedPins = webPreview.pins(for: capturedTabID)
        let capturedConsoleErrors = webPreview.shouldAttachConsoleErrors(for: capturedTabID)
            ? webPreview.consoleErrors(for: capturedTabID)
            : []
        let hasWebContext = !capturedPins.isEmpty || !capturedConsoleErrors.isEmpty

        if isWaitingForUserInput,
           let waitingTask = activeFollowUpTask {
            guard !content.isEmpty, !isSubmissionInFlight, !dispatch.isSubmitting else { return }
            let draftText = text
            let submittedTargetIdentity = currentTargetIdentity
            let submissionID = UUID()
            targetTracker.currentKey = submittedTargetIdentity
            targetTracker.inFlightSubmissionID = submissionID
            isSubmissionInFlight = true
            dispatch.submitError = nil
            text = ""
            Task {
                do {
                    let target = turnStore.resolveTarget(for: waitingTask)
                    _ = try await DispatchClient.sendInput(target: target, taskRef: waitingTask.taskRef, input: content)
                    if targetTracker.inFlightSubmissionID == submissionID {
                        targetTracker.inFlightSubmissionID = nil
                        isSubmissionInFlight = false
                    }
                    store.wakePolling()
                    await store.refresh()
                } catch {
                    if targetTracker.inFlightSubmissionID == submissionID {
                        targetTracker.inFlightSubmissionID = nil
                        isSubmissionInFlight = false
                    }
                    dispatch.submitError = error.localizedDescription
                    if targetTracker.currentKey == submittedTargetIdentity {
                        text = Self.mergeFailedDraftText(draftText: draftText, currentText: text)
                    }
                }
            }
            return
        }

        guard (!content.isEmpty || !attachments.isEmpty || hasWebContext),
              !isSubmissionInFlight,
              !dispatch.isSubmitting else { return }
        let effectiveFollowUpMode: FollowUpExecutionMode = isFollowUpTurnBusy ? executionMode : .standard

        let draftText = text
        let draftAttachments = attachments
        let submittedTargetIdentity = currentTargetIdentity
        targetTracker.currentKey = submittedTargetIdentity
        let consumedPinIDs = Set(capturedPins.map(\.id))
        let consumedConsoleErrorIDs = Set(capturedConsoleErrors.map(\.id))

        if !hasWebContext,
           let learnPayload = Self.extractLearnSkillPayload(from: content, hasAttachments: !draftAttachments.isEmpty) {
            text = ""
            attachments = []
            showLearnBanner("正在蒸馏学习技能…")
            let capID = dispatch.selectedCapsuleID == "auto" ? nil : dispatch.selectedCapsuleID
            let ws = dispatch.selectedProject.trimmingCharacters(in: .whitespacesAndNewlines)
            let fileURLs = draftAttachments.map(\.url)
            let peer = p620AliasForLearning
            Task {
                if let report = await MemoryStore.shared.learnSkill(
                    input: learnPayload,
                    fileURLs: fileURLs,
                    capsuleID: capID,
                    workspace: ws.isEmpty ? nil : ws,
                    sshAlias: peer
                ) {
                    await store.refreshCapsules()
                    showLearnBanner("已学习 → \(report.capsuleName) (\(report.afterCount)/\(MemoryCapsule.maxSkillsPerCapsule))")
                } else {
                    learnStatusBanner = nil
                    dispatch.submitError = MemoryStore.shared.errorMessage ?? "技能学习失败"
                    if targetTracker.currentKey == submittedTargetIdentity {
                        text = Self.mergeFailedDraftText(draftText: draftText, currentText: text)
                        attachments = Self.mergeFailedDraftAttachments(
                            draftAttachments: draftAttachments,
                            currentAttachments: attachments
                        )
                    }
                }
            }
            return
        }

        let isNewTask: Bool
        if case .newTask = mode {
            isNewTask = true
        } else {
            isNewTask = false
        }
        // Synchronously snapshot capsule & workspace binding before any async suspension.
        let submittedBinding = isNewTask ? dispatch.currentNewTaskSubmissionBinding() : nil
        let hadBoundAdoptedDraft = hasBoundAdoptedDraft
        let previousAdoptedDraft = activeAdoptedDraft
        let submissionID = UUID()
        targetTracker.inFlightSubmissionID = submissionID
        isSubmissionInFlight = true
        text = ""
        attachments = []

        if !hasWebContext && isNewTask {
            let syncPrompt = WebPreviewPromptFormatter.composeSubmissionPrompt(
                userText: content,
                entrySurface: capturedEntrySurface,
                pageURL: capturedPageURL,
                viewportPreset: capturedViewport
            )
            if let onSubmitPreparedNewTask, let submittedBinding {
                targetTracker.inFlightSubmissionID = nil
                isSubmissionInFlight = false
                onSubmitPreparedNewTask(
                    PreparedNewTaskSubmission(
                        finalPrompt: syncPrompt,
                        finalAttachments: draftAttachments,
                        rawDraftText: draftText,
                        rawDraftAttachments: draftAttachments,
                        submittedBinding: submittedBinding,
                        webTabID: nil,
                        consumedPinIDs: [],
                        consumedConsoleErrorIDs: []
                    )
                )
                return
            }
            if let onSubmitNewTask {
                targetTracker.inFlightSubmissionID = nil
                isSubmissionInFlight = false
                onSubmitNewTask(syncPrompt, draftAttachments)
                return
            }
        }

        Task {
            var finalAttachments = draftAttachments
            var hasSnapshot = false
            if !capturedPins.isEmpty {
                let snapshotURL = await webPreview.captureAnnotatedSnapshot(for: capturedTabID)
                if let snapshotURL {
                    finalAttachments.append(ComposerAttachment(url: snapshotURL))
                    hasSnapshot = true
                }
            }
            let finalPrompt = WebPreviewPromptFormatter.composeSubmissionPrompt(
                userText: content,
                entrySurface: capturedEntrySurface,
                pageURL: capturedPageURL,
                viewportPreset: capturedViewport,
                pins: capturedPins,
                consoleErrors: capturedConsoleErrors,
                hasAnnotatedSnapshot: hasSnapshot
            )

            if isNewTask, let onSubmitPreparedNewTask, let submittedBinding {
                if targetTracker.inFlightSubmissionID == submissionID {
                    targetTracker.inFlightSubmissionID = nil
                    isSubmissionInFlight = false
                }
                let mergedRawDraftText = targetTracker.currentKey == submittedTargetIdentity
                    ? Self.mergeFailedDraftText(draftText: draftText, currentText: text)
                    : draftText
                let mergedRawDraftAttachments = targetTracker.currentKey == submittedTargetIdentity
                    ? Self.mergeFailedDraftAttachments(
                        draftAttachments: draftAttachments,
                        currentAttachments: attachments
                    )
                    : draftAttachments
                onSubmitPreparedNewTask(
                    PreparedNewTaskSubmission(
                        finalPrompt: finalPrompt,
                        finalAttachments: finalAttachments,
                        rawDraftText: mergedRawDraftText,
                        rawDraftAttachments: mergedRawDraftAttachments,
                        submittedBinding: submittedBinding,
                        webTabID: capturedTabID,
                        consumedPinIDs: consumedPinIDs,
                        consumedConsoleErrorIDs: consumedConsoleErrorIDs
                    )
                )
                return
            }

            if isNewTask, let onSubmitNewTask {
                if hasWebContext {
                    webPreview.consumeSubmittedContext(
                        for: capturedTabID,
                        consumedPinIDs: consumedPinIDs,
                        consumedConsoleErrorIDs: consumedConsoleErrorIDs
                    )
                }
                if targetTracker.inFlightSubmissionID == submissionID {
                    targetTracker.inFlightSubmissionID = nil
                    isSubmissionInFlight = false
                }
                onSubmitNewTask(finalPrompt, finalAttachments)
                return
            }

            let created: String?
            switch mode {
            case .newTask:
                created = await dispatch.submitNewTaskReference(
                    prompt: finalPrompt,
                    attachments: finalAttachments,
                    binding: submittedBinding,
                    monitor: store
                )
            case .followUp(let task, let threadID):
                let followUpAnchor = activeFollowUpTask ?? task
                created = await dispatch.submitFollowUpReference(
                    task: followUpAnchor,
                    threadIdentity: threadID,
                    prompt: finalPrompt,
                    attachments: finalAttachments,
                    executionMode: effectiveFollowUpMode,
                    monitor: store
                )
            }
            let stillSameTarget = (targetTracker.currentKey == submittedTargetIdentity)
            if targetTracker.inFlightSubmissionID == submissionID {
                targetTracker.inFlightSubmissionID = nil
                isSubmissionInFlight = false
            }
            if let created {
                if hasWebContext {
                    webPreview.consumeSubmittedContext(
                        for: capturedTabID,
                        consumedPinIDs: consumedPinIDs,
                        consumedConsoleErrorIDs: consumedConsoleErrorIDs
                    )
                }
                if isNewTask {
                    if stillSameTarget {
                        activeAdoptedDraft = nil
                        hasBoundAdoptedDraft = false
                    }
                    dispatch.resetNewTaskSubmissionBinding(matching: submittedBinding)
                }
                if stillSameTarget {
                    onTaskCreated?(created)
                }
            } else {
                if isNewTask, let submittedBinding {
                    dispatch.restoreNewTaskSubmissionBindingIfUnchangedOrDefault(submittedBinding)
                    if stillSameTarget {
                        activeAdoptedDraft = previousAdoptedDraft
                        hasBoundAdoptedDraft = hadBoundAdoptedDraft
                    }
                }
                if stillSameTarget {
                    text = Self.mergeFailedDraftText(draftText: draftText, currentText: text)
                    attachments = Self.mergeFailedDraftAttachments(
                        draftAttachments: draftAttachments,
                        currentAttachments: attachments
                    )
                }
            }
        }
    }

    private func openSSHManagement() {
        SettingsOpener.open(section: .ssh)
    }
}

private struct SafariCruiseIconView: View {
    let isActive: Bool
    let isHovering: Bool
    var size: CGFloat = 16

    /// Calm, steady revolution period (seconds per full 360° turn).
    private static let revolutionPeriod: TimeInterval = 6.0

    var body: some View {
        ZStack {
            if isActive {
                SwiftUI.TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isActive)) { timeline in
                    let elapsed = timeline.date.timeIntervalSinceReferenceDate
                    let degrees = (elapsed.truncatingRemainder(dividingBy: Self.revolutionPeriod) / Self.revolutionPeriod) * 360.0
                    coloredSafariDisc(angle: .degrees(degrees))
                }
            } else {
                Image(systemName: "safari")
                    .font(.system(size: size - 1.5, weight: .regular))
                    .foregroundStyle(isHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
            }
        }
        .frame(width: size, height: size)
    }

    private func coloredSafariDisc(angle: Angle) -> some View {
        Canvas { context, canvasSize in
            let rect = CGRect(origin: .zero, size: canvasSize)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let radius = min(rect.width, rect.height) * 0.5
            let discRect = rect.insetBy(dx: 0.25, dy: 0.25)

            // Blue linear gradient disc (#19D7FF top -> #1E64F0 bottom), anchored upright
            let discPath = Path(ellipseIn: discRect)
            context.fill(
                discPath,
                with: .linearGradient(
                    Gradient(colors: [
                        Color(red: 0x19 / 255.0, green: 0xD7 / 255.0, blue: 0xFF / 255.0),
                        Color(red: 0x1E / 255.0, green: 0x64 / 255.0, blue: 0xF0 / 255.0),
                    ]),
                    startPoint: CGPoint(x: center.x, y: discRect.minY),
                    endPoint: CGPoint(x: center.x, y: discRect.maxY)
                )
            )

            // Rotate dial ticks and compass needle strictly around the exact geometric center
            // inside Canvas (avoids AppKit CALayer anchorPoint drift from SwiftUI .rotationEffect).
            var rotated = context
            rotated.translateBy(x: center.x, y: center.y)
            rotated.rotate(by: angle)
            rotated.translateBy(x: -center.x, y: -center.y)

            // Circular white tick marks
            let tickCount = 24
            for idx in 0..<tickCount {
                let tickAngle = Double(idx) * (.pi * 2.0 / Double(tickCount))
                let isMajor = idx.isMultiple(of: 2)
                let outerR = radius * 0.87
                let innerR = radius * (isMajor ? 0.67 : 0.76)
                var tick = Path()
                tick.move(to: CGPoint(
                    x: center.x + CGFloat(cos(tickAngle)) * innerR,
                    y: center.y + CGFloat(sin(tickAngle)) * innerR
                ))
                tick.addLine(to: CGPoint(
                    x: center.x + CGFloat(cos(tickAngle)) * outerR,
                    y: center.y + CGFloat(sin(tickAngle)) * outerR
                ))
                rotated.stroke(
                    tick,
                    with: .color(Color.white.opacity(isMajor ? 0.92 : 0.72)),
                    style: StrokeStyle(lineWidth: isMajor ? 0.75 : 0.55, lineCap: .round)
                )
            }

            // Classic two-tone faceted needle (45 deg): top-right red (#FF0000 / #D01414), bottom-left white/gray (#FFFFFF / #ACACAC)
            let tipLength = radius * 0.70
            let waistHalf = radius * 0.17
            let diag: CGFloat = 0.7071067811865475 // cos(45 deg)
            let tipTR = CGPoint(x: center.x + diag * tipLength, y: center.y - diag * tipLength)
            let tipBL = CGPoint(x: center.x - diag * tipLength, y: center.y + diag * tipLength)
            let waistUL = CGPoint(x: center.x - diag * waistHalf, y: center.y - diag * waistHalf)
            let waistLR = CGPoint(x: center.x + diag * waistHalf, y: center.y + diag * waistHalf)

            var shadow = Path()
            shadow.move(to: CGPoint(x: tipTR.x, y: tipTR.y + 0.35))
            shadow.addLine(to: CGPoint(x: waistLR.x, y: waistLR.y + 0.35))
            shadow.addLine(to: CGPoint(x: tipBL.x, y: tipBL.y + 0.35))
            shadow.addLine(to: CGPoint(x: waistUL.x, y: waistUL.y + 0.35))
            shadow.closeSubpath()
            rotated.fill(shadow, with: .color(Color.black.opacity(0.22)))

            var redLight = Path()
            redLight.move(to: center)
            redLight.addLine(to: waistUL)
            redLight.addLine(to: tipTR)
            redLight.closeSubpath()
            rotated.fill(redLight, with: .color(Color(red: 1.0, green: 0.0, blue: 0.0)))

            var redDark = Path()
            redDark.move(to: center)
            redDark.addLine(to: tipTR)
            redDark.addLine(to: waistLR)
            redDark.closeSubpath()
            rotated.fill(redDark, with: .color(Color(red: 0xD0 / 255.0, green: 0x14 / 255.0, blue: 0x14 / 255.0)))

            var whiteLight = Path()
            whiteLight.move(to: center)
            whiteLight.addLine(to: waistUL)
            whiteLight.addLine(to: tipBL)
            whiteLight.closeSubpath()
            rotated.fill(whiteLight, with: .color(Color.white))

            var grayDark = Path()
            grayDark.move(to: center)
            grayDark.addLine(to: tipBL)
            grayDark.addLine(to: waistLR)
            grayDark.closeSubpath()
            rotated.fill(grayDark, with: .color(Color(red: 0xAC / 255.0, green: 0xAC / 255.0, blue: 0xAC / 255.0)))
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Pane composer (explicit per-pane target)

/// Bottom composer bound to exactly one pane's conversation.
///
/// The target is passed explicitly and the created reference is reported back; two split
/// panes never share `MonitorStore.selected`, so a follow-up sent on the right can never
/// leak into the left conversation.
struct PaneComposerView: View {
    @ObservedObject var store: MonitorStore
    @EnvironmentObject var dispatch: DispatchStore
    @EnvironmentObject private var webPreview: WebPreviewStore
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed

    let targetTask: ObservedTask?
    let explicitWebTabID: UUID?
    let entrySurface: LoopEntrySurface
    let customPlaceholder: String?
    let isTargetResolving: Bool
    let trailingAccessory: AnyView?
    var onTaskCreated: (String) -> Void = { _ in }
    var onFocus: () -> Void = {}

    @State private var text = ""
    @State private var attachments: [ComposerAttachment] = []
    @State private var editorHeight: CGFloat = 28
    @State private var isEditorFocused = false
    @State private var isSubmissionInFlight = false
    @State private var sendButtonHovering = false
    @State private var stopButtonHovering = false
    @State private var showMidFlightChoicePopover = false
    @State private var midFlightSelectedOption: FollowUpExecutionMode = .steerNow
    @State private var targetTracker = ComposerTargetIdentityTracker()
    @ObservedObject private var turnStore = ConversationTurnStore.shared

    static func submissionTargetIdentity(for task: ObservedTask?, in store: MonitorStore) -> String {
        guard let task else { return "__new_task__" }
        return "thread:\(store.threadIdentity(for: task))"
    }

    private var currentTargetIdentity: String {
        Self.submissionTargetIdentity(for: targetTask, in: store)
    }

    private var effectiveWebTabID: UUID {
        explicitWebTabID ?? webPreview.activeTabID
    }

    private var effectiveEntrySurface: LoopEntrySurface {
        if entrySurface != .standardConversation {
            return entrySurface
        }
        if let explicitWebTabID {
            return .designPreview(paneID: explicitWebTabID, isSplit: false)
        }
        return .standardConversation
    }

    init(store: MonitorStore,
         targetTask: ObservedTask?,
         explicitWebTabID: UUID? = nil,
         entrySurface: LoopEntrySurface = .standardConversation,
         customPlaceholder: String? = nil,
         isTargetResolving: Bool = false,
         trailingAccessory: AnyView? = nil,
         onTaskCreated: @escaping (String) -> Void = { _ in },
         onFocus: @escaping () -> Void = {}) {
        _store = ObservedObject(wrappedValue: store)
        self.targetTask = targetTask
        self.explicitWebTabID = explicitWebTabID
        self.entrySurface = entrySurface
        self.customPlaceholder = customPlaceholder
        self.isTargetResolving = isTargetResolving
        self.trailingAccessory = trailingAccessory
        self.onTaskCreated = onTaskCreated
        self.onFocus = onFocus
    }

    private var targetPartition: MonitorStore.ThreadTurnPartition? {
        guard let task = targetTask else { return nil }
        return store.threadTurnPartition(for: task)
    }

    private var activeTargetTask: ObservedTask? {
        targetPartition?.primaryTurn
    }

    private var queuedTargetTurns: [ObservedTask] {
        targetPartition?.queuedBehindActive ?? []
    }

    private var pendingQueuedFollowUpForTarget: PendingFollowUp? {
        guard let task = activeTargetTask,
              let pending = turnStore.pendingFollowUp,
              pending.isQueuedBehindRunning,
              pending.threadIdentity == store.threadIdentity(for: task) else {
            return nil
        }
        if let assigned = pending.assignedTaskRef,
           queuedTargetTurns.contains(where: { $0.taskRef == assigned }) {
            return nil
        }
        return pending
    }

    private var pendingAssignedTaskRefForTarget: String? {
        guard let task = activeTargetTask,
              !isSubmissionInFlight,
              !dispatch.isSubmitting,
              let pending = turnStore.pendingFollowUp,
              !pending.isQueuedBehindRunning,
              pending.threadIdentity == store.threadIdentity(for: task),
              let assigned = pending.assignedTaskRef,
              !assigned.isEmpty else {
            return nil
        }
        return assigned
    }

    private var isFollowUpTurnBusy: Bool {
        if pendingAssignedTaskRefForTarget != nil { return true }
        guard let task = activeTargetTask else { return false }
        if MonitorStore.isTurnTerminal(task) { return false }
        return task.monitorStatus == .running ||
            ["QUEUED", "DISPATCHING", "RUNNING"].contains(task.state)
    }

    private var isWaitingForUserInput: Bool {
        guard pendingAssignedTaskRefForTarget == nil,
              let task = activeTargetTask,
              isFollowUpTurnBusy else { return false }
        return task.stage == "WAITING_INPUT" || task.pendingQuestion != nil
    }

    private var placeholder: String {
        if let customPlaceholder, !customPlaceholder.isEmpty {
            return customPlaceholder
        }
        guard let task = activeTargetTask else { return "输入新指令…" }
        if isWaitingForUserInput {
            return "输入回复或选择上方选项…"
        }
        if isFollowUpTurnBusy {
            return "追加指令或纠偏…"
        }
        return "回复 \(task.providerDisplayName)…"
    }

    private var hasNonEmptyText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasContentToSend: Bool {
        hasNonEmptyText || !attachments.isEmpty || webPreview.hasComposableContext(for: effectiveWebTabID)
    }

    private var canSend: Bool {
        if isWaitingForUserInput {
            return hasNonEmptyText && !isSubmissionInFlight && !dispatch.isSubmitting && !isTargetResolving
        }
        return hasContentToSend && !isSubmissionInFlight && !dispatch.isSubmitting && !isTargetResolving
    }

    private var isSendHighlighted: Bool {
        canSend || isEditorFocused || hasContentToSend
    }

    private var isFollowUpTurnStopped: Bool {
        guard !isFollowUpTurnBusy, let task = activeTargetTask else { return false }
        let stoppedStates = ["CANCELLED", "STOPPED"]
        return stoppedStates.contains(task.state.uppercased()) ||
            stoppedStates.contains(task.executionState.uppercased())
    }

    private var isCancellingActiveTask: Bool {
        if let assigned = pendingAssignedTaskRefForTarget,
           dispatch.isCancelling(assigned) {
            return true
        }
        guard let task = activeTargetTask else { return false }
        return dispatch.isCancelling(task.taskRef)
    }

    /// True only while the active agent turn is genuinely running & connected.
    /// Immediately stops if the observer disconnects, authority is non-LIVE, or the
    /// agent pauses for user input / completes / cancels.
    private var isAgentActivelyThinking: Bool {
        guard isFollowUpTurnBusy, let task = activeTargetTask else { return false }
        if pendingAssignedTaskRefForTarget != nil {
            return !isCancellingActiveTask
        }
        guard store.errorCategory == nil else { return false }
        if let liveness = store.health?.authorityLiveness, liveness.uppercased() != "LIVE" {
            return false
        }
        if task.stage == "WAITING_INPUT" || task.pendingQuestion != nil {
            return false
        }
        if isCancellingActiveTask {
            return false
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let error = dispatch.submitError {
                Text(error)
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.error)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
            }

            if !queuedTargetTurns.isEmpty || pendingQueuedFollowUpForTarget != nil {
                QueuedFollowUpStrip(
                    queuedTurns: queuedTargetTurns,
                    pendingFollowUp: pendingQueuedFollowUpForTarget,
                    turnStore: turnStore,
                    dispatch: dispatch,
                    onSteerNow: { queuedTask in
                        Task {
                            _ = await dispatch.promoteQueuedFollowUp(queuedTask, monitor: store)
                        }
                    },
                    onCancelAndRestore: { queuedTask in
                        Task {
                            if let restored = await dispatch.cancelQueuedFollowUp(queuedTask, monitor: store) {
                                let clean = restored.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !clean.isEmpty {
                                    text = TaskComposerCard.mergeFailedDraftText(draftText: clean, currentText: text)
                                    isEditorFocused = true
                                }
                            }
                        }
                    }
                )
                .padding(.horizontal, 4)
                .saturation(isPaneDimmed ? 0.35 : 1.0)
                .opacity(isPaneDimmed ? 0.58 : 1.0)
            }

            if let task = activeTargetTask, task.isExternalSession {
                externalNote(task)
                    .saturation(isPaneDimmed ? 0.35 : 1.0)
                    .opacity(isPaneDimmed ? 0.50 : 1.0)
            } else {
                composerRow
                    .saturation(isPaneDimmed ? 0.35 : 1.0)
                    .opacity(isPaneDimmed ? 0.58 : 1.0)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .background(Color.clear)
        .onAppear {
            targetTracker.currentKey = currentTargetIdentity
        }
        .onChange(of: currentTargetIdentity) { _, newIdentity in
            showMidFlightChoicePopover = false
            targetTracker.currentKey = newIdentity
            if targetTracker.inFlightSubmissionID != nil {
                targetTracker.inFlightSubmissionID = nil
                isSubmissionInFlight = false
            }
            if dispatch.submitError != nil {
                dispatch.submitError = nil
            }
        }
        .onChange(of: isFollowUpTurnBusy) { _, busy in
            if !busy && showMidFlightChoicePopover {
                showMidFlightChoicePopover = false
            }
        }
        .onChange(of: hasContentToSend) { _, hasContent in
            if !hasContent && showMidFlightChoicePopover {
                showMidFlightChoicePopover = false
            }
        }
        .onChange(of: isEditorFocused) { focused in
            if focused { onFocus() }
        }
        .background {
            if isFollowUpTurnBusy && !isCancellingActiveTask && !showMidFlightChoicePopover {
                Button("") {
                    cancelActiveTask()
                }
                .keyboardShortcut(.cancelAction)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            }
        }
    }

    private var followUpProviderID: String? {
        guard let task = targetTask else { return nil }
        let raw = task.providerText.lowercased()
        if raw.contains("pi") { return "pi" }
        return (raw.contains("agy") || raw.contains("gemini")) ? "agy" : "claude"
    }

    private func appendPickedAttachments() {
        onFocus()
        let picked = ComposerAttachment.pickViaOpenPanel()
        guard !picked.isEmpty else { return }
        for item in picked where !attachments.contains(where: { $0.url == item.url }) {
            attachments.append(item)
        }
    }

    private var composerRow: some View {
        let isMultiline = editorHeight > 36
        let targetWebTabID = effectiveWebTabID
        return VStack(alignment: .leading, spacing: 6) {
            if webPreview.hasComposableContext(for: targetWebTabID) {
                WebPreviewPinStrip(webPreview: webPreview, tabID: targetWebTabID)
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
            }

            if !attachments.isEmpty {
                ComposerAttachmentStrip(attachments: $attachments)
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
            }

            let showCompanionStop = isFollowUpTurnBusy && !isWaitingForUserInput && hasContentToSend
            HStack(alignment: isMultiline ? .bottom : .center, spacing: 7) {
                ComposerAttachButton(compact: true) {
                    appendPickedAttachments()
                }
                .padding(.bottom, isMultiline ? 1 : 0)

                EnterToSendTextEditor(
                    text: $text,
                    dynamicHeight: $editorHeight,
                    isFocused: $isEditorFocused,
                    placeholder: placeholder,
                    minHeight: 28,
                    maxHeight: 140,
                    verticalInset: 5,
                    onSubmit: { handlePrimarySubmit() },
                    onCommandSubmit: { handleCommandSubmit() },
                    onOptionSubmit: { handleOptionSubmit() },
                    onInterceptNavigationKey: { keyCode, flags in
                        handleChoiceNavigationKey(keyCode: keyCode, flags: flags)
                    },
                    onEscape: {
                        if showMidFlightChoicePopover {
                            showMidFlightChoicePopover = false
                        } else if isFollowUpTurnBusy && !isCancellingActiveTask {
                            cancelActiveTask()
                        }
                    }
                )
                .frame(height: editorHeight)

                if let trailingAccessory {
                    trailingAccessory
                        .padding(.bottom, isMultiline ? 1 : 0)
                }

                ModelEffortSelectorButton(
                    dispatch: dispatch,
                    fixedProvider: followUpProviderID,
                    taskContext: activeTargetTask.map { ComposerTaskModelContext(task: $0, threadIdentity: store.threadIdentity(for: $0)) },
                    compact: true,
                    isThinkingActive: isAgentActivelyThinking
                )
                .padding(.bottom, isMultiline ? 1 : 0)

                if showCompanionStop {
                    companionStopButton
                        .padding(.bottom, isMultiline ? 2 : 0)
                }

                sendButton
                    .nativeFloatingPopover(isPresented: $showMidFlightChoicePopover, preferredEdge: .maxY) {
                        MidFlightSubmitChoicePopover(
                            selectedOption: $midFlightSelectedOption,
                            onSelect: { chosen in
                                showMidFlightChoicePopover = false
                                submit(executionMode: chosen)
                            }
                        )
                    }
                    .padding(.bottom, isMultiline ? 0.5 : 0)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 7)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(DS.Palette.surfaceSecondary))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func externalNote(_ task: ObservedTask) -> some View {
        let hasLaunchCommand = TmuxSessionAccess.command(for: task) != nil
        let linkLabel = "打开 CMUX 进入 tmux 交互"

        return HStack(spacing: 6) {
            Spacer(minLength: 0)
            Image(systemName: "eye")
                .font(.system(size: 10.5))
                .foregroundStyle(DS.Palette.textTertiary)
            Text("外部终端会话（只读）—")
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(1)
            if hasLaunchCommand {
                Button {
                    TmuxSessionAccess.open(task)
                } label: {
                    Text(linkLabel)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.accent)
                        .underline()
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { inside in
                    if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                }
                .help(TmuxSessionAccess.command(for: task) ?? linkLabel)
            } else {
                Text("请在终端或 tmux 中继续交互")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 17).fill(DS.Palette.surfaceSecondary))
        .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private var companionStopButton: some View {
        Button {
            showMidFlightChoicePopover = false
            cancelActiveTask()
        } label: {
            ZStack {
                Circle()
                    .fill(stopButtonHovering ? DS.Palette.error.opacity(0.18) : DS.Palette.surface)
                    .frame(width: 22, height: 22)
                    .overlay(
                        Circle().strokeBorder(
                            stopButtonHovering ? DS.Palette.error.opacity(0.45) : DS.Palette.border,
                            lineWidth: 1
                        )
                    )
                if isCancellingActiveTask {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.5)
                } else {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(stopButtonHovering ? DS.Palette.error : DS.Palette.textSecondary)
                }
            }
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { stopButtonHovering = $0 }
        .disabled(isCancellingActiveTask)
        .help("停止当前执行轮次")
    }

    private var sendButton: some View {
        let hasMidFlightContent = isWaitingForUserInput ? hasNonEmptyText : hasContentToSend
        let runningMode = isFollowUpTurnBusy && !hasMidFlightContent
        let stoppedMode = !runningMode && isFollowUpTurnStopped && !hasContentToSend
        let buttonDisabled: Bool = {
            if runningMode { return isCancellingActiveTask }
            if stoppedMode { return dispatch.isSubmitting }
            return !canSend
        }()

        let circleFill: Color = {
            if runningMode {
                return sendButtonHovering ? DS.Palette.accent : DS.Palette.accent.opacity(0.45)
            }
            if stoppedMode {
                return DS.Palette.accent
            }
            if isSendHighlighted {
                return DS.Palette.accent.opacity(canSend ? (sendButtonHovering ? 0.92 : 1.0) : 0.88)
            }
            return DS.Palette.surface
        }()

        let helpText: String = {
            if runningMode { return "点击停止当前任务（或按 Esc 取消）" }
            if stoppedMode { return "点击恢复继续执行" }
            if isFollowUpTurnBusy && !isWaitingForUserInput {
                return "追加指令（Enter 选择 · ⌘Enter 马上追加 · ⌥Enter 按顺序执行）"
            }
            return "发送（Enter · Shift+Enter 换行）"
        }()

        return Button {
            if runningMode {
                cancelActiveTask()
            } else if stoppedMode {
                resumeStoppedTask()
            } else {
                handlePrimarySubmit()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(circleFill)
                    .frame(width: 26, height: 26)
                if isSubmissionInFlight || dispatch.isSubmitting || (runningMode && isCancellingActiveTask) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.6)
                } else if runningMode {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(sendButtonHovering ? 1.0 : 0.78))
                } else if stoppedMode {
                    Image(systemName: sendButtonHovering ? "play.fill" : "stop.fill")
                        .font(.system(size: sendButtonHovering ? 9.5 : 9, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .offset(x: sendButtonHovering ? 0.5 : 0)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isSendHighlighted ? Color.white : DS.Palette.textTertiary)
                }
            }
            .animation(.easeOut(duration: 0.14), value: isSendHighlighted)
            .animation(.easeOut(duration: 0.14), value: canSend)
            .animation(.easeOut(duration: 0.14), value: runningMode)
            .animation(.easeOut(duration: 0.14), value: stoppedMode)
            .animation(.easeOut(duration: 0.14), value: sendButtonHovering)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { sendButtonHovering = $0 }
        .disabled(buttonDisabled)
        .help(helpText)
    }

    private func cancelActiveTask() {
        guard let task = activeTargetTask, isFollowUpTurnBusy, !isCancellingActiveTask else { return }
        let overrideRef = pendingAssignedTaskRefForTarget
        Task {
            _ = await dispatch.cancelTask(task, monitor: store, overrideTaskRef: overrideRef)
        }
    }

    private func resumeStoppedTask() {
        guard let task = targetTask,
              isFollowUpTurnStopped,
              !dispatch.isSubmitting else { return }
        Task {
            if let created = await dispatch.submitFollowUpReference(
                task: task,
                threadIdentity: store.threadIdentity(for: task),
                prompt: "继续执行",
                attachments: [],
                monitor: store
            ) {
                onTaskCreated(created)
            }
        }
    }

    private func handlePrimarySubmit() {
        guard canSend else { return }
        if isWaitingForUserInput {
            showMidFlightChoicePopover = false
            submit(executionMode: .standard)
            return
        }
        if isFollowUpTurnBusy {
            if showMidFlightChoicePopover {
                let chosen = midFlightSelectedOption
                showMidFlightChoicePopover = false
                submit(executionMode: chosen)
            } else {
                midFlightSelectedOption = .steerNow
                showMidFlightChoicePopover = true
            }
            return
        }
        submit(executionMode: .standard)
    }

    private func handleCommandSubmit() {
        guard canSend else { return }
        showMidFlightChoicePopover = false
        let modeToUse: FollowUpExecutionMode = (isFollowUpTurnBusy && !isWaitingForUserInput) ? .steerNow : .standard
        submit(executionMode: modeToUse)
    }

    private func handleOptionSubmit() {
        guard canSend else { return }
        showMidFlightChoicePopover = false
        let modeToUse: FollowUpExecutionMode = (isFollowUpTurnBusy && !isWaitingForUserInput) ? .queueInOrder : .standard
        submit(executionMode: modeToUse)
    }

    private func handleChoiceNavigationKey(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        guard showMidFlightChoicePopover else { return false }
        if keyCode == 126 || keyCode == 125 || keyCode == 48 {
            midFlightSelectedOption = (midFlightSelectedOption == .steerNow) ? .queueInOrder : .steerNow
            return true
        }
        return false
    }

    private func submit(executionMode: FollowUpExecutionMode = .standard) {
        showMidFlightChoicePopover = false
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let capturedTabID = effectiveWebTabID
        let capturedTab = webPreview.tab(for: capturedTabID)
        let capturedPageURL = capturedTab.resolvedURL?.absoluteString ?? capturedTab.urlString
        let capturedViewport = capturedTab.viewportPreset
        let capturedPins = webPreview.pins(for: capturedTabID)
        let capturedConsoleErrors = webPreview.shouldAttachConsoleErrors(for: capturedTabID)
            ? webPreview.consoleErrors(for: capturedTabID)
            : []
        let hasWebContext = !capturedPins.isEmpty || !capturedConsoleErrors.isEmpty

        if isWaitingForUserInput, let waitingTask = activeTargetTask {
            guard !content.isEmpty, canSend else { return }
            let draftText = text
            let submittedTargetIdentity = currentTargetIdentity
            let submissionID = UUID()
            targetTracker.currentKey = submittedTargetIdentity
            targetTracker.inFlightSubmissionID = submissionID
            isSubmissionInFlight = true
            dispatch.submitError = nil
            text = ""
            Task {
                do {
                    let target = turnStore.resolveTarget(for: waitingTask)
                    _ = try await DispatchClient.sendInput(target: target, taskRef: waitingTask.taskRef, input: content)
                    if targetTracker.inFlightSubmissionID == submissionID {
                        targetTracker.inFlightSubmissionID = nil
                        isSubmissionInFlight = false
                    }
                    store.wakePolling()
                    await store.refresh()
                } catch {
                    if targetTracker.inFlightSubmissionID == submissionID {
                        targetTracker.inFlightSubmissionID = nil
                        isSubmissionInFlight = false
                    }
                    dispatch.submitError = error.localizedDescription
                    if targetTracker.currentKey == submittedTargetIdentity {
                        text = TaskComposerCard.mergeFailedDraftText(draftText: draftText, currentText: text)
                    }
                }
            }
            return
        }

        guard (!content.isEmpty || !attachments.isEmpty || hasWebContext), canSend else { return }
        let effectiveFollowUpMode: FollowUpExecutionMode = isFollowUpTurnBusy ? executionMode : .standard
        let consumedPinIDs = Set(capturedPins.map(\.id))
        let consumedConsoleErrorIDs = Set(capturedConsoleErrors.map(\.id))
        let draftText = text
        let draftAttachments = attachments
        let task = activeTargetTask ?? targetTask
        let submittedTargetIdentity = currentTargetIdentity
        let submissionID = UUID()
        let submittedBinding = (task == nil) ? dispatch.currentNewTaskSubmissionBinding() : nil
        targetTracker.currentKey = submittedTargetIdentity
        targetTracker.inFlightSubmissionID = submissionID
        isSubmissionInFlight = true
        text = ""
        attachments = []

        let capturedEntrySurface = effectiveEntrySurface

        Task {
            var finalAttachments = draftAttachments
            var hasSnapshot = false
            if !capturedPins.isEmpty {
                let snapshotURL = await webPreview.captureAnnotatedSnapshot(for: capturedTabID)
                if let snapshotURL {
                    finalAttachments.append(ComposerAttachment(url: snapshotURL))
                    hasSnapshot = true
                }
            }
            let finalPrompt = WebPreviewPromptFormatter.composeSubmissionPrompt(
                userText: content,
                entrySurface: capturedEntrySurface,
                pageURL: capturedPageURL,
                viewportPreset: capturedViewport,
                pins: capturedPins,
                consoleErrors: capturedConsoleErrors,
                hasAnnotatedSnapshot: hasSnapshot
            )

            let created: String?
            if let task {
                created = await dispatch.submitFollowUpReference(
                    task: task,
                    threadIdentity: store.threadIdentity(for: task),
                    prompt: finalPrompt,
                    attachments: finalAttachments,
                    executionMode: effectiveFollowUpMode,
                    monitor: store
                )
            } else {
                created = await dispatch.submitNewTaskReference(
                    prompt: finalPrompt,
                    attachments: finalAttachments,
                    binding: submittedBinding,
                    monitor: store
                )
            }
            let stillSameTarget = (targetTracker.currentKey == submittedTargetIdentity)
            if targetTracker.inFlightSubmissionID == submissionID {
                targetTracker.inFlightSubmissionID = nil
                isSubmissionInFlight = false
            }
            if let created {
                if hasWebContext {
                    webPreview.consumeSubmittedContext(
                        for: capturedTabID,
                        consumedPinIDs: consumedPinIDs,
                        consumedConsoleErrorIDs: consumedConsoleErrorIDs
                    )
                }
                if task == nil {
                    dispatch.resetNewTaskSubmissionBinding(matching: submittedBinding)
                }
                if stillSameTarget {
                    onTaskCreated(created)
                }
            } else {
                if let submittedBinding {
                    dispatch.restoreNewTaskSubmissionBindingIfUnchangedOrDefault(submittedBinding)
                }
                if stillSameTarget {
                    text = TaskComposerCard.mergeFailedDraftText(draftText: draftText, currentText: text)
                    attachments = TaskComposerCard.mergeFailedDraftAttachments(
                        draftAttachments: draftAttachments,
                        currentAttachments: attachments
                    )
                }
            }
        }
    }
}

// MARK: - Codex Desktop-style Mid-Flight Submit Choice Popover & Queued Follow-Up Strip

private struct MidFlightSubmitChoicePopover: View {
    @Binding var selectedOption: FollowUpExecutionMode
    let onSelect: (FollowUpExecutionMode) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            optionRow(
                mode: .steerNow,
                icon: "bolt.fill",
                title: "马上追加",
                shortcut: "⌘↵"
            )
            optionRow(
                mode: .queueInOrder,
                icon: "text.append",
                title: "按顺序执行",
                shortcut: "⌥↵"
            )
        }
        .padding(5)
        .frame(width: 214)
        .loopPopoverGlassSurface(cornerRadius: 11)
    }

    private func optionRow(
        mode: FollowUpExecutionMode,
        icon: String,
        title: String,
        shortcut: String
    ) -> some View {
        let isSelected = (selectedOption == mode)
        return Button {
            onSelect(mode)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isSelected ? DS.Palette.accent : DS.Palette.textSecondary)
                    .frame(width: 14)

                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(DS.Palette.textPrimary)

                Spacer(minLength: 8)

                Text(isSelected ? "↵ · \(shortcut)" : shortcut)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(isSelected ? DS.Palette.accent : DS.Palette.textTertiary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? DS.Palette.accent.opacity(0.14) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isSelected ? DS.Palette.accent.opacity(0.26) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { inside in
            if inside && selectedOption != mode {
                selectedOption = mode
            }
        }
    }
}

private struct QueuedFollowUpStrip: View {
    let queuedTurns: [ObservedTask]
    let pendingFollowUp: PendingFollowUp?
    @ObservedObject var turnStore: ConversationTurnStore
    @ObservedObject var dispatch: DispatchStore
    let onSteerNow: (ObservedTask) -> Void
    let onCancelAndRestore: (ObservedTask) -> Void

    private var totalCount: Int {
        queuedTurns.count + (pendingFollowUp == nil ? 0 : 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(queuedTurns.enumerated()), id: \.element.taskRef) { index, turn in
                QueuedFollowUpItemRow(
                    badgeText: dispatch.isSteering(turn.taskRef)
                        ? "切换中"
                        : (totalCount > 1 ? "排队 #\(index + 1)" : "排队中"),
                    promptText: singleLinePreview(for: turn),
                    isBusy: dispatch.isSteering(turn.taskRef) || dispatch.isCancelling(turn.taskRef),
                    onSteerNow: { onSteerNow(turn) },
                    onCancel: { onCancelAndRestore(turn) }
                )
            }
            if let pending = pendingFollowUp {
                QueuedFollowUpItemRow(
                    badgeText: totalCount > 1 ? "排队 #\(totalCount)" : "排队中",
                    promptText: collapseSingleLine(pending.prompt),
                    isBusy: true,
                    onSteerNow: nil,
                    onCancel: nil
                )
            }
        }
    }

    private func singleLinePreview(for turn: ObservedTask) -> String {
        let raw = turnStore.prompt(for: turn.taskRef) ?? turn.title ?? ""
        let collapsed = collapseSingleLine(raw)
        return collapsed.isEmpty ? "追加指令" : collapsed
    }

    private func collapseSingleLine(_ raw: String) -> String {
        raw.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

private struct QueuedFollowUpItemRow: View {
    let badgeText: String
    let promptText: String
    let isBusy: Bool
    let onSteerNow: (() -> Void)?
    let onCancel: (() -> Void)?

    @State private var steerHovering = false
    @State private var cancelHovering = false

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                if isBusy {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.6)
                        .frame(width: 11, height: 11)
                } else {
                    Image(systemName: "clock")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                Text(badgeText)
                    .font(.system(size: 10.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(isBusy ? DS.Palette.accent : DS.Palette.textSecondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(isBusy ? DS.Palette.accent.opacity(0.12) : DS.Palette.surface)
            )

            Text(promptText)
                .font(.system(size: 12))
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            if let onSteerNow {
                Button(action: onSteerNow) {
                    HStack(spacing: 3) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9, weight: .semibold))
                        Text("马上追加")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule(style: .continuous)
                            .fill(DS.Palette.accent.opacity(steerHovering ? 0.20 : 0.11))
                    )
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(isBusy)
                .onHover { steerHovering = $0 }
                .help("中断当前轮次并马上执行此条追加指令")
            }

            if let onCancel {
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(cancelHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                        .frame(width: 20, height: 20)
                        .background(
                            Circle()
                                .fill(cancelHovering ? DS.Palette.hover : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(isBusy)
                .onHover { cancelHovering = $0 }
                .help("取消排队并放回输入框")
            }
        }
        .padding(.leading, 7)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DS.Palette.surfaceSecondary.opacity(0.88))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DS.Palette.border.opacity(0.75), lineWidth: 1)
        )
    }
}

// MARK: - Enter-to-send NSTextView (IME-safe)

struct EnterToSendTextEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var dynamicHeight: CGFloat
    @Binding var isFocused: Bool
    let placeholder: String
    var minHeight: CGFloat = 28
    var maxHeight: CGFloat = 160
    var verticalInset: CGFloat = 5
    let onSubmit: () -> Void
    var onCommandSubmit: (() -> Void)? = nil
    var onOptionSubmit: (() -> Void)? = nil
    var onInterceptNavigationKey: ((UInt16, NSEvent.ModifierFlags) -> Bool)? = nil
    var onEscape: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.wantsLayer = true
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.alphaValue = context.environment.isWorkspacePaneDimmed ? 0.55 : 1.0

        let textView = ComposerNSTextView()
        textView.delegate = context.coordinator
        textView.onEnterSubmit = { context.coordinator.parent.onSubmit() }
        textView.onCommandEnter = { context.coordinator.parent.onCommandSubmit?() ?? context.coordinator.parent.onSubmit() }
        textView.onOptionEnter = { context.coordinator.parent.onOptionSubmit?() }
        textView.onInterceptNavigationKey = { keyCode, flags in
            context.coordinator.parent.onInterceptNavigationKey?(keyCode, flags) ?? false
        }
        textView.onEscapePressed = { context.coordinator.parent.onEscape?() }
        textView.onFocusChanged = { focused in
            DispatchQueue.main.async {
                if context.coordinator.parent.isFocused != focused {
                    context.coordinator.parent.isFocused = focused
                }
            }
        }
        textView.placeholderString = placeholder
        textView.font = NSFont.systemFont(ofSize: 13.5)
        textView.textColor = NSColor.labelColor
        textView.drawsBackground = false
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.textContainerInset = NSSize(width: 2, height: verticalInset)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text

        scrollView.documentView = textView
        context.coordinator.textView = textView
        DispatchQueue.main.async {
            context.coordinator.recalculateHeight()
            if context.coordinator.parent.isFocused,
               let window = textView.window,
               window.firstResponder !== textView {
                window.makeFirstResponder(textView)
                let end = (textView.string as NSString).length
                textView.setSelectedRange(NSRange(location: end, length: 0))
            }
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        let targetAlpha: CGFloat = context.environment.isWorkspacePaneDimmed ? 0.55 : 1.0
        if abs(scrollView.alphaValue - targetAlpha) > 0.01 {
            scrollView.alphaValue = targetAlpha
        }
        guard let textView = scrollView.documentView as? ComposerNSTextView else { return }
        if textView.placeholderString != placeholder {
            textView.placeholderString = placeholder
            textView.needsDisplay = true
        }
        if abs(textView.textContainerInset.height - verticalInset) > 0.5 {
            textView.textContainerInset = NSSize(width: 2, height: verticalInset)
        }
        if textView.string != text && !textView.hasMarkedText() {
            textView.string = text
            textView.needsDisplay = true
            DispatchQueue.main.async { context.coordinator.recalculateHeight() }
        }
        if isFocused && textView.window?.firstResponder !== textView {
            DispatchQueue.main.async {
                guard context.coordinator.parent.isFocused,
                      let window = textView.window,
                      window.firstResponder !== textView else { return }
                window.makeFirstResponder(textView)
                let end = (textView.string as NSString).length
                textView.setSelectedRange(NSRange(location: end, length: 0))
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: EnterToSendTextEditor
        weak var textView: ComposerNSTextView?

        init(_ parent: EnterToSendTextEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            parent.text = tv.string
            tv.needsDisplay = true
            recalculateHeight()
        }

        func recalculateHeight() {
            guard let tv = textView,
                  let layoutManager = tv.layoutManager,
                  let container = tv.textContainer else { return }
            layoutManager.ensureLayout(for: container)
            let used = ceil(layoutManager.usedRect(for: container).height + tv.textContainerInset.height * 2)
            let clamped = min(max(used, parent.minHeight), parent.maxHeight)
            if abs(parent.dynamicHeight - clamped) > 0.5 {
                parent.dynamicHeight = clamped
            }
        }
    }
}

final class ComposerNSTextView: NSTextView {
    var placeholderString: String = ""
    var onEnterSubmit: (() -> Void)?
    var onCommandEnter: (() -> Void)?
    var onOptionEnter: (() -> Void)?
    var onInterceptNavigationKey: ((UInt16, NSEvent.ModifierFlags) -> Bool)?
    var onEscapePressed: (() -> Void)?
    var onFocusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onFocusChanged?(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChanged?(false) }
        return resigned
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if !hasMarkedText() {
            if isReturn {
                if flags.contains(.command), let onCommandEnter {
                    onCommandEnter()
                    return
                }
                if flags.contains(.option) && !flags.contains(.shift), let onOptionEnter {
                    onOptionEnter()
                    return
                }
                if !flags.contains(.shift) {
                    onEnterSubmit?()
                    return
                }
            }
            if let onInterceptNavigationKey,
               onInterceptNavigationKey(event.keyCode, flags) {
                return
            }
            if event.keyCode == 53, let onEscapePressed {
                onEscapePressed()
                return
            }
        }
        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !hasMarkedText() && !placeholderString.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.systemFont(ofSize: 13.5),
                .foregroundColor: NSColor.placeholderTextColor,
            ]
            let point = NSPoint(x: textContainerInset.width + 5, y: textContainerInset.height)
            (placeholderString as NSString).draw(at: point, withAttributes: attrs)
        }
    }
}

// MARK: - Codex Desktop-style Translucent Model & Reasoning Effort Selector

struct ComposerTaskModelContext {
    let task: ObservedTask
    let threadIdentity: String
}

struct ModelEffortSelectorButton: View {
    @ObservedObject var dispatch: DispatchStore
    /// When non-nil (e.g. inside an existing `agy` or `claude` conversation),
    /// pins the popover to that provider so follow-up turns configure it directly.
    let fixedProvider: String?
    /// When non-nil, binds the selector to the viewed task's actual model & effort
    /// (with optional per-thread overrides) instead of the global new-task default.
    var taskContext: ComposerTaskModelContext? = nil
    var compact: Bool = false
    var isThinkingActive: Bool = false

    @State private var hovering = false
    @State private var popoverOpen = false

    private var providerID: String {
        (fixedProvider ?? dispatch.selectedCLI).lowercased()
    }

    var body: some View {
        let isAuto = taskContext == nil && providerID == "auto"
        let preset: CLIModelPreset = taskContext.map {
            dispatch.effectiveModelPreset(for: $0.task, threadIdentity: $0.threadIdentity)
        } ?? dispatch.activeModelPreset(for: providerID)
        let effort: ReasoningEffortLevel? = taskContext.map {
            dispatch.effectiveEffort(for: $0.task, threadIdentity: $0.threadIdentity)
        } ?? (preset.supportsEffort ? dispatch.selectedEffort(for: providerID) : nil)
        let modelLabel = isAuto ? "Auto" : (compact ? preset.compactBadge : preset.shortBadge)
        let secondaryLabel: String? = isAuto ? "JEV" : (preset.supportsEffort ? effort?.displayName : nil)
        let helpText: String = {
            if taskContext != nil {
                let suffix = effort.map { " · \($0.displayName)" } ?? ""
                return "当前会话模型：\(preset.label)\(suffix) · 点击可切换下轮模型与强度"
            }
            return "选择模型与推理强度"
        }()
        let active = hovering || popoverOpen

        Button {
            popoverOpen.toggle()
        } label: {
            HStack(spacing: 5) {
                Text(modelLabel)
                    .interfaceFont(size: compact ? 11.5 : 12, weight: .regular)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                if let secondaryLabel {
                    Text(secondaryLabel)
                        .interfaceFont(size: compact ? 11.5 : 12, weight: .regular)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, compact ? 9 : 11)
            .frame(height: compact ? 25 : 27)
            .background(
                Capsule()
                    .fill(
                        isThinkingActive
                            ? DS.Palette.accent.opacity(active ? 0.11 : 0.065)
                            : Color.primary.opacity(active ? 0.08 : 0.04)
                    )
            )
            .overlay(
                ZStack {
                    Capsule()
                        .strokeBorder(Color.primary.opacity(active ? 0.14 : 0.07), lineWidth: 1)
                    if isThinkingActive {
                        SwiftUI.TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isThinkingActive)) { timeline in
                            let angle = (timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.2) / 2.2) * 360.0
                            Capsule()
                                .strokeBorder(
                                    AngularGradient(
                                        gradient: Gradient(stops: [
                                            .init(color: Color.clear, location: 0.0),
                                            .init(color: DS.Palette.accent.opacity(0.18), location: 0.52),
                                            .init(color: DS.Palette.accent.opacity(0.92), location: 0.88),
                                            .init(color: Color.white.opacity(0.75), location: 0.96),
                                            .init(color: Color.clear, location: 1.0),
                                        ]),
                                        center: .center,
                                        angle: .degrees(angle)
                                    ),
                                    lineWidth: 1.5
                                )
                        }
                        .allowsHitTesting(false)
                        .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.18), value: isThinkingActive)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .fixedSize()
        .onHover { hovering = $0 }
        .help(isThinkingActive ? "\(helpText) · 运行正常（思考中）" : helpText)
        .nativeFloatingPopover(isPresented: $popoverOpen, preferredEdge: .maxY) {
            CodexModelEffortPopoverView(
                dispatch: dispatch,
                fixedProvider: fixedProvider,
                taskContext: taskContext
            )
        }
    }
}

private struct CodexModelEffortPopoverView: View {
    enum Page {
        case overview
        case modelPicker
    }

    @ObservedObject var dispatch: DispatchStore
    let fixedProvider: String?
    var taskContext: ComposerTaskModelContext? = nil

    @State private var page: Page = .overview
    @State private var resetHovering = false
    @State private var modelLinkHovering = false
    @State private var backHovering = false
    @State private var probeHovering = false

    private var providerID: String {
        (fixedProvider ?? dispatch.selectedCLI).lowercased()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch page {
            case .overview:
                overviewPage
            case .modelPicker:
                modelPickerPage
            }
        }
        .frame(width: 268)
        .task {
            if dispatch.currentCLIOptions.contains(where: { !$0.available }) {
                await dispatch.probeSelectedTargetIfNeeded()
            }
        }
    }

    // MARK: Overview Page (Codex Desktop frosted layout)

    private var overviewPage: some View {
        let isAuto = taskContext == nil && providerID == "auto"
        let preset: CLIModelPreset = taskContext.map {
            dispatch.effectiveModelPreset(for: $0.task, threadIdentity: $0.threadIdentity)
        } ?? dispatch.activeModelPreset(for: providerID)
        let effort: ReasoningEffortLevel? = taskContext.map {
            dispatch.effectiveEffort(for: $0.task, threadIdentity: $0.threadIdentity)
        } ?? (preset.supportsEffort ? dispatch.selectedEffort(for: providerID) : nil)
        let canReset: Bool = taskContext.map {
            dispatch.hasThreadOverride(for: $0.threadIdentity)
        } ?? dispatch.hasNonDefaultModelOrEffort(for: providerID)
        let modelTitle = preset.isCLIDefault
            ? "\(CLIProviderOption.displayName(for: providerID)) 默认"
            : preset.label

        return VStack(spacing: 12) {
            if fixedProvider == nil {
                HStack(spacing: 3) {
                    ForEach(dispatch.currentCLIOptionsWithAuto) { option in
                        CodexCLIProviderSegment(
                            option: option,
                            selected: dispatch.selectedCLI.lowercased() == option.id.lowercased()
                        ) {
                            dispatch.selectedCLI = option.id
                        }
                    }
                }
                .padding(3)
                .background(
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .fill(Color.primary.opacity(0.055))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
            }

            if isAuto {
                autoTierMatrix
            } else {

            VStack(spacing: 2) {
                ZStack {
                    Text(preset.supportsEffort ? (effort?.displayName ?? "默认强度") : "多智能体编排")
                        .interfaceFont(size: 14, weight: .regular)
                        .foregroundStyle(preset.supportsEffort ? DS.Palette.accent : DS.Palette.textSecondary)

                    HStack {
                        Spacer()
                        Button {
                            if let ctx = taskContext {
                                dispatch.resetThreadOverride(for: ctx.threadIdentity)
                            } else {
                                dispatch.resetModelAndEffort(for: providerID)
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11.5, weight: .regular))
                                .foregroundStyle(
                                    resetHovering
                                        ? DS.Palette.textPrimary
                                        : (canReset ? DS.Palette.textSecondary : DS.Palette.textTertiary.opacity(0.75))
                                )
                                .frame(width: 24, height: 24)
                                .background(
                                    Circle()
                                        .fill(resetHovering ? Color.primary.opacity(0.08) : Color.clear)
                                )
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .onHover { resetHovering = $0 }
                        .help(taskContext != nil ? "恢复为当前会话原模型" : "恢复默认模型与强度")
                    }
                }

                Button {
                    page = .modelPicker
                } label: {
                    HStack(spacing: 4) {
                        Text(modelTitle)
                            .interfaceFont(size: 12.5, weight: .regular)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .regular))
                            .opacity(0.75)
                    }
                    .foregroundStyle(modelLinkHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(modelLinkHovering ? Color.primary.opacity(0.07) : Color.clear)
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { modelLinkHovering = $0 }
            }

            if preset.supportsEffort {
                CodexEffortCapsuleSlider(
                    levels: preset.supportedEfforts,
                    selection: Binding(
                        get: {
                            if let ctx = taskContext {
                                return dispatch.effectiveEffort(for: ctx.task, threadIdentity: ctx.threadIdentity) ?? .high
                            }
                            return dispatch.selectedEffort(for: providerID)
                        },
                        set: {
                            if let ctx = taskContext {
                                dispatch.setThreadEffort($0, for: ctx.task, threadIdentity: ctx.threadIdentity)
                            } else {
                                dispatch.setSelectedEffort($0, for: providerID)
                            }
                        }
                    )
                )
                .padding(.top, 2)
            } else {
                Text("固定编排策略，无需单独指定强度")
                    .interfaceFont(size: 11, weight: .regular)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
    }

    private var autoTierMatrix: some View {
        let tiers: [(code: String, model: String)] = [
            ("L0", "Pi · DeepSeek V4.1 Flash"),
            ("L1", "AGY · 4 Helium"),
            ("L2", "Pi · DeepSeek V4.1 / AGY · 4 Neon"),
            ("L3", "AGY · 4 Carbon"),
        ]
        return VStack(spacing: 5) {
            ForEach(tiers, id: \.code) { item in
                HStack(spacing: 8) {
                    Text(item.code)
                        .font(DS.Font.mono(10.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 22, alignment: .leading)
                    Text(item.model)
                        .interfaceFont(size: 12, weight: .regular)
                        .foregroundStyle(DS.Palette.textPrimary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.035))
                )
            }
        }
    }

    // MARK: Model Picker Page

    private var modelPickerPage: some View {
        let presets = CLIModelPreset.allPresets(for: providerID)
        let currentID: String = taskContext.map {
            dispatch.effectiveSelectedModelID(for: $0.task, threadIdentity: $0.threadIdentity)
        } ?? dispatch.selectedModelID(for: providerID)
        let groups = groupedPresets(presets)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    page = .overview
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .regular))
                        Text(CLIProviderOption.displayName(for: providerID))
                            .interfaceFont(size: 12, weight: .regular)
                    }
                    .foregroundStyle(backHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(backHovering ? Color.primary.opacity(0.08) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { backHovering = $0 }

                Spacer()

                Button {
                    Task {
                        if let host = dispatch.currentHostProfile {
                            _ = await dispatch.probeHost(host)
                        } else {
                            await dispatch.probeLocal()
                        }
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(probeHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(probeHovering ? Color.primary.opacity(0.08) : Color.clear)
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { probeHovering = $0 }
                .help("刷新目标主机 CLI 状态")
            }
            .padding(.horizontal, 8)
            .padding(.top, 9)
            .padding(.bottom, 2)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { index, groupItems in
                        if index > 0 {
                            Rectangle()
                                .fill(Color.primary.opacity(0.08))
                                .frame(height: 1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                        }
                        VStack(spacing: 1) {
                            ForEach(groupItems) { item in
                                CodexModelOptionRow(
                                    preset: item,
                                    selected: currentID == item.id
                                ) {
                                    if let ctx = taskContext {
                                        dispatch.setThreadModelID(item.id, for: ctx.task, threadIdentity: ctx.threadIdentity)
                                    } else {
                                        dispatch.setSelectedModelID(item.id, for: providerID)
                                    }
                                    page = .overview
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            }
            .frame(maxHeight: 300)
        }
    }

    private func groupedPresets(_ presets: [CLIModelPreset]) -> [[CLIModelPreset]] {
        var buckets: [Int: [CLIModelPreset]] = [:]
        var order: [Int] = []
        for item in presets {
            if buckets[item.group] == nil {
                order.append(item.group)
            }
            buckets[item.group, default: []].append(item)
        }
        return order.compactMap { buckets[$0] }
    }
}

private struct CodexCLIProviderSegment: View {
    let option: CLIProviderOption
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(option.available ? DS.Palette.success : DS.Palette.textTertiary.opacity(0.45))
                    .frame(width: 5, height: 5)
                Text(option.label)
                    .interfaceFont(size: 11.5, weight: .regular)
                    .foregroundStyle(
                        selected
                            ? DS.Palette.textPrimary
                            : (hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    )
            }
            .frame(maxWidth: .infinity)
            .frame(height: 25)
            .background(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(
                        selected
                            ? Color.primary.opacity(0.11)
                            : (hovering ? Color.primary.opacity(0.06) : Color.clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .strokeBorder(selected ? Color.primary.opacity(0.09) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(option.available ? option.label : "\(option.label)（当前主机未检测到）")
    }
}

private struct CodexModelOptionRow: View {
    let preset: CLIModelPreset
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    private var effortHint: String {
        guard let first = preset.supportedEfforts.first,
              let last = preset.supportedEfforts.last else {
            return "编排"
        }
        if first == last { return first.displayName }
        return "\(first.displayName)–\(last.displayName)"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(preset.label)
                    .interfaceFont(size: 12.5, weight: .regular)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(DS.Palette.accent)
                } else if hovering {
                    Text(effortHint)
                        .interfaceFont(size: 10.5, weight: .regular)
                        .foregroundStyle(DS.Palette.textTertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 29)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        hovering
                            ? Color.primary.opacity(0.08)
                            : (selected ? Color.primary.opacity(0.05) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
    }
}

/// Codex Desktop-style thick translucent capsule slider with subtle internal step dots
/// and a crisp white circular thumb — zero duplicated label clutter underneath.
private struct CodexEffortCapsuleSlider: View {
    let levels: [ReasoningEffortLevel]
    @Binding var selection: ReasoningEffortLevel

    private var activeIndex: Int {
        levels.firstIndex(of: selection) ?? max(0, levels.count - 1)
    }

    var body: some View {
        GeometryReader { geo in
            let trackHeight: CGFloat = 24
            let thumbSize: CGFloat = 20
            let inset: CGFloat = trackHeight / 2
            let usableWidth = max(1, geo.size.width - inset * 2)
            let stepCount = CGFloat(max(1, levels.count - 1))
            let activeX = inset + usableWidth * (CGFloat(activeIndex) / stepCount)

            ZStack(alignment: .leading) {
                // Translucent glass capsule track
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: geo.size.width, height: trackHeight)
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                    )

                // Filled accent progress segment
                Capsule()
                    .fill(DS.Palette.accent)
                    .frame(width: min(geo.size.width, max(trackHeight, activeX + thumbSize / 2)), height: trackHeight)

                // Internal step dots
                ForEach(Array(levels.enumerated()), id: \.element.id) { idx, _ in
                    if idx != activeIndex {
                        let dotX = inset + usableWidth * (CGFloat(idx) / stepCount)
                        let passed = idx < activeIndex
                        Circle()
                            .fill(passed ? Color.black.opacity(0.24) : Color.primary.opacity(0.28))
                            .frame(width: 4, height: 4)
                            .position(x: dotX, y: trackHeight / 2)
                    }
                }

                // Crisp circular thumb
                Circle()
                    .fill(Color.white)
                    .frame(width: thumbSize, height: thumbSize)
                    .shadow(color: .black.opacity(0.22), radius: 3, y: 1)
                    .position(x: activeX, y: trackHeight / 2)
            }
            .frame(width: geo.size.width, height: trackHeight)
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !levels.isEmpty else { return }
                        let clamped = min(max(0, value.location.x - inset), usableWidth)
                        let rawIdx = Int(round((clamped / usableWidth) * stepCount))
                        let bounded = min(max(0, rawIdx), levels.count - 1)
                        let next = levels[bounded]
                        if selection != next {
                            selection = next
                        }
                    }
            )
        }
        .frame(height: 24)
    }
}

// MARK: - Composer Attachments (macOS Native NSOpenPanel + Removable Preview Chips)

struct ComposerAttachButton: View {
    var compact: Bool = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        let size: CGFloat = compact ? 26 : 28
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: compact ? 12.5 : 13, weight: .regular))
                .foregroundStyle(hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(hovering ? 0.085 : 0.035))
                )
                .overlay(
                    Circle()
                        .strokeBorder(Color.primary.opacity(hovering ? 0.14 : 0.07), lineWidth: 1)
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help("添加文件或图片附件")
        .accessibilityLabel("添加附件")
    }
}

private struct ComposerAttachmentStrip: View {
    @Binding var attachments: [ComposerAttachment]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attachments) { item in
                    ComposerAttachmentChip(item: item) {
                        attachments.removeAll { $0.id == item.id }
                    }
                }
            }
            .padding(.vertical, 1)
        }
    }
}

struct WebPreviewPinStrip: View {
    @ObservedObject var webPreview: WebPreviewStore
    var tabID: UUID? = nil
    @State private var clearHovering = false

    private static let badgeBlue = Color(red: 0.15, green: 0.39, blue: 0.92)

    var body: some View {
        let resolvedTabID = tabID ?? webPreview.activeTabID
        let pins = webPreview.pins(for: resolvedTabID)
        let attachConsole = webPreview.shouldAttachConsoleErrors(for: resolvedTabID)
        let consoleCount = webPreview.consoleErrors(for: resolvedTabID).count

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(pins) { pin in
                    WebPreviewPinChip(pin: pin, badgeColor: Self.badgeBlue) {
                        withAnimation(.snappy(duration: 0.10)) {
                            webPreview.removePin(id: pin.id, in: resolvedTabID)
                        }
                    }
                }

                if attachConsole {
                    WebPreviewConsoleChip(count: consoleCount) {
                        withAnimation(.snappy(duration: 0.10)) {
                            webPreview.attachConsoleErrors = false
                        }
                    }
                }

                if !pins.isEmpty {
                    Button {
                        withAnimation(.snappy(duration: 0.10)) {
                            webPreview.clearPins(for: resolvedTabID)
                        }
                    } label: {
                        Text("清空")
                            .interfaceFont(size: 11, weight: .regular)
                            .foregroundStyle(clearHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                            .padding(.horizontal, 7)
                            .frame(height: 24)
                            .background(
                                Capsule()
                                    .fill(clearHovering ? Color.primary.opacity(0.07) : Color.clear)
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .onHover { clearHovering = $0 }
                    .help("清空当前页面全部指向标点")
                }
            }
            .padding(.vertical, 1)
        }
    }
}

private struct WebPreviewPinChip: View {
    let pin: PinnedDOMElement
    let badgeColor: Color
    let onRemove: () -> Void

    @State private var hovering = false
    @State private var removeHovering = false

    var body: some View {
        HStack(spacing: 5.5) {
            Text(pin.badgeLabel)
                .font(DS.Font.mono(10, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Color.white)
                .padding(.horizontal, 5)
                .frame(minWidth: 20, minHeight: 17)
                .background(Capsule().fill(badgeColor))

            Text(pin.tagBadgeText)
                .font(DS.Font.mono(10.5))
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(1)

            let summary = pin.chipSummaryText
            if !summary.isEmpty {
                Text(summary)
                    .interfaceFont(size: 11.5, weight: pin.comment.isEmpty ? .regular : .medium)
                    .foregroundStyle(pin.comment.isEmpty ? DS.Palette.textSecondary : DS.Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 168, alignment: .leading)
            }

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(removeHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                    .frame(width: 15, height: 15)
                    .background(
                        Circle()
                            .fill(removeHovering ? Color.primary.opacity(0.10) : Color.clear)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { removeHovering = $0 }
            .help("移除 \(pin.badgeLabel)")
        }
        .padding(.leading, 5)
        .padding(.trailing, 5.5)
        .frame(height: 25)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(badgeColor.opacity(hovering ? 0.11 : 0.065))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(badgeColor.opacity(hovering ? 0.34 : 0.22), lineWidth: 1)
        )
        .onHover { hovering = $0 }
        .help(chipTooltip)
    }

    private var chipTooltip: String {
        var lines = ["\(pin.badgeLabel) \(pin.descriptorTag)"]
        if !pin.comment.isEmpty {
            lines.append("批注：\(pin.comment)")
        }
        if let src = pin.sourceLocation, !src.isEmpty {
            lines.append("源码：\(src)")
        }
        lines.append("Selector：\(pin.selector)")
        return lines.joined(separator: "\n")
    }
}

private struct WebPreviewConsoleChip: View {
    let count: Int
    let onRemove: () -> Void

    @State private var hovering = false
    @State private var removeHovering = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(DS.Palette.error)

            Text("Console · \(count)")
                .font(DS.Font.mono(10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textPrimary)

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(removeHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                    .frame(width: 15, height: 15)
                    .background(
                        Circle()
                            .fill(removeHovering ? Color.primary.opacity(0.10) : Color.clear)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { removeHovering = $0 }
            .help("取消附带 Console 报错")
        }
        .padding(.leading, 7)
        .padding(.trailing, 5.5)
        .frame(height: 25)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(DS.Palette.error.opacity(hovering ? 0.13 : 0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(DS.Palette.error.opacity(hovering ? 0.36 : 0.24), lineWidth: 1)
        )
        .onHover { hovering = $0 }
        .help("提交时附带当前页面捕获的 \(count) 条 Console 报错")
    }
}

private struct ComposerAttachmentChip: View {
    let item: ComposerAttachment
    let onRemove: () -> Void

    @State private var hovering = false
    @State private var removeHovering = false

    var body: some View {
        HStack(spacing: 6) {
            if item.isImage, let nsImage = NSImage(contentsOf: item.url) {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 18, height: 18)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                Image(systemName: item.symbolName)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(DS.Palette.accent)
            }

            Text(item.name)
                .interfaceFont(size: 11.5, weight: .regular)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 156)

            if let sizeLabel = item.sizeText {
                Text(sizeLabel)
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(removeHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                    .frame(width: 15, height: 15)
                    .background(
                        Circle()
                            .fill(removeHovering ? Color.primary.opacity(0.10) : Color.clear)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { removeHovering = $0 }
            .help("移除附件")
        }
        .padding(.leading, item.isImage ? 5 : 8)
        .padding(.trailing, 6)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(hovering ? 0.075 : 0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(hovering ? 0.14 : 0.08), lineWidth: 1)
        )
        .onHover { hovering = $0 }
        .help(item.url.path)
    }
}

// MARK: - Composer Bar All-Plans Usage Popover

private struct ComposerUsagePopoverView: View {
    @ObservedObject var supervisor: SupervisorStore
    @State private var refreshHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("套餐用量")
                    .interfaceFont(size: 12.5, weight: .medium)
                    .foregroundStyle(DS.Palette.textPrimary)
                Spacer(minLength: 0)
                Button {
                    Task { await supervisor.refreshUsage(forceAgy: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(refreshHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                        .frame(width: 22, height: 22)
                        .background(
                            Circle()
                                .fill(refreshHovering ? Color.primary.opacity(0.08) : Color.clear)
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(supervisor.isRefreshing)
                .onHover { refreshHovering = $0 }
                .help("刷新全部套餐余量")
            }

            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 12) {
                ForEach(supervisor.allUsageSummaries) { summary in
                    planRow(summary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 288)
    }

    private func planRow(_ summary: SupervisorStore.PlanUsageSummary) -> some View {
        let pct = summary.remainingPercent ?? 0
        let tint: Color = {
            if !summary.configured || summary.remainingPercent == nil {
                return DS.Palette.textTertiary.opacity(0.35)
            }
            if pct <= 15 { return DS.Palette.error }
            if pct <= 35 { return DS.Palette.stale }
            return DS.Palette.success
        }()
        let isFeatured = supervisor.resolvedFeaturedUsagePlan == summary.plan

        return Button {
            supervisor.featuredUsagePlan = summary.plan
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(summary.plan.displayName)
                        .interfaceFont(size: 12, weight: .medium)
                        .foregroundStyle(DS.Palette.textPrimary)
                    if isFeatured {
                        Text("横条显示")
                            .interfaceFont(size: 9.5, weight: .medium)
                            .foregroundStyle(DS.Palette.textTertiary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule()
                                    .fill(Color.primary.opacity(0.06))
                            )
                    }
                    Spacer(minLength: 4)
                    Text(summary.valueLabel)
                        .font(DS.Font.mono(11))
                        .monospacedDigit()
                        .foregroundStyle(summary.configured ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                }

                UsageProgressTrack(remainingPercent: summary.remainingPercent ?? 0, tint: tint)
                    .frame(height: 4.5)

                if let detail = summary.detailLine {
                    Text(detail)
                        .font(DS.Font.mono(10))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help("点击将 \(summary.plan.displayName) 固定到 + Loop 顶部横条")
    }
}

// MARK: - Cruise Proposal Floating Orbs (Giza-inspired) & 3-Field Disclosure

/// Lightweight 2D soft-balloon physics engine for up to 3 proposal orbs:
/// driven directly by `TimelineView(.animation)` (CVDisplayLink / vsync aligned,
/// 60Hz/120Hz ProMotion) without `@Published` or `Task.sleep` jitter.
@MainActor
private final class FloatingOrbSimulation {
    struct Body: Identifiable {
        let id: String
        var position: CGPoint
        var velocity: CGVector
        let radius: CGFloat
        let variant: GizaOrbBackground.PaletteVariant
        let phaseX: Double
        let phaseY: Double
        let freqX: Double
        let freqY: Double
    }

    private var bodies: [Body] = []
    private var syncedIDs: [String] = []
    private var boundsSize: CGSize = CGSize(width: 560, height: 204)
    private var lastTick: TimeInterval? = nil
    private var elapsed: Double = 0

    private static let diameters: [CGFloat] = [126, 118, 122]

    func advance(
        to now: TimeInterval,
        ids: [String],
        bounds: CGSize,
        pinnedIDs: Set<String>
    ) -> [Body] {
        let capped = Array(ids.prefix(3))
        let clampedSize = CGSize(width: max(280, bounds.width), height: max(168, bounds.height))

        if capped != syncedIDs || (bodies.isEmpty && !capped.isEmpty) {
            sync(ids: capped, in: clampedSize)
        } else if abs(clampedSize.width - boundsSize.width) > 1 || abs(clampedSize.height - boundsSize.height) > 1 {
            boundsSize = clampedSize
            for idx in bodies.indices {
                bodies[idx].position = clampedPosition(bodies[idx].position, radius: bodies[idx].radius, in: clampedSize)
            }
        }

        guard !bodies.isEmpty else {
            lastTick = now
            return []
        }

        guard let last = lastTick else {
            lastTick = now
            return bodies
        }

        let rawDt = now - last
        // Avoid double-stepping if SwiftUI evaluates the body twice within the same frame.
        guard rawDt > 0.0005 else {
            return bodies
        }
        let dt = min(rawDt, 1.0 / 30.0)
        lastTick = now
        elapsed += dt

        step(dt: dt, pinnedIDs: pinnedIDs)
        return bodies
    }

    private func sync(ids: [String], in clampedSize: CGSize) {
        boundsSize = clampedSize
        syncedIDs = ids

        var existingByID: [String: Body] = [:]
        for body in bodies {
            existingByID[body.id] = body
        }

        var usedVariants = Set<GizaOrbBackground.PaletteVariant>()
        var nextBodies: [Body] = []

        for (index, id) in ids.enumerated() {
            if var existing = existingByID[id] {
                existing.position = clampedPosition(existing.position, radius: existing.radius, in: clampedSize)
                usedVariants.insert(existing.variant)
                nextBodies.append(existing)
            } else {
                let diameter = Self.diameters[index % Self.diameters.count]
                let radius = diameter * 0.5
                let variant = GizaOrbBackground.PaletteVariant.allCases.first { !usedVariants.contains($0) }
                    ?? GizaOrbBackground.PaletteVariant(rawValue: index % GizaOrbBackground.PaletteVariant.allCases.count)
                    ?? .amberHorizon
                usedVariants.insert(variant)

                let pos = initialPosition(index: index, count: ids.count, radius: radius, in: clampedSize)
                let vel = initialVelocity(index: index)
                let body = Body(
                    id: id,
                    position: pos,
                    velocity: vel,
                    radius: radius,
                    variant: variant,
                    phaseX: Double(index) * 2.17 + 0.4,
                    phaseY: Double(index) * 1.63 + 1.1,
                    freqX: 0.42 + Double(index) * 0.11,
                    freqY: 0.36 + Double(index) * 0.13
                )
                nextBodies.append(body)
            }
        }

        bodies = nextBodies
    }

    private func step(dt: Double, pinnedIDs: Set<String>) {
        var updated = bodies
        let center = CGPoint(x: boundsSize.width * 0.5, y: boundsSize.height * 0.5)
        let margin: CGFloat = 10

        // 1. Gentle buoyancy wandering + soft central cohesion
        for i in updated.indices {
            if pinnedIDs.contains(updated[i].id) {
                let damp = CGFloat(pow(0.02, dt))
                updated[i].velocity.dx *= damp
                updated[i].velocity.dy *= damp
                continue
            }

            let b = updated[i]
            let driftX = CGFloat(sin(elapsed * b.freqX + b.phaseX)) * 12.0
            let driftY = CGFloat(cos(elapsed * b.freqY + b.phaseY)) * 10.5

            // Weak pull toward center so balloons periodically drift close, bump, and scatter
            let pullX = (center.x - b.position.x) * 0.095
            let pullY = (center.y - b.position.y) * 0.16

            updated[i].velocity.dx += (driftX + pullX) * CGFloat(dt)
            updated[i].velocity.dy += (driftY + pullY) * CGFloat(dt)

            let airDamp = CGFloat(pow(0.88, dt))
            updated[i].velocity.dx *= airDamp
            updated[i].velocity.dy *= airDamp

            let speed = hypot(updated[i].velocity.dx, updated[i].velocity.dy)
            let maxSpeed: CGFloat = 32.0
            let minSpeed: CGFloat = 8.5
            if speed > maxSpeed {
                let scale = maxSpeed / speed
                updated[i].velocity.dx *= scale
                updated[i].velocity.dy *= scale
            } else if speed < minSpeed && speed > 0.001 {
                let scale = (speed + (minSpeed - speed) * CGFloat(dt * 1.6)) / speed
                updated[i].velocity.dx *= scale
                updated[i].velocity.dy *= scale
            }

            updated[i].position.x += updated[i].velocity.dx * CGFloat(dt)
            updated[i].position.y += updated[i].velocity.dy * CGFloat(dt)
        }

        // 2. Soft elastic balloon-to-balloon collision & rebound
        if updated.count >= 2 {
            for i in 0..<(updated.count - 1) {
                for j in (i + 1)..<updated.count {
                    let dx = updated[j].position.x - updated[i].position.x
                    let dy = updated[j].position.y - updated[i].position.y
                    let dist = hypot(dx, dy)
                    let minDist = updated[i].radius + updated[j].radius + 4.0
                    guard dist < minDist else { continue }

                    let nx: CGFloat = dist > 0.001 ? dx / dist : 1.0
                    let ny: CGFloat = dist > 0.001 ? dy / dist : 0.0
                    let overlap = minDist - dist

                    let iPinned = pinnedIDs.contains(updated[i].id)
                    let jPinned = pinnedIDs.contains(updated[j].id)

                    if iPinned && !jPinned {
                        updated[j].position.x += nx * overlap
                        updated[j].position.y += ny * overlap
                    } else if jPinned && !iPinned {
                        updated[i].position.x -= nx * overlap
                        updated[i].position.y -= ny * overlap
                    } else if !iPinned && !jPinned {
                        updated[i].position.x -= nx * overlap * 0.5
                        updated[i].position.y -= ny * overlap * 0.5
                        updated[j].position.x += nx * overlap * 0.5
                        updated[j].position.y += ny * overlap * 0.5
                    }

                    let rvx = updated[j].velocity.dx - updated[i].velocity.dx
                    let rvy = updated[j].velocity.dy - updated[i].velocity.dy
                    let velAlongNormal = rvx * nx + rvy * ny
                    if velAlongNormal < 0 {
                        let restitution: CGFloat = 0.88
                        let impulse = -(1.0 + restitution) * velAlongNormal
                        let minBounce: CGFloat = 12.0
                        let effectiveImpulse = max(impulse, minBounce)

                        let tx = -ny
                        let ty = nx
                        let tangentNudge: CGFloat = 4.0 * (i % 2 == 0 ? 1.0 : -1.0)

                        if iPinned && !jPinned {
                            updated[j].velocity.dx += nx * effectiveImpulse + tx * tangentNudge
                            updated[j].velocity.dy += ny * effectiveImpulse + ty * tangentNudge
                        } else if jPinned && !iPinned {
                            updated[i].velocity.dx -= nx * effectiveImpulse - tx * tangentNudge
                            updated[i].velocity.dy -= ny * effectiveImpulse - ty * tangentNudge
                        } else if !iPinned && !jPinned {
                            updated[i].velocity.dx -= nx * effectiveImpulse * 0.5 + tx * tangentNudge * 0.5
                            updated[i].velocity.dy -= ny * effectiveImpulse * 0.5 + ty * tangentNudge * 0.5
                            updated[j].velocity.dx += nx * effectiveImpulse * 0.5 + tx * tangentNudge * 0.5
                            updated[j].velocity.dy += ny * effectiveImpulse * 0.5 + ty * tangentNudge * 0.5
                        }
                    }
                }
            }
        }

        // 3. Soft boundary bounce inside the floating field
        for i in updated.indices {
            let r = updated[i].radius + margin
            let minX = r
            let maxX = max(minX, boundsSize.width - r)
            let minY = r
            let maxY = max(minY, boundsSize.height - r)

            if updated[i].position.x < minX {
                updated[i].position.x = minX
                updated[i].velocity.dx = abs(updated[i].velocity.dx) * 0.85 + 2.5
            } else if updated[i].position.x > maxX {
                updated[i].position.x = maxX
                updated[i].velocity.dx = -abs(updated[i].velocity.dx) * 0.85 - 2.5
            }

            if updated[i].position.y < minY {
                updated[i].position.y = minY
                updated[i].velocity.dy = abs(updated[i].velocity.dy) * 0.85 + 2.0
            } else if updated[i].position.y > maxY {
                updated[i].position.y = maxY
                updated[i].velocity.dy = -abs(updated[i].velocity.dy) * 0.85 - 2.0
            }
        }

        bodies = updated
    }

    private func initialPosition(index: Int, count: Int, radius: CGFloat, in size: CGSize) -> CGPoint {
        let cx = size.width * 0.5
        let cy = size.height * 0.5
        let raw: CGPoint
        switch count {
        case 1:
            raw = CGPoint(x: cx, y: cy)
        case 2:
            raw = index == 0
                ? CGPoint(x: cx - 88, y: cy - 14)
                : CGPoint(x: cx + 88, y: cy + 16)
        default:
            switch index {
            case 0: raw = CGPoint(x: cx - 134, y: cy - 18)
            case 1: raw = CGPoint(x: cx + 6, y: cy + 20)
            default: raw = CGPoint(x: cx + 142, y: cy - 12)
            }
        }
        return clampedPosition(raw, radius: radius, in: size)
    }

    private func initialVelocity(index: Int) -> CGVector {
        switch index % 3 {
        case 0: return CGVector(dx: 15, dy: 9)
        case 1: return CGVector(dx: -14, dy: -10)
        default: return CGVector(dx: -15, dy: 9)
        }
    }

    private func clampedPosition(_ pos: CGPoint, radius: CGFloat, in size: CGSize) -> CGPoint {
        let pad = radius + 10
        let x = min(max(pos.x, pad), max(pad, size.width - pad))
        let y = min(max(pos.y, pad), max(pad, size.height - pad))
        return CGPoint(x: x, y: y)
    }
}

private struct CruiseProposalOrbStrip: View {
    let proposals: [CruiseProposal]
    let learningProposalID: String?
    let onAdopt: (CruiseProposal) -> Void
    let onLearnSkill: (CruiseProposal) -> Void
    let onDismiss: (CruiseProposal) -> Void

    @State private var sim = FloatingOrbSimulation()
    @State private var expandedProposalID: String? = nil
    @State private var hoveredProposalID: String? = nil

    private var visibleProposals: [CruiseProposal] {
        Array(proposals.prefix(3))
    }

    private var expandedProposal: CruiseProposal? {
        guard let id = expandedProposalID else { return nil }
        return visibleProposals.first(where: { $0.id == id })
    }

    private var pinnedIDs: Set<String> {
        var set = Set<String>()
        if let hoveredProposalID { set.insert(hoveredProposalID) }
        if let expandedProposalID { set.insert(expandedProposalID) }
        return set
    }

    var body: some View {
        let visible = visibleProposals
        let visibleIDs = visible.map(\.id)
        let byID = Dictionary(uniqueKeysWithValues: visible.map { ($0.id, $0) })

        return VStack(spacing: 12) {
            GeometryReader { geo in
                SwiftUI.TimelineView(.animation) { timeline in
                    let bodies = sim.advance(
                        to: timeline.date.timeIntervalSinceReferenceDate,
                        ids: visibleIDs,
                        bounds: geo.size,
                        pinnedIDs: pinnedIDs
                    )
                    ZStack(alignment: .topLeading) {
                        ForEach(bodies) { bodyState in
                            if let proposal = byID[bodyState.id] {
                                let isExpanded = expandedProposalID == proposal.id
                                let isHovered = hoveredProposalID == proposal.id
                                CruiseProposalOrb(
                                    proposal: proposal,
                                    isExpanded: isExpanded,
                                    variant: bodyState.variant,
                                    size: bodyState.radius * 2.0,
                                    onHoverChanged: { inside in
                                        if inside {
                                            hoveredProposalID = proposal.id
                                        } else if hoveredProposalID == proposal.id {
                                            hoveredProposalID = nil
                                        }
                                    }
                                ) {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                        expandedProposalID = isExpanded ? nil : proposal.id
                                    }
                                }
                                .offset(
                                    x: bodyState.position.x - bodyState.radius,
                                    y: bodyState.position.y - bodyState.radius
                                )
                                .zIndex(isExpanded ? 3 : (isHovered ? 2 : 1))
                            }
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                }
            }
            .frame(height: 204)

            if let proposal = expandedProposal {
                CruiseProposalDetailCard(
                    proposal: proposal,
                    isLearning: learningProposalID == proposal.id,
                    onAdopt: {
                        withAnimation(.easeOut(duration: 0.16)) {
                            expandedProposalID = nil
                        }
                        onAdopt(proposal)
                    },
                    onLearnSkill: {
                        onLearnSkill(proposal)
                    },
                    onDismiss: {
                        withAnimation(.easeOut(duration: 0.16)) {
                            expandedProposalID = nil
                        }
                        onDismiss(proposal)
                    },
                    onClose: {
                        withAnimation(.easeOut(duration: 0.16)) {
                            expandedProposalID = nil
                        }
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }
        }
        .onChange(of: visibleIDs) { _, ids in
            if let current = expandedProposalID, !ids.contains(current) {
                expandedProposalID = nil
            }
            if let hovered = hoveredProposalID, !ids.contains(hovered) {
                hoveredProposalID = nil
            }
        }
    }
}

/// Translucent frosted-glass eclipse-over-horizon circular orb surface with 3 harmonious palettes,
/// adapting naturally to both Light Mode and Dark Mode and rasterized via Metal for 120fps motion.
struct GizaOrbBackground: View {
    enum PaletteVariant: Int, CaseIterable {
        case amberHorizon = 0
        case auroraTeal = 1
        case duskRose = 2
    }

    @Environment(\.colorScheme) private var colorScheme

    var variant: PaletteVariant = .amberHorizon
    var isSelected: Bool = false
    var isHovering: Bool = false

    init(variant: PaletteVariant = .amberHorizon, isSelected: Bool = false, isHovering: Bool = false) {
        self.variant = variant
        self.isSelected = isSelected
        self.isHovering = isHovering
    }

    init(warmVariant: Bool, isSelected: Bool = false, isHovering: Bool = false) {
        self.variant = warmVariant ? .amberHorizon : .auroraTeal
        self.isSelected = isSelected
        self.isHovering = isHovering
    }

    private var isLight: Bool {
        colorScheme == .light
    }

    private var baseColors: [Color] {
        if isLight {
            switch variant {
            case .amberHorizon:
                return [
                    Color(red: 0.34, green: 0.44, blue: 0.64, opacity: 0.34),
                    Color(red: 0.48, green: 0.58, blue: 0.76, opacity: 0.38),
                    Color(red: 0.74, green: 0.68, blue: 0.68, opacity: 0.34),
                    Color(red: 0.88, green: 0.78, blue: 0.70, opacity: 0.28),
                ]
            case .auroraTeal:
                return [
                    Color(red: 0.24, green: 0.48, blue: 0.60, opacity: 0.32),
                    Color(red: 0.34, green: 0.62, blue: 0.70, opacity: 0.36),
                    Color(red: 0.54, green: 0.76, blue: 0.78, opacity: 0.32),
                    Color(red: 0.74, green: 0.88, blue: 0.86, opacity: 0.26),
                ]
            case .duskRose:
                return [
                    Color(red: 0.44, green: 0.36, blue: 0.64, opacity: 0.32),
                    Color(red: 0.60, green: 0.46, blue: 0.70, opacity: 0.36),
                    Color(red: 0.78, green: 0.60, blue: 0.72, opacity: 0.32),
                    Color(red: 0.90, green: 0.74, blue: 0.78, opacity: 0.26),
                ]
            }
        } else {
            switch variant {
            case .amberHorizon:
                return [
                    Color(red: 0.08, green: 0.11, blue: 0.19, opacity: 0.64),
                    Color(red: 0.20, green: 0.27, blue: 0.40, opacity: 0.68),
                    Color(red: 0.36, green: 0.43, blue: 0.54, opacity: 0.66),
                    Color(red: 0.46, green: 0.50, blue: 0.56, opacity: 0.62),
                ]
            case .auroraTeal:
                return [
                    Color(red: 0.05, green: 0.13, blue: 0.18, opacity: 0.64),
                    Color(red: 0.10, green: 0.26, blue: 0.34, opacity: 0.68),
                    Color(red: 0.21, green: 0.42, blue: 0.48, opacity: 0.66),
                    Color(red: 0.36, green: 0.54, blue: 0.56, opacity: 0.62),
                ]
            case .duskRose:
                return [
                    Color(red: 0.13, green: 0.09, blue: 0.20, opacity: 0.64),
                    Color(red: 0.27, green: 0.18, blue: 0.36, opacity: 0.68),
                    Color(red: 0.45, green: 0.31, blue: 0.46, opacity: 0.66),
                    Color(red: 0.57, green: 0.42, blue: 0.50, opacity: 0.62),
                ]
            }
        }
    }

    private var horizonColors: [Color] {
        if isLight {
            switch variant {
            case .amberHorizon:
                return [
                    Color(red: 0.98, green: 0.66, blue: 0.38, opacity: 0.72),
                    Color(red: 0.88, green: 0.46, blue: 0.26, opacity: 0.50),
                    Color(red: 0.62, green: 0.34, blue: 0.28, opacity: 0.24),
                    Color.clear,
                ]
            case .auroraTeal:
                return [
                    Color(red: 0.34, green: 0.84, blue: 0.80, opacity: 0.68),
                    Color(red: 0.18, green: 0.64, blue: 0.70, opacity: 0.48),
                    Color(red: 0.14, green: 0.42, blue: 0.54, opacity: 0.22),
                    Color.clear,
                ]
            case .duskRose:
                return [
                    Color(red: 0.96, green: 0.56, blue: 0.66, opacity: 0.68),
                    Color(red: 0.78, green: 0.38, blue: 0.54, opacity: 0.48),
                    Color(red: 0.52, green: 0.26, blue: 0.44, opacity: 0.22),
                    Color.clear,
                ]
            }
        } else {
            switch variant {
            case .amberHorizon:
                return [
                    Color(red: 0.94, green: 0.67, blue: 0.42, opacity: 0.86),
                    Color(red: 0.80, green: 0.42, blue: 0.22, opacity: 0.76),
                    Color(red: 0.42, green: 0.20, blue: 0.16, opacity: 0.44),
                    Color.clear,
                ]
            case .auroraTeal:
                return [
                    Color(red: 0.52, green: 0.88, blue: 0.84, opacity: 0.84),
                    Color(red: 0.22, green: 0.64, blue: 0.68, opacity: 0.74),
                    Color(red: 0.10, green: 0.30, blue: 0.42, opacity: 0.42),
                    Color.clear,
                ]
            case .duskRose:
                return [
                    Color(red: 0.95, green: 0.62, blue: 0.68, opacity: 0.84),
                    Color(red: 0.76, green: 0.38, blue: 0.52, opacity: 0.74),
                    Color(red: 0.38, green: 0.18, blue: 0.34, opacity: 0.42),
                    Color.clear,
                ]
            }
        }
    }

    private var eclipseVoidColor: Color {
        if isLight {
            switch variant {
            case .amberHorizon: return Color(red: 0.18, green: 0.18, blue: 0.28, opacity: 0.32)
            case .auroraTeal: return Color(red: 0.10, green: 0.24, blue: 0.32, opacity: 0.30)
            case .duskRose: return Color(red: 0.24, green: 0.14, blue: 0.30, opacity: 0.30)
            }
        } else {
            return Color(red: 0.04, green: 0.04, blue: 0.07, opacity: 0.78)
        }
    }

    private var rimAccentColor: Color {
        switch variant {
        case .amberHorizon: return Color(red: 0.95, green: 0.68, blue: 0.44)
        case .auroraTeal: return Color(red: 0.44, green: 0.86, blue: 0.84)
        case .duskRose: return Color(red: 0.92, green: 0.60, blue: 0.70)
        }
    }

    var body: some View {
        ZStack {
            // Native macOS frosted translucency behind the atmospheric tints
            Circle()
                .fill(.ultraThinMaterial)

            // Rasterized Metal texture for gradients + eclipse blur + glass specular sheen
            Canvas { context, size in
                let rect = CGRect(origin: .zero, size: size)
                let circle = Path(ellipseIn: rect)
                context.clip(to: circle)

                // 1. Translucent atmospheric sky dome
                context.fill(
                    circle,
                    with: .linearGradient(
                        Gradient(colors: baseColors),
                        startPoint: CGPoint(x: size.width * 0.42, y: 0),
                        endPoint: CGPoint(x: size.width * 0.58, y: size.height * 0.74)
                    )
                )

                // 2. Luminous horizon band in the lower third
                let horizonCenter = CGPoint(x: size.width * 0.5, y: size.height * 0.79)
                let horizonRadius = size.width * 0.54
                context.fill(
                    circle,
                    with: .radialGradient(
                        Gradient(colors: horizonColors),
                        center: horizonCenter,
                        startRadius: size.width * 0.09,
                        endRadius: horizonRadius
                    )
                )

                // 3. Soft translucent eclipse nested inside the horizon arc
                let voidRect = CGRect(
                    x: size.width * 0.21,
                    y: size.height * 0.65,
                    width: size.width * 0.58,
                    height: size.height * 0.26
                )
                var blurred = context
                blurred.addFilter(.blur(radius: size.width * 0.055))
                blurred.fill(
                    Path(ellipseIn: voidRect),
                    with: .color(eclipseVoidColor)
                )

                // 4. Translucent glass specular highlight at top-left
                context.fill(
                    circle,
                    with: .radialGradient(
                        Gradient(colors: [
                            Color.white.opacity(isLight ? 0.62 : 0.24),
                            Color.white.opacity(isLight ? 0.18 : 0.06),
                            Color.clear,
                        ]),
                        center: CGPoint(x: size.width * 0.30, y: size.height * 0.20),
                        startRadius: size.width * 0.02,
                        endRadius: size.width * 0.46
                    )
                )

                // 5. Gentle depth vignette (dark mode only for crisp white text contrast)
                if !isLight {
                    context.fill(
                        circle,
                        with: .radialGradient(
                            Gradient(colors: [
                                Color.black.opacity(0.04),
                                Color.black.opacity(0.22),
                            ]),
                            center: CGPoint(x: size.width * 0.5, y: size.height * 0.44),
                            startRadius: size.width * 0.14,
                            endRadius: size.width * 0.60
                        )
                    )
                }
            }
            .drawingGroup(opaque: false)
        }
        .overlay(
            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(isLight ? (isSelected ? 0.95 : 0.82) : (isSelected ? 0.65 : (isHovering ? 0.48 : 0.36))),
                            Color.white.opacity(isLight ? 0.34 : (isSelected ? 0.26 : 0.12)),
                            rimAccentColor.opacity(isLight ? (isSelected ? 0.58 : 0.36) : (isSelected ? 0.50 : 0.24)),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: isSelected ? 1.5 : 1.0
                )
        )
        .shadow(
            color: isLight
                ? rimAccentColor.opacity(isSelected ? 0.26 : (isHovering ? 0.20 : 0.14))
                : Color.black.opacity(isSelected ? 0.26 : (isHovering ? 0.20 : 0.14)),
            radius: isSelected ? 14 : (isHovering ? 11 : 8),
            y: isSelected ? 6 : 4
        )
    }
}

private struct CruiseProposalOrb: View {
    @Environment(\.colorScheme) private var colorScheme

    let proposal: CruiseProposal
    let isExpanded: Bool
    let variant: GizaOrbBackground.PaletteVariant
    let size: CGFloat
    let onHoverChanged: (Bool) -> Void
    let onTap: () -> Void

    @State private var hovering = false

    private var isLight: Bool {
        colorScheme == .light
    }

    var body: some View {
        Button(action: onTap) {
            ZStack {
                GizaOrbBackground(
                    variant: variant,
                    isSelected: isExpanded,
                    isHovering: hovering
                )

                VStack(spacing: 5) {
                    Text(proposal.title)
                        .interfaceFont(size: 12, weight: .medium)
                        .foregroundStyle(
                            isLight
                                ? Color(red: 0.10, green: 0.12, blue: 0.19, opacity: 0.92)
                                : Color.white.opacity(0.95)
                        )
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .shadow(
                            color: isLight ? Color.white.opacity(0.65) : Color.black.opacity(0.35),
                            radius: 2,
                            y: isLight ? 0.5 : 1
                        )

                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(
                            isLight
                                ? Color(red: 0.12, green: 0.14, blue: 0.22, opacity: isExpanded || hovering ? 0.72 : 0.38)
                                : Color.white.opacity(isExpanded || hovering ? 0.78 : 0.36)
                        )
                }
                .padding(.horizontal, 15)
                .offset(y: -4)
            }
            .frame(width: size, height: size)
            .scaleEffect(isExpanded ? 1.04 : (hovering ? 1.02 : 1.0))
            .animation(.easeOut(duration: 0.16), value: hovering)
            .animation(.spring(response: 0.26, dampingFraction: 0.84), value: isExpanded)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { inside in
            hovering = inside
            onHoverChanged(inside)
        }
        .help("点击展开提案说明")
    }
}

/// Clean 3-element (标题 / 类型 / 影响) disclosure panel shown when a proposal orb is clicked.
private struct CruiseProposalDetailCard: View {
    let proposal: CruiseProposal
    let isLearning: Bool
    let onAdopt: () -> Void
    let onLearnSkill: () -> Void
    let onDismiss: () -> Void
    let onClose: () -> Void

    @State private var adoptHovered = false
    @State private var geminiHovered = false
    @State private var sentToGemini = false
    @State private var learnHovered = false
    @State private var dismissHovered = false
    @State private var closeHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                detailRow(label: "标题") {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(proposal.title)
                            .interfaceFont(size: 13, weight: .semibold)
                            .foregroundStyle(DS.Palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(closeHovered ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                                .frame(width: 20, height: 20)
                                .background(
                                    Circle()
                                        .fill(Color.primary.opacity(closeHovered ? 0.08 : 0))
                                )
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .onHover { closeHovered = $0 }
                    }
                }

                detailRow(label: "类型") {
                    Text(proposal.displayType)
                        .interfaceFont(size: 11, weight: .medium)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(0.06))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(DS.Palette.border.opacity(0.8), lineWidth: 0.8)
                        )
                }

                detailRow(label: "影响") {
                    Text(proposal.displayImpact)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Palette.textBody)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let url = proposal.validSourceURL {
                    detailRow(label: "来源") {
                        Button {
                            NSWorkspace.shared.open(url)
                        } label: {
                            HStack(spacing: 4) {
                                Text(proposal.displaySourceLabel)
                                    .interfaceFont(size: 11.5, weight: .medium)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .foregroundStyle(DS.Palette.accent)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .onHover { inside in
                            if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                        }
                        .help(url.absoluteString)
                    }
                }
            }

            HStack(spacing: 8) {
                Spacer()

                Button(action: onDismiss) {
                    Text("忽略")
                        .interfaceFont(size: 11.5, weight: .medium)
                        .foregroundStyle(dismissHovered ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                        .padding(.horizontal, 11)
                        .frame(height: 26)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(dismissHovered ? 0.07 : 0.03))
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { dismissHovered = $0 }

                Button(action: onLearnSkill) {
                    HStack(spacing: 4) {
                        if isLearning {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.75)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        Text(isLearning ? "学习中…" : "学成技能")
                            .interfaceFont(size: 11.5, weight: .medium)
                    }
                    .foregroundStyle(learnHovered ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .padding(.horizontal, 11)
                    .frame(height: 26)
                    .background(
                        Capsule()
                            .fill(Color.primary.opacity(learnHovered ? 0.08 : 0.04))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(DS.Palette.border.opacity(0.9), lineWidth: 0.8)
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(isLearning)
                .onHover { learnHovered = $0 }

                Button {
                    _ = GeminiReviewHandoff.sendToGemini(proposal)
                    withAnimation(.snappy(duration: 0.18)) {
                        sentToGemini = true
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                        withAnimation(.easeOut(duration: 0.15)) {
                            sentToGemini = false
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: sentToGemini ? "checkmark" : "arrow.up.forward.app")
                            .font(.system(size: 10, weight: .semibold))
                        Text(sentToGemini ? "已复制" : "Gemini 审查")
                            .interfaceFont(size: 11.5, weight: .medium)
                    }
                    .foregroundStyle(sentToGemini ? DS.Palette.success : (geminiHovered ? DS.Palette.textPrimary : DS.Palette.textSecondary))
                    .padding(.horizontal, 11)
                    .frame(height: 26)
                    .background(
                        Capsule()
                            .fill(sentToGemini ? DS.Palette.success.opacity(0.12) : Color.primary.opacity(geminiHovered ? 0.08 : 0.04))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(sentToGemini ? DS.Palette.success.opacity(0.32) : DS.Palette.border.opacity(0.9), lineWidth: 0.8)
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { geminiHovered = $0 }
                .help("复制提案上下文并切到 Gemini（⌘V 粘贴审查）")

                Button(action: onAdopt) {
                    Text("采纳")
                        .interfaceFont(size: 11.5, weight: .medium)
                        .foregroundStyle(DS.Palette.accent)
                        .padding(.horizontal, 13)
                        .frame(height: 26)
                        .background(
                            Capsule()
                                .fill(DS.Palette.accent.opacity(adoptHovered ? 0.18 : 0.11))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(DS.Palette.accent.opacity(0.28), lineWidth: 1)
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { adoptHovered = $0 }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(DS.Palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(DS.Palette.border, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.05), radius: 8, y: 2)
    }

    private func detailRow<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textTertiary)
                .frame(width: 32, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
