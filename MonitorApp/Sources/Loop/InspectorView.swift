import AppKit
import SwiftUI

/// Level 3 — Codex-style streaming conversation view for the selected task.
struct InspectorView: View {
    @ObservedObject var store: MonitorStore
    @EnvironmentObject private var dispatch: DispatchStore
    let stacked: Bool

    @ObservedObject private var turnMetaStore = ConversationTurnStore.shared
    @StateObject private var webPreview = WebPreviewStore()
    @State private var diagnosticsOpen = false
    @State private var originDraft = ""
    @State private var handoffFlash = false

    var body: some View {
        Group {
            if let task = store.selected {
                content(for: task)
            } else {
                NewTaskHomeView(store: store)
            }
        }
        .environmentObject(webPreview)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Palette.surface)
    }

    @ViewBuilder private func content(for task: ObservedTask) -> some View {
        let turns = store.conversationTurns(for: task)
        let rootTurn = turns.first ?? task
        let latestTurn = turns.last ?? task
        let threadID = store.threadIdentity(for: task)
        let status = latestTurn.monitorStatus

        VStack(spacing: 0) {
            conversationHeader(
                rootTurn: rootTurn,
                latestTurn: latestTurn,
                threadID: threadID,
                turnCount: turns.count
            )
            if let blocker = latestTurn.blocker {
                BlockerPanelView(task: latestTurn, status: status, blocker: blocker)
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                    .padding(.bottom, 4)
            }
            if let id = latestTurn.observationId {
                ObservationActivityView(observationID: id, service: store.observationService)
                    .id(store.activitySource + id)
            } else {
                ActivityView(
                    turns: turns,
                    threadIdentity: threadID,
                    service: store.activityService,
                    turnMetaRevision: turnMetaStore.revision,
                    pendingFollowUp: turnMetaStore.pendingFollowUp,
                    onRetryTurn: { turn in
                        Task {
                            _ = await dispatch.retryTurn(turn, threadIdentity: threadID, monitor: store)
                        }
                    }
                )
                    .equatable()
                    .id(store.activitySource + "::" + threadID)
            }
            TaskFollowUpDockView(store: store, task: latestTurn, threadIdentity: threadID)
        }
    }

    private func conversationHeader(
        rootTurn: ObservedTask,
        latestTurn: ObservedTask,
        threadID: String,
        turnCount: Int
    ) -> some View {
        let turns = store.conversationTurns(for: latestTurn)
        let originTitle = turnMetaStore.effectiveGeminiOrigin(for: threadID, turns: turns)

        return HStack(spacing: 10) {
            Text(rootTurn.titleText)
                .interfaceFont(size: 14, weight: .semibold)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(rootTurn.titleText)

            StatusPill(status: latestTurn.monitorStatus, label: latestTurn.statusLabel)
            if latestTurn.isExternalSession { ExternalSessionBadge() }
            if turnCount > 1 {
                Text("共 \(turnCount) 轮")
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                    .fixedSize()
            }

            Text("\(latestTurn.hostText) · \(latestTurn.workspaceName) · \(latestTurn.providerDisplayName)")
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help("\(latestTurn.hostText) · \(latestTurn.projectText) · \(latestTurn.providerDisplayName)")

            Spacer(minLength: 8)

            if let originTitle {
                Button {
                    originDraft = originTitle
                    diagnosticsOpen = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "link")
                            .font(.system(size: 9.5, weight: .medium))
                        Text(originTitle)
                            .font(DS.Font.micro)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .foregroundStyle(DS.Palette.textSecondary)
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .frame(maxWidth: 160)
                    .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("源头 Gemini 对话：\(originTitle)（点击修改或复制）")
            }

            Button {
                GeminiDesktopBridge.handoff(
                    rootTitle: rootTurn.titleText,
                    latestTurn: latestTurn,
                    threadIdentity: threadID,
                    turnCount: turnCount,
                    turns: turns
                )
                handoffFlash = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                    handoffFlash = false
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: handoffFlash ? "checkmark" : "sparkles")
                        .font(.system(size: 10.5, weight: .medium))
                    Text(handoffFlash ? "已复制" : "回 Gemini")
                        .font(DS.Font.micro)
                }
                .foregroundStyle(handoffFlash ? DS.Palette.success : DS.Palette.textPrimary)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("复制本会话最新进展并唤起 Gemini Desktop（粘贴即可继续接手）")

            ToolbarIconButton(system: "info.circle", size: 13, help: "任务概览 (Overview)", active: diagnosticsOpen) {
                originDraft = turnMetaStore.effectiveGeminiOrigin(for: threadID, turns: turns) ?? ""
                diagnosticsOpen.toggle()
            }
            .nativeFloatingPopover(isPresented: $diagnosticsOpen, preferredEdge: .minY) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        SectionLabel(title: "OVERVIEW")
                        Spacer(minLength: 8)
                        if let attach = latestTurn.tmuxAttachCommand {
                            CopyButton(text: attach, label: "Copy tmux")
                            OpenTmuxButton(task: latestTurn)
                        }
                    }
                    MetadataGrid(rows: latestTurn.overviewRows)

                    Divider().overlay(DS.Palette.divider)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            SectionLabel(title: "GEMINI 源头对话")
                            Spacer(minLength: 8)
                            if let saved = turnMetaStore.geminiOrigin(for: threadID) {
                                CopyButton(text: saved, label: "复制名称")
                            }
                        }
                        HStack(spacing: 8) {
                            TextField("输入源头 Gemini Desktop 对话名称…", text: $originDraft)
                                .textFieldStyle(.roundedBorder)
                                .font(DS.Font.meta)
                                .onSubmit {
                                    turnMetaStore.setGeminiOrigin(originDraft, for: threadID)
                                }
                            Button("保存") {
                                turnMetaStore.setGeminiOrigin(originDraft, for: threadID)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .padding(16)
                .frame(width: 440)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 46)
        .overlay(alignment: .bottom) { Rectangle().fill(DS.Palette.divider).frame(height: 1) }
    }
}

