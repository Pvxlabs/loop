import LoopCore
import SwiftUI

/// Task progress, structured option reply dock, and live Peek Pane sheet for `LoopRemote`.
public struct RemoteTaskDetailView: View {
    @Bindable var store: RemoteHubStore
    let initialTask: ObservedTask

    @State private var task: ObservedTask
    @State private var customReply: String = ""
    @State private var isSubmittingAction = false
    @State private var actionFeedback: String?
    @State private var showPaneSheet = false
    @State private var showCancelConfirm = false
    @State private var paneSnapshot: RemotePaneSnapshot?
    @State private var isLoadingPane = false

    public init(store: RemoteHubStore, initialTask: ObservedTask) {
        self.store = store
        self.initialTask = initialTask
        self._task = State(initialValue: initialTask)
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerCard
                if let blocker = task.blocker {
                    blockerCard(blocker)
                }
                if let summary = task.finalResult?.summary, !summary.isEmpty {
                    summaryCard(summary)
                }
                if let pending = task.effectivePendingQuestion {
                    questionCard(pending)
                }
            }
            .padding(16)
        }
        .background(LoopPalette.canvas)
        .navigationTitle(task.normalizedNodeID)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    showPaneSheet = true
                    Task { await loadPane() }
                } label: {
                    Image(systemName: "terminal")
                }

                if task.remoteStatus.isLive {
                    Button(role: .destructive) {
                        showCancelConfirm = true
                    } label: {
                        Image(systemName: "stop.circle")
                    }
                    .disabled(isSubmittingAction)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if task.remoteStatus == .waitingInput {
                stickyReplyDock
            }
        }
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
    }

    private var headerCard: some View {
        let status = task.remoteStatus
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label(status.label, systemImage: status.symbolName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(status.color)
                Spacer()
                Text(task.taskRef)
                    .font(.caption2.monospaced())
                    .foregroundStyle(LoopPalette.textTertiary)
            }

            Text(task.remoteDisplayTitle)
                .font(.headline)
                .foregroundStyle(LoopPalette.textPrimary)

            HStack(spacing: 12) {
                Label(task.normalizedNodeID, systemImage: "server.rack")
                Label(ProviderDisplay.name(for: task.routing.provider.identifier), systemImage: "cpu")
                Spacer()
                Text(RelativeTime.ago(since: task.remoteUpdatedDate))
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(LoopPalette.textSecondary)

            if !task.currentActivity.label.isEmpty {
                Text(task.currentActivity.label)
                    .font(.caption)
                    .foregroundStyle(LoopPalette.textBody)
                    .padding(.top, 2)
            }

            if let feedback = actionFeedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(LoopPalette.accent)
            }
        }
        .padding(14)
        .background(LoopPalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(LoopPalette.border, lineWidth: 1)
        )
    }

    private func blockerCard(_ blocker: Blocker) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(blocker.code)
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(LoopPalette.warning)
            Text(blocker.message)
                .font(.subheadline)
                .foregroundStyle(LoopPalette.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(LoopPalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(LoopPalette.warning.opacity(0.45), lineWidth: 1)
        )
    }

    private func summaryCard(_ summary: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Summary")
                .font(.caption.weight(.semibold))
                .foregroundStyle(LoopPalette.textSecondary)
            Text(summary)
                .font(.subheadline)
                .foregroundStyle(LoopPalette.textBody)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(LoopPalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(LoopPalette.border, lineWidth: 1)
        )
    }

    private func questionCard(_ pending: PendingQuestion) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(pending.effectiveQuestions) { item in
                VStack(alignment: .leading, spacing: 8) {
                    if let header = item.header, !header.isEmpty {
                        Text(header)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(LoopPalette.warning)
                    }
                    Text(item.question)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(LoopPalette.textPrimary)

                    ForEach(item.options) { option in
                        let recommended = StructuredOptionParser.isRecommended(option)
                        Button {
                            Task { await performSendInput(option.label) }
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.label)
                                        .font(.subheadline.weight(recommended ? .semibold : .regular))
                                        .foregroundStyle(LoopPalette.textPrimary)
                                    if let desc = option.description, !desc.isEmpty {
                                        Text(desc)
                                            .font(.caption)
                                            .foregroundStyle(LoopPalette.textSecondary)
                                    }
                                }
                                Spacer()
                                Image(systemName: "arrow.up.circle.fill")
                                    .foregroundStyle(recommended ? LoopPalette.accent : LoopPalette.textTertiary)
                            }
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(recommended ? LoopPalette.accent.opacity(0.10) : LoopPalette.surfaceSecondary)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isSubmittingAction)
                    }
                }
            }
        }
        .padding(14)
        .background(LoopPalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(LoopPalette.warning.opacity(0.4), lineWidth: 1)
        )
    }

    private var stickyReplyDock: some View {
        HStack(spacing: 8) {
            TextField("Reply to task...", text: $customReply, axis: .vertical)
                .lineLimit(1...4)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(LoopPalette.surfaceSecondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            Button {
                let text = customReply.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                Task {
                    await performSendInput(text)
                    customReply = ""
                }
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title2)
                    .foregroundStyle(LoopPalette.accent)
            }
            .disabled(isSubmittingAction || customReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private var paneSheet: some View {
        NavigationStack {
            Group {
                if isLoadingPane && paneSnapshot == nil {
                    ProgressView()
                } else {
                    ScrollView([.vertical, .horizontal]) {
                        Text(paneSnapshot?.captured ?? "No pane output")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(LoopPalette.codeLogText)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                    .background(LoopPalette.canvas)
                }
            }
            .navigationTitle("Pane")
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
            actionFeedback = "Input sent"
            if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                task = fresh
            }
        } catch {
            actionFeedback = error.localizedDescription
        }
    }

    private func performCancel() async {
        isSubmittingAction = true
        defer { isSubmittingAction = false }
        do {
            _ = try await store.cancelTask(taskRef: task.taskRef)
            actionFeedback = "Cancellation requested"
            if let fresh = try? await store.fetchTaskDetail(task.taskRef) {
                task = fresh
            }
        } catch {
            actionFeedback = error.localizedDescription
        }
    }
}
