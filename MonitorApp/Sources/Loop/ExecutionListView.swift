import AppKit
import SwiftUI

enum ListPopover { case options }

/// Level 2 — the execution list. Header, grouped rows, pagination.
struct ExecutionListView: View {
    @ObservedObject var store: MonitorStore
    @Binding var popover: ListPopover?

    var body: some View {
        VStack(spacing: 0) {
            activeFiltersBar
            content
            pagination
        }
        .background(DS.Palette.surface)
    }

    // MARK: active filters chip strip (only shown when a filter chip is active)

    @ViewBuilder private var activeFiltersBar: some View {
        if store.projectFilter != nil || store.hostFilter != nil {
            HStack(spacing: 6) {
                if let project = store.projectFilter {
                    Button {
                        store.projectFilter = nil
                    } label: {
                        HStack(spacing: 4) {
                            Text(project).font(DS.Font.micro)
                            Image(systemName: "xmark").font(.system(size: 8))
                        }
                        .foregroundStyle(DS.Palette.accent)
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.selection))
                    }
                    .buttonStyle(.plain)
                    .help("Clear project filter")
                }
                if let host = store.hostFilter {
                    Button {
                        store.hostFilter = nil
                    } label: {
                        HStack(spacing: 4) {
                            Text(host).font(DS.Font.mono(10))
                            Image(systemName: "xmark").font(.system(size: 8))
                        }
                        .foregroundStyle(DS.Palette.accent)
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.selection))
                    }
                    .buttonStyle(.plain)
                    .help("Clear host filter")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .overlay(alignment: .bottom) { Rectangle().fill(DS.Palette.divider).frame(height: 1) }
        }
    }

    // MARK: body

    @ViewBuilder private var content: some View {
        if store.visibleTasks.isEmpty {
            emptyState
        } else {
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    ForEach(store.groupedTasks) { group in
                        if let title = group.title {
                            Section {
                                rows(group.tasks)
                            } header: {
                                groupHeader(title, count: group.tasks.count)
                            }
                        } else {
                            rows(group.tasks)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .focusEffectDisabledIfAvailable()
        }
    }

    private func rows(_ tasks: [ObservedTask]) -> some View {
        ForEach(tasks, id: \.executionIdentity) { task in
            ExecutionRowView(task: task,
                             status: task.monitorStatus,
                             selected: store.isSelectedThread(task),
                             displayTitle: store.threadTitle(for: task),
                             turnCount: store.conversationTurns(for: task).count,
                             onSelect: {
                store.beginSelection(task.taskRef, executionRef: task.executionRef)
            }, onArchive: { store.archiveLocally(task) })
        }
    }

    private func groupHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(DS.Font.bodyEmphasis)
                .foregroundStyle(DS.Palette.textSecondary)
            Text("\(count)")
                .font(DS.Font.body)
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textSecondary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(height: DS.Metric.listGroupHeaderHeight)
        .background(DS.Palette.surfaceSecondary.opacity(0.92))
        .overlay(alignment: .bottom) { Rectangle().fill(DS.Palette.divider).frame(height: 1) }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "tray")
                .font(.system(size: 15))
                .foregroundStyle(DS.Palette.textTertiary)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
            Text(store.searchText.isEmpty ? "Nothing in this view" : "No executions match “\(store.searchText)”")
                .interfaceFont(size: 12)
                .foregroundStyle(DS.Palette.textTertiary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var pagination: some View {
        HStack {
            Text(store.visibleTasks.isEmpty ? "0 results" : "1–\(store.visibleTasks.count) of \(store.visibleTasks.count)")
                .font(DS.Font.micro)
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textTertiary)
            Spacer()
            if store.hasMoreInCurrentView {
                Button("Load more") { Task { await store.loadMore() } }
                    .buttonStyle(.plain)
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.accent)
                    .help("Load the next page from the Observer")
            } else {
                Text("1 / 1")
                    .font(DS.Font.micro)
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: DS.Metric.paginationHeight)
        .overlay(alignment: .top) { Rectangle().fill(DS.Palette.divider).frame(height: 1) }
    }
}

// MARK: - Row

struct ExecutionRowView: View {
    let task: ObservedTask
    let status: MonitorStatus
    let selected: Bool
    var displayTitle: String? = nil
    var turnCount: Int = 1
    let onSelect: () -> Void
    let onArchive: () -> Void

    @State private var hovering = false

    private var resolvedTitle: String { displayTitle ?? task.titleText }