// MARK: - Execution header

/// Kept for compatibility with tests and snapshots.
struct ExecutionHeaderView: View {
    let task: ObservedTask
    let stacked: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                Text(task.titleText)
                    .font(DS.Font.inspectorTitle)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(2)
                    .help(task.titleText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let attach = task.tmuxAttachCommand {
                    CopyButton(text: attach, label: "Copy tmux")
                    OpenTmuxButton(task: task)
                }
                CopyButton(text: task.titleText, label: "Copy title")
            }

            HStack(spacing: 8) {
                StatusPill(status: task.monitorStatus, label: task.statusLabel)
                if task.isExternalSession { ExternalSessionBadge() }
                if let notice = task.nativeUpdateNotice {
                    Text(notice).font(DS.Font.meta).foregroundStyle(DS.Palette.textSecondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 8)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading),
                                     count: stacked ? 2 : 4), alignment: .leading, spacing: 14) {
                fact("HOST", task.hostText)
                fact("PROJECT", task.workspaceName, help: task.projectText)
                fact("LAST PROGRESS", task.lastProgressText)
                fact("DURATION", task.durationText)
            }
            .padding(.top, 12)
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 16)
    }

    private func fact(_ label: String, _ value: String, help: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(DS.Font.micro)
                .foregroundStyle(DS.Palette.textTertiary)
            Text(value)
                .font(DS.Font.statValue)
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(help ?? value)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 12)
        .overlay(alignment: .leading) { Rectangle().fill(DS.Palette.divider).frame(width: 1) }
    }
}

// MARK: - Blocker panel

struct BlockerPanelView: View {
    let task: ObservedTask
    let status: MonitorStatus
    let blocker: Blocker
    @State private var evidenceOpen = false

    private var failed: Bool { status == .failed }
    private var color: Color { failed ? DS.Palette.error : DS.Palette.warning }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                StatusGlyphView(glyph: failed ? .squareCross : .circleMinus, color: color, size: 14)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Text(failed ? "FAILURE" : "BLOCKER")
                            .font(DS.Font.mono(10, weight: .semibold))
                            .tracking(1)
                            .foregroundStyle(color)
                        Text(blocker.code)
                            .font(DS.Font.mono(10))
                            .foregroundStyle(DS.Palette.textTertiary)
                            .textSelection(.enabled)
                    }
                    Text(failed ? "Execution failed at \(task.stage)" : "Execution blocked at \(task.stage)")
                        .font(DS.Font.blockerTitle)
                        .foregroundStyle(DS.Palette.textPrimary)
                        .padding(.top, 4)
                    Text(blocker.message)
                        .font(DS.Font.mono(11.5))
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(2)
                        .help(blocker.message)
                        .padding(.top, 2)

                    HStack(spacing: 24) {
                        fact("Code", blocker.code, mono: true)
                        fact("Last progress", task.lastProgressText, mono: false)
                        fact("Stage", task.stage, mono: true)
                    }
                    .padding(.top, 10)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            HStack(spacing: 4) {
                Button {
                    evidenceOpen.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .interfaceFont(size: 9, weight: .semibold)
                            .rotationEffect(.degrees(evidenceOpen ? 90 : 0))
                        Text(evidenceOpen ? "Hide evidence" : "Show evidence")
                            .font(DS.Font.meta)
                    }
                    .foregroundStyle(DS.Palette.textSecondary)
                    .padding(.horizontal, 6)
                    .frame(height: 20)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                CopyButton(text: "\(blocker.code): \(blocker.message)", label: "Copy details")

                Spacer()

                Text("Observe only · resolution happens in Loop")
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.trailing, 6)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .overlay(alignment: .top) {
                Rectangle().fill(color.opacity(0.18)).frame(height: 1)
            }

            if evidenceOpen {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(blocker.message)
                            .font(DS.Font.mono(10.5))
                            .foregroundStyle(DS.Palette.textSecondary)
                        Text("code: \(blocker.code)\nexecution: \(task.executionText)\nstage: \(task.stage)\nstate: \(task.state)")
                            .font(DS.Font.mono(10.5))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .frame(maxHeight: 180)
                .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DS.Palette.divider, lineWidth: 1))
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
        .background(RoundedRectangle(cornerRadius: DS.Metric.blockerRadius).fill(color.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: DS.Metric.blockerRadius)
            .strokeBorder(color.opacity(0.30), lineWidth: 1))
    }

    private func fact(_ label: String, _ value: String, mono: Bool) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textTertiary)
            Text(value)
                .font(mono ? DS.Font.mono(10.5) : DS.Font.meta)
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textPrimary)
        }
    }
}

