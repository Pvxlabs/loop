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

/// Loop macOS-inspired task detail view for high-frequency mobile monitoring & unblocking:
/// - Floating `<` + macOS `RUNTIME` master bar (short title, EXP badge, elapsed, expandable telemetry/Ops)
/// - Top-right frosted action controls (`terminal` + unified 24pt glass popover, zero native iOS Menu)
/// - Styled `loop-exp` experiment board, `loop-job` cards, and horizontally scrollable Markdown tables
/// - Unified Gemini iOS-style floating glass input bar that automatically hides while scrolling.
public struct RemoteTaskDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: RemoteHubStore
    let initialTask: ObservedTask

    @State private var task: ObservedTask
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

    private var shouldShowComposer: Bool {
        let eligible = task.remoteStatus == .waitingInput || task.remoteStatus.isLive
        guard eligible else { return false }
        if replyFocused { return true }
        return !isInputHiddenForScroll
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            linearCanvasBackground.ignoresSafeArea()

            // Main high-density reading & telemetry scroll canvas
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Clearance for floating top macOS RUNTIME bar
                    Spacer().frame(height: 52)

                    // Compact macOS-style short title + single-line metadata strip
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(task.taskRef)
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text("·")
                                .foregroundStyle(.tertiary)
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
                        }

                        Text(task.remoteDisplayTitle)
                            .font(.system(size: 20, weight: .bold))
                            .tracking(-0.2)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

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

                    // Inline Loop macOS `loop-exp` Experiment Board
                    if !experimentJobs.isEmpty {
                        RemoteExperimentCardView(experiments: experimentJobs)
                    }

                    // Inline `loop-job` cards when no experiment board is present
                    if experimentJobs.isEmpty && !opsJobs.isEmpty {
                        VStack(spacing: 10) {
                            ForEach(opsJobs) { job in
                                RemoteManagedJobCardView(job: job)
                            }
                        }
                    }

                    // Blocker alert banner (if present)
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
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(LoopPalette.warning.opacity(0.08))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(LoopPalette.warning.opacity(0.24), lineWidth: 0.75)
                        )
                    }

                    // Structured WAITING_INPUT decision options
                    if let pending = task.effectivePendingQuestion {
                        decisionSection(pending)
                    }

                    // Current live activity
                    if !task.currentActivity.label.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("ACTIVITY")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .tracking(0.4)
                            RemoteMarkdownView(markdown: task.currentActivity.label)
                        }
                    }

                    // Rich Markdown summary (supports styled scrollable tables)
                    if let summary = task.finalResult?.summary, !summary.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("OUTPUT")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .tracking(0.4)
                            RemoteMarkdownView(markdown: summary)
                        }
                    }

                    Spacer().frame(height: 88)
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
        .task {
            if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                task = fresh
            }
        }
        .onDisappear {
            scrollRestoreTask?.cancel()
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
            withAnimation(.snappy(duration: 0.22)) {
                isInputHiddenForScroll = true
            }
        }

        scrollRestoreTask?.cancel()
        scrollRestoreTask = Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.snappy(duration: 0.26)) {
                    isInputHiddenForScroll = false
                }
            }
        }
    }

    // MARK: - Unified Frosted-Glass Detail Overflow Popover

    private var detailActionPopover: some View {
        RemoteGlassPopoverContainer(maxWidth: 236) {
            RemotePopoverSectionHeader(title: "\(task.taskRef) · \(task.normalizedNodeID)")

            RemotePopoverRow(title: "Runtime Telemetry", icon: "gauge.with.dots.needle.67percent") {
                withAnimation(.snappy(duration: 0.22)) {
                    showActionPopover = false
                    showRuntimeDrawer = true
                }
            }

            RemotePopoverRow(title: "Peek Terminal Pane", icon: "terminal") {
                withAnimation(.snappy(duration: 0.2)) {
                    showActionPopover = false
                    showPaneSheet = true
                }
                Task { await loadPane() }
            }

            RemotePopoverRow(title: "Refresh Task", icon: "arrow.clockwise") {
                withAnimation(.snappy(duration: 0.2)) { showActionPopover = false }
                Task {
                    if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                        withAnimation(.snappy(duration: 0.22)) { task = fresh }
                    }
                }
            }

            if task.remoteStatus.isLive {
                RemotePopoverDivider()
                RemotePopoverRow(title: "Cancel Task", icon: "stop.circle", destructive: true) {
                    withAnimation(.snappy(duration: 0.2)) {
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
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .fill(recommended ? LoopPalette.accent.opacity(0.08) : Color.primary.opacity(0.035))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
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
            withAnimation(.snappy(duration: 0.22)) {
                actionFeedback = "Input sent"
            }
            if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                withAnimation(.snappy(duration: 0.24)) {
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
            withAnimation(.snappy(duration: 0.22)) {
                actionFeedback = "Cancellation requested"
            }
            if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                withAnimation(.snappy(duration: 0.24)) {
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