    var body: some View {
        // Status and selection are value inputs from the same parent snapshot.
        // A refresh must invalidate the lazy row even when task bytes did not change.
        Button(action: onSelect) {
            HStack(spacing: 8) {
                StatusGlyphView(glyph: status.glyph, color: status.color, size: 12)
                    .frame(width: 12)
                    .help(statusExplanation)
                Text(resolvedTitle)
                    .font(DS.Font.rowTitle)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help("\(resolvedTitle)\n\(task.workspaceName) · \(task.hostText) · \(task.providerDisplayName)")
                if turnCount > 1 {
                    Text("\(turnCount)轮")
                        .font(DS.Font.micro)
                        .foregroundStyle(DS.Palette.textTertiary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                        .fixedSize()
                }
                Spacer(minLength: 6)
                Text(task.durationText)
                    .font(DS.Font.meta)
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
                    .frame(width: 56, alignment: .trailing)
                    .opacity(hovering && status.canArchiveLocally ? 0 : 1)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: DS.Metric.rowHeight)
            .background(selected ? DS.Palette.selection : (hovering ? DS.Palette.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .overlay(alignment: .trailing) {
            if hovering && status.canArchiveLocally {
                Button(action: onArchive) {
                    Image(systemName: "archivebox")
                        .interfaceFont(size: 12)
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("Archive on this Mac. Restore from the archive button in the top bar.")
                .accessibilityLabel("Archive \(resolvedTitle) on this Mac")
                .padding(.trailing, 12)
            }
        }
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Copy title") { copy(resolvedTitle) }
            Button("Copy execution ID") { copy(task.executionText) }
            Button("Copy workspace path") { copy(task.projectText) }
            Button("Copy summary") { copy(summaryText(task: task, status: status)) }
            if let attach = task.tmuxAttachCommand {
                Divider()
                Button("Copy tmux attach") { copy(attach) }
                Button("Open tmux in Terminal") { TmuxSessionAccess.open(task) }
            }
            if status.canArchiveLocally {
                Divider()
                Button("Archive on this Mac", action: onArchive)
            }
            Divider()
            Text("Read-only — no execution actions")
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(statusExplanation), \(resolvedTitle), \(task.projectText) on \(task.hostText)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var statusExplanation: String {
        "Last reported execution state: \(task.statusLabel)" + (task.nativeUpdateNotice.map { " · " + $0 } ?? "")
    }

    private func tailColor(_ status: MonitorStatus) -> Color {
        if status.isAttention { return status.color }
        return DS.Palette.textTertiary
    }

    private func summaryText(task: ObservedTask, status: MonitorStatus) -> String {
        var lines = ["\(status.label) · \(resolvedTitle)",
                     "\(task.projectText) · \(task.hostText) · \(task.executionText)",
                     "stage \(task.displayStage) · last progress \(task.lastProgressText)"]
        if let blocker = task.blocker { lines.append("\(blocker.code): \(blocker.message)") }
        return lines.joined(separator: "\n")
    }

    private func copy(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }
}

// MARK: - Filter

struct FilterPopover: View {
    @ObservedObject var store: MonitorStore

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("View options").font(DS.Font.bodyEmphasis)
                Spacer()
                Button("Reset") {
                    store.projectFilter = nil
                    store.hostFilter = nil
                    store.view = .recent
                    store.timeWindow = .all
                    store.executionOrder = .activity
                }
                .buttonStyle(.plain)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.accent)
            }
            .padding(16)
            Divider().overlay(DS.Palette.divider)
            VStack(spacing: 12) {
                option("Project", icon: "folder", value: store.projectFilter ?? "All projects") {
                    Button("All projects") { store.projectFilter = nil }
                    ForEach(store.projectOptions) { option in
                        Button(option.name) { store.projectFilter = option.name }
                    }
                }
                option("Host", icon: "desktopcomputer", value: store.hostFilter ?? "All hosts") {
                    Button("All hosts") { store.hostFilter = nil }
                    ForEach(store.hostOptions) { option in
                        Button(option.name) { store.hostFilter = option.name }
                    }
                }
                option("State", icon: "circle.dotted", value: store.view.navigationTitle) {
                    ForEach(MonitorView.allCases) { view in
                        Button(view.navigationTitle) { store.view = view }
                    }
                }
            }
            .padding(16)
            Divider().overlay(DS.Palette.divider)
            VStack(spacing: 12) {
                option("Ordering", icon: "arrow.up.arrow.down", value: store.executionOrder.rawValue) {
                    ForEach(ExecutionOrder.allCases) { order in
                        Button(order.rawValue) { store.executionOrder = order }
                    }
                }
                option("Time range", icon: "clock", value: timeLabel(store.timeWindow)) {
                    ForEach(TimeWindow.allCases) { window in
                        Button(timeLabel(window)) { store.timeWindow = window }
                    }
                }
            }
            .padding(16)
        }
        .foregroundStyle(DS.Palette.textPrimary)
        .frame(width: 330)
        .background(DS.Palette.surface)
    }

    private func timeLabel(_ window: TimeWindow) -> String {
        switch window {
        case .all: return "全部时间"
        case .hour: return "最近 1 小时"
        case .day: return "最近 24 小时"
        case .week: return "最近 7 天"
        }
    }

    private func option<Content: View>(_ title: String, icon: String, value: String,
                                      @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .frame(width: 16)
                .foregroundStyle(DS.Palette.textSecondary)
            Text(title).font(DS.Font.body)
                .foregroundStyle(DS.Palette.textSecondary)
            Spacer(minLength: 8)
            Menu(content: content) {
                HStack(spacing: 6) {
                    Text(value).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .medium))
                }
                .font(DS.Font.body)
                .padding(.horizontal, 10)
                .frame(width: 150, height: 28)
                .background(RoundedRectangle(cornerRadius: 7).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DS.Palette.border, lineWidth: 1))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(title)
            .accessibilityValue(value)
        }
    }
}

/// Minimal wrapping row so filter chips never clip in a narrow popover.
struct FlowRow: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Shared toolbar button

struct ToolbarIconButton: View {
    let system: String
    var size: CGFloat = 13
    var help: String?
    var active = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(active || hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                .frame(width: 28, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(active ? 0.10 : (hovering ? 0.065 : 0)))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(help ?? "")
    }
}

extension View {
    @ViewBuilder
    func focusEffectDisabledIfAvailable() -> some View {
        if #available(macOS 14.0, *) {
            self.focusEffectDisabled()
        } else {
            self
        }
    }
}