// MARK: - Timeline

struct TimelineView: View {
    let items: [TimelineItem]
    let live: Bool
    @State private var expanded = false

    static func visibleItems(_ items: [TimelineItem], expanded: Bool) -> [TimelineItem] {
        expanded ? items : Array(items.suffix(10))
    }

    var body: some View {
        let visible = Self.visibleItems(items, expanded: expanded)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(visible) { item in
                TimelineRowView(item: item, last: item.id == visible.last?.id && !live)
            }
            if live {
                HStack(spacing: 12) {
                    Spacer().frame(width: 66)
                    Circle()
                        .fill(DS.Palette.running)
                        .frame(width: 6, height: 6)
                        .frame(width: 16)
                    Text("Live — awaiting next event")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .padding(.top, 2)
            }
            if items.count > 10 {
                Button(expanded ? "Show latest 10" : "Show all \(items.count) events") {
                    expanded.toggle()
                }
                .buttonStyle(.plain)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.accent)
                .padding(.top, 8)
            }
        }
    }
}

struct TimelineRowView: View {
    let item: TimelineItem
    let last: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(item.time)
                .font(DS.Font.mono(10.5))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(DS.Palette.textTertiary)
                .frame(width: 66, alignment: .leading)
                .padding(.top, 1)

            ZStack(alignment: .top) {
                if !last {
                    Rectangle()
                        .fill(DS.Palette.border)
                        .frame(width: 1)
                        .padding(.top, 17)
                }
                ZStack {
                    Circle().fill(DS.Palette.surface)
                    Circle().strokeBorder(item.kind == .error ? DS.Palette.error : DS.Palette.border, lineWidth: 1)
                    Image(systemName: item.kind.symbol)
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(item.kind.color)
                }
                .frame(width: 16, height: 16)
            }
            .frame(width: 16)
            .fixedSize(horizontal: true, vertical: false)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .interfaceFont(size: 12, weight: item.kind == .error ? .semibold : .medium)
                    .foregroundStyle(item.kind == .error ? DS.Palette.error : DS.Palette.textPrimary)
                if item.meta != nil || item.mono != nil {
                    HStack(spacing: 8) {
                        if let meta = item.meta {
                            Text(meta).font(DS.Font.meta).monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                        }
                        if let mono = item.mono {
                            Text(mono).font(DS.Font.monoRowMeta)
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                    }
                }
            }
            .padding(.bottom, 12)

            Spacer(minLength: 0)
        }
    }
}

// MARK: - Raw snapshot

struct RawSnapshotView: View {
    let task: ObservedTask

    private var text: String {
        var payload: [String: Any] = [
            "execution_id": task.executionText,
            "task_ref": task.taskRef,
            "state": task.state,
            "stage": task.stage,
            "activity": task.activityText,
            "host": task.hostText,
            "provider": task.providerText,
            "project": task.projectText,
            "started_at": task.timestamps.startedAt ?? NSNull(),
            "last_progress_at": task.timestamps.lastProgressAt ?? NSNull(),
            "observed_at": task.timestamps.observedAt,
            "progress_basis": task.progressBasis,
            "phases": task.phases.count,
            "events": task.recentEvents.items.count,
            "event_coverage": task.recentEvents.coverage,
            "host_operations": task.hostOperations.count,
            "authority_status": task.mutationBoundary.authorityStatus,
        ]
        if let blocker = task.blocker {
            payload["blocker"] = ["code": blocker.code, "message": blocker.message]
        } else {
            payload["blocker"] = NSNull()
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload,
                                                     options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Exact observer payload — for debugging, not for reading status.")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer()
                CopyButton(text: text, label: "Copy JSON")
            }
            Text(text)
                .font(DS.Font.mono(11))
                .foregroundStyle(DS.Palette.textSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.divider, lineWidth: 1))
        }
        .padding(20)
    }
}

// MARK: - Empty state

struct EmptyStateView: View {
    let hasTasks: Bool

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.system(size: 17))
                .foregroundStyle(DS.Palette.textTertiary)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
            Text(hasTasks ? "No execution selected" : "No executions observed")
                .interfaceFont(size: 13, weight: .semibold)
                .foregroundStyle(DS.Palette.textPrimary)
            Text(hasTasks
                 ? "Select an execution to inspect its stage, blocker and timeline. Use ↑ ↓ to move through the list."
                 : "The observer is connected and healthy, but Loop has not reported any executions in the last 24h.")
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            HStack(spacing: 4) { Kbd(text: "⌘R"); Text("Refresh") }
            .font(DS.Font.micro)
            .foregroundStyle(DS.Palette.textTertiary)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
