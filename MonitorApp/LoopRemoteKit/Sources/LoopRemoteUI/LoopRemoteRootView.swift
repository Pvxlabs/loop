import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

private struct NavigatedRemoteTask: Identifiable, Hashable {
    let task: ObservedTask
    var id: String { task.taskRef }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.task.taskRef == rhs.task.taskRef
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(task.taskRef)
    }
}

private enum TasksRoute: Hashable {
    case task(NavigatedRemoteTask)
    case archived
}

/// Pure native iOS 26 / 27 root shell for `LoopRemote` preserving Loop's signature Linear layout:
/// - Native Liquid Glass **3 + 1** floating bottom dock:
///   `Inbox` / `Tasks` / `+ Start a Loop` capsule + standalone circular Proactive Cruise orb
///   (tap to toggle rotating gradient-orange Cruise, long-press to open settings & proposals)
/// - `Inbox`: unhandled tasks, alerts, and Proactive Cruise proposals
/// - `Tasks`: `Runtime` at top, `Recent` directly below, and `Archived` full-page entry at the bottom
public struct LoopRemoteRootView: View {
    private enum RemoteTab: String, Hashable {
        case inbox
        case tasks
    }

    @Bindable var store: RemoteHubStore
    @State private var activeTab: RemoteTab = .tasks
    @State private var inboxPath: [NavigatedRemoteTask] = []
    @State private var tasksPath: [TasksRoute] = []

    @State private var pendingCancelTask: ObservedTask?
    @State private var showCancelConfirm = false

    @State private var showComposer = false
    @State private var composerDefaultNode = "auto"
    @State private var showCruise = false
    @State private var showPairing = false

    @Namespace private var filterNamespace
    @Namespace private var dockNamespace

    public init(store: RemoteHubStore) {
        self.store = store
    }

    private var activeDefaultNode: String {
        store.selectedNode == "all" ? "auto" : store.selectedNode
    }

    private var isAtRootLevel: Bool {
        switch activeTab {
        case .inbox:
            return inboxPath.isEmpty
        case .tasks:
            return tasksPath.isEmpty
        }
    }

    public var body: some View {
        Group {
            if !store.isPaired {
                unpairedView
            } else {
                pairedTabView
            }
        }
        .sheet(isPresented: $showComposer) {
            RemoteComposerSheet(store: store, defaultNode: composerDefaultNode) {
                activeTab = .tasks
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showCruise) {
            RemoteCruiseSheet(store: store) {
                activeTab = .tasks
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showPairing) {
            RemotePairingSheet(store: store)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .confirmationDialog(
            "Cancel running task?",
            isPresented: $showCancelConfirm,
            titleVisibility: .visible
        ) {
            Button("Cancel Task", role: .destructive) {
                if let target = pendingCancelTask {
                    Task {
                        _ = try? await store.cancelTask(taskRef: target.taskRef)
                    }
                }
                pendingCancelTask = nil
            }
            Button("Keep Running", role: .cancel) {
                pendingCancelTask = nil
            }
        }
        .task {
            if store.isPaired && !store.isDemoMode {
                store.startPolling()
            }
        }
    }

    // MARK: - Native iOS 26 / 27 Liquid Glass 3 + 1 Shell

    private var pairedTabView: some View {
        ZStack {
            NavigationStack(path: $inboxPath) {
                inboxListView
                    .navigationTitle("Inbox")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.large)
                    #endif
                    .toolbar { inboxToolbar }
                    .navigationDestination(for: NavigatedRemoteTask.self) { target in
                        RemoteTaskDetailView(store: store, initialTask: target.task)
                            .onAppear {
                                store.markInboxRead(target.task)
                            }
                    }
            }
            .opacity(activeTab == .inbox ? 1 : 0)
            .allowsHitTesting(activeTab == .inbox)
            .accessibilityHidden(activeTab != .inbox)

            NavigationStack(path: $tasksPath) {
                tasksListView
                    .navigationTitle("Tasks")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.large)
                    #endif
                    .toolbar { tasksToolbar }
                    .navigationDestination(for: TasksRoute.self) { route in
                        switch route {
                        case .task(let target):
                            RemoteTaskDetailView(store: store, initialTask: target.task)
                                .onAppear {
                                    store.markInboxRead(target.task)
                                }
                        case .archived:
                            RemoteArchivedTasksView(store: store) { task in
                                tasksPath.append(.task(NavigatedRemoteTask(task: task)))
                            }
                        }
                    }
            }
            .opacity(activeTab == .tasks ? 1 : 0)
            .allowsHitTesting(activeTab == .tasks)
            .accessibilityHidden(activeTab != .tasks)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isAtRootLevel {
                liquidGlassBottomDock
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(RemoteMotion.snappy, value: isAtRootLevel)
    }

    private var liquidGlassBottomDock: some View {
        GlassEffectContainer(spacing: 14) {
            HStack(spacing: 14) {
                HStack(spacing: 4) {
                    dockTabButton(
                        tab: .inbox,
                        systemImage: activeTab == .inbox ? "tray.fill" : "tray",
                        accessibilityLabel: "Inbox",
                        badgeCount: store.inboxUnreadCount
                    )

                    dockTabButton(
                        tab: .tasks,
                        systemImage: "checklist",
                        accessibilityLabel: "Tasks",
                        badgeCount: 0
                    )

                    Button {
                        RemoteHaptics.lightImpact()
                        composerDefaultNode = activeDefaultNode
                        showComposer = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(Color.primary)
                            .frame(width: 64, height: 48)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Start a Loop")
                }
                .padding(.horizontal, 6)
                .frame(height: 58)
                .glassEffect(.regular.interactive(), in: .capsule)

                RemoteCruiseOrbButton(
                    isActive: store.isCruiseActive,
                    pendingProposalCount: store.pendingCruiseProposals.count,
                    onToggle: {
                        RemoteHaptics.lightImpact()
                        store.toggleAutoCruise()
                    },
                    onOpenSettings: {
                        RemoteHaptics.mediumImpact()
                        showCruise = true
                    }
                )
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private func dockTabButton(
        tab: RemoteTab,
        systemImage: String,
        accessibilityLabel: String,
        badgeCount: Int
    ) -> some View {
        let selected = activeTab == tab
        return Button {
            if activeTab != tab {
                RemoteHaptics.lightImpact()
                withAnimation(RemoteMotion.snappy) {
                    activeTab = tab
                }
            }
        } label: {
            ZStack {
                if selected {
                    Capsule()
                        .fill(Color.primary.opacity(0.11))
                        .matchedGeometryEffect(id: "activeDockPill", in: dockNamespace)
                }

                Image(systemName: systemImage)
                    .font(.system(size: 19, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .overlay(alignment: .topTrailing) {
                        if badgeCount > 0 {
                            Text(badgeCount > 99 ? "99+" : "\(badgeCount)")
                                .font(.system(size: 10, weight: .bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, badgeCount > 9 ? 5 : 4)
                                .frame(minWidth: 17, minHeight: 17)
                                .background(Capsule().fill(Color.red))
                                .offset(x: 11, y: -8)
                        }
                    }
            }
            .frame(width: 68, height: 48)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    // MARK: - Inbox Tab (Unhandled Tasks, Alerts & Proactive Cruise Proposals)

    private var inboxListView: some View {
        let items = store.inboxTasks
        let proposals = store.pendingCruiseProposals
        let isEmpty = items.isEmpty && proposals.isEmpty

        return List {
            if case .degraded = store.connectionState {
                degradedConnectionRow
                    .listRowBackground(RemoteSemanticSurface.canvas)
            }

            if !proposals.isEmpty {
                Section {
                    ForEach(proposals) { proposal in
                        RemoteCruiseProposalCard(
                            proposal: proposal,
                            onAdopt: {
                                RemoteHaptics.success()
                                store.adoptCruiseProposal(proposal)
                                activeTab = .tasks
                            },
                            onDismiss: {
                                RemoteHaptics.lightImpact()
                                Task {
                                    await store.decideCruiseProposal(id: proposal.id, decision: "dismiss")
                                }
                            }
                        )
                        .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
                        .listRowBackground(RemoteSemanticSurface.canvas)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                Task {
                                    await store.decideCruiseProposal(id: proposal.id, decision: "dismiss")
                                }
                            } label: {
                                Label("忽略", systemImage: "xmark")
                            }
                        }
                    }
                } header: {
                    HStack(spacing: 6) {
                        LoopRingGlyph(size: 12, color: LoopPalette.accent)
                        Text("Cruise Proposals · \(proposals.count)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .textCase(nil)
                    }
                    .padding(.vertical, 2)
                }
            }

            if !items.isEmpty {
                Section {
                    ForEach(items) { task in
                        let unread = store.isInboxUnread(task)
                        let canArchive = task.canRemoteArchive

                        Button {
                            store.markInboxRead(task)
                            inboxPath.append(NavigatedRemoteTask(task: task))
                        } label: {
                            NativeInboxRowView(task: task, title: store.threadTitle(for: task), isUnread: unread)
                        }
                        .tint(.primary)
                        .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
                        .listRowBackground(RemoteSemanticSurface.canvas)
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button {
                                withAnimation(RemoteMotion.rowAction) {
                                    store.toggleInboxRead(task)
                                }
                            } label: {
                                Label(
                                    unread ? "Handled" : "Unread",
                                    systemImage: unread ? "checkmark.circle.fill" : "envelope.badge.fill"
                                )
                            }
                            .tint(.indigo)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: (!store.showReadInInbox || canArchive) ? .destructive : nil) {
                                withAnimation(RemoteMotion.rowAction) {
                                    store.dismissFromInbox(task)
                                }
                            } label: {
                                Label(
                                    canArchive ? "Archive" : "Hide",
                                    systemImage: canArchive ? "archivebox.fill" : "eye.slash.fill"
                                )
                            }
                            .tint(canArchive ? .red : .secondary)
                        }
                        .contextMenu {
                            taskContextMenuItems(for: task, tab: .inbox)
                        }
                    }
                } header: {
                    if !proposals.isEmpty {
                        Text("Unhandled Tasks · \(items.count)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .textCase(nil)
                            .padding(.vertical, 2)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(RemoteSemanticSurface.canvas.ignoresSafeArea())
        .overlay {
            if isEmpty {
                ContentUnavailableView(
                    "Inbox Clear",
                    systemImage: "tray",
                    description: Text(
                        store.showReadInInbox
                            ? "所有任务与巡航提案均已处理。"
                            : "暂无未处理的任务提醒或巡航提案。"
                    )
                )
            }
        }
        .refreshable {
            await store.refreshNow()
        }
    }

    // MARK: - Tasks Tab (Runtime at Top, Recent Below, Archived Full-Page Entry at Bottom)

    private var tasksListView: some View {
        let runtime = store.runtimeTasks
        let recent = Array(store.recentCompletedTasks.prefix(40))
        let archivedCount = store.archivedTasksForNode.count

        return List {
            if case .degraded = store.connectionState {
                degradedConnectionRow
                    .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
                    .listRowSeparator(.hidden)
                    .listRowBackground(RemoteSemanticSurface.canvas)
            }

            if let actionError = store.lastActionError, !actionError.isEmpty {
                actionErrorBannerRow(actionError)
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                    .listRowSeparator(.hidden)
                    .listRowBackground(RemoteSemanticSurface.canvas)
            }

            // Original horizontal node filter pill strip (`All | ≡   p620   imac   air`)
            nodeFilterStripRow
                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 8, trailing: 0))
                .listRowSeparator(.hidden)
                .listRowBackground(RemoteSemanticSurface.canvas)

            // 1. Runtime (top-most section, aligned with macOS Running)
            linearSectionHeaderRow("Runtime")
            if runtime.isEmpty {
                Text("No active tasks")
                    .font(.system(size: 14))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(RemoteSemanticSurface.canvas)
            } else {
                ForEach(runtime) { task in
                    linearTaskListRow(for: task, isArchived: false)
                }
            }

            linearSectionDividerRow

            // 2. Recent (directly below Runtime, aligned with macOS Recent)
            linearSectionHeaderRow("Recent")
            if recent.isEmpty {
                Text("No recent tasks")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 32)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(RemoteSemanticSurface.canvas)
            } else {
                ForEach(recent) { task in
                    linearTaskListRow(for: task, isArchived: false)
                }
            }

            linearSectionDividerRow

            // 3. Archived full-page entry row at the bottom
            Button {
                RemoteHaptics.lightImpact()
                tasksPath.append(.archived)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "archivebox")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 18)

                    Text("Archived")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(.primary)

                    Spacer()

                    if archivedCount > 0 {
                        Text("\(archivedCount)")
                            .font(.system(size: 13.5).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .tint(.primary)
            .listRowInsets(EdgeInsets(top: 2, leading: 20, bottom: 16, trailing: 20))
            .listRowSeparator(.hidden)
            .listRowBackground(RemoteSemanticSurface.canvas)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(RemoteSemanticSurface.canvas.ignoresSafeArea())
        .refreshable {
            await store.refreshNow()
        }
    }

    private func actionErrorBannerRow(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(LoopPalette.error)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                withAnimation(RemoteMotion.snappy) {
                    store.lastActionError = nil
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(LoopPalette.error.opacity(0.10))
        )
    }

    private var nodeFilterStripRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    filterPillButton(id: "all", label: "All")
                    ForEach(store.nodesSnapshot?.nodes ?? []) { node in
                        filterPillButton(id: node.displayName, label: node.displayName)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 4)
            }
        }
        .scrollClipDisabled()
    }

    @ViewBuilder
    private func filterPillButton(id: String, label: String) -> some View {
        let selected = store.selectedNode == id
        if selected {
            Button {
                RemoteHaptics.lightImpact()
            } label: {
                HStack(spacing: 8) {
                    Text(label)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.primary)

                    Rectangle()
                        .fill(Color.primary.opacity(0.16))
                        .frame(width: 0.75, height: 12)

                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.primary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7.5)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .glassEffectID("activeFilterPill", in: filterNamespace)
        } else {
            Button {
                RemoteHaptics.lightImpact()
                withAnimation(RemoteMotion.snappy) {
                    store.selectedNode = id
                }
            } label: {
                Text(label)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7.5)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private func linearSectionHeaderRow(_ title: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)

            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(RemoteSemanticSurface.canvas)
    }

    private var linearSectionDividerRow: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.07))
            .frame(height: 0.5)
            .padding(.top, 10)
            .padding(.bottom, 4)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(RemoteSemanticSurface.canvas)
    }

    /// Tasks row: original pure-canvas 1-line Linear row inside native `List`,
    /// with native touch highlight, long-press `.contextMenu`, and NO horizontal swipe.
    private func linearTaskListRow(for task: ObservedTask, isArchived: Bool) -> some View {
        Button {
            store.markInboxRead(task)
            tasksPath.append(.task(NavigatedRemoteTask(task: task)))
        } label: {
            LinearTaskRow(task: task, title: store.threadTitle(for: task), isArchived: isArchived)
        }
        .tint(.primary)
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        .listRowSeparator(.hidden)
        .listRowBackground(RemoteSemanticSurface.canvas)
        .contextMenu {
            taskContextMenuItems(for: task, tab: .tasks)
        }
    }

    // MARK: - Native iOS 27 Top-Right Morphing Menu Toolbars

    @ToolbarContentBuilder
    private var inboxToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Section("Inbox") {
                    Toggle(isOn: $store.showReadInInbox) {
                        Label("Show Handled", systemImage: "eye")
                    }

                    if store.inboxUnreadTaskCount > 0 {
                        Button {
                            withAnimation(RemoteMotion.rowAction) {
                                store.markAllInboxRead()
                            }
                        } label: {
                            Label("Mark All Handled (\(store.inboxUnreadTaskCount))", systemImage: "checkmark.circle")
                        }
                    }

                    if !store.inboxDismissedRefs.isEmpty {
                        Button {
                            withAnimation(RemoteMotion.rowAction) {
                                store.restoreDismissedInbox()
                            }
                        } label: {
                            Label("Restore Hidden (\(store.inboxDismissedRefs.count))", systemImage: "arrow.uturn.backward")
                        }
                    }
                }

                nodeScopeMenuSection
                hubSystemMenuSection
            } label: {
                Label("More", systemImage: "ellipsis")
            }
        }
    }

    @ToolbarContentBuilder
    private var tasksToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Section("Tasks") {
                    let archivedCount = store.archivedTasksForNode.count
                    Button {
                        tasksPath.append(.archived)
                    } label: {
                        Label(
                            archivedCount > 0 ? "Archived (\(archivedCount))" : "Archived",
                            systemImage: "archivebox"
                        )
                    }
                }

                nodeScopeMenuSection
                hubSystemMenuSection
            } label: {
                Label("More", systemImage: "ellipsis")
            }
        }
    }

    @ViewBuilder
    private var nodeScopeMenuSection: some View {
        Section("Nodes") {
            Picker("Node", selection: $store.selectedNode) {
                Label("All Nodes", systemImage: "square.grid.2x2").tag("all")
                ForEach(store.nodesSnapshot?.nodes ?? []) { node in
                    let statusText = node.online ? "\(node.activeCount) active" : "Offline"
                    Label("\(node.displayName) · \(statusText)", systemImage: nodeSymbol(for: node.displayName))
                        .tag(node.displayName)
                }
            }
        }
    }

    @ViewBuilder
    private var hubSystemMenuSection: some View {
        Section(connectionSummaryText) {
            Button {
                showCruise = true
            } label: {
                Label(
                    store.isCruiseActive ? "Proactive Cruise · Active" : "Proactive Cruise",
                    systemImage: "arrow.triangle.2.circlepath"
                )
            }

            Button {
                Task { await store.refreshNow() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }

            Button {
                showPairing = true
            } label: {
                Label("Hub Pairing", systemImage: "link")
            }

            if store.isDemoMode {
                Button(role: .destructive) {
                    store.unpair()
                } label: {
                    Label("Exit Demo Preview", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        }
    }

    // MARK: - Shared Row Context Menu & Status Banner

    @ViewBuilder
    private func taskContextMenuItems(for task: ObservedTask, tab: RemoteTab) -> some View {
        Button {
            store.markInboxRead(task)
            switch tab {
            case .inbox:
                inboxPath.append(NavigatedRemoteTask(task: task))
            case .tasks:
                tasksPath.append(.task(NavigatedRemoteTask(task: task)))
            }
        } label: {
            Label("Open Task", systemImage: "arrow.up.right.square")
        }

        let unread = store.isInboxUnread(task)
        Button {
            withAnimation(RemoteMotion.rowAction) {
                store.toggleInboxRead(task)
            }
        } label: {
            Label(
                unread ? "Mark as Handled" : "Mark as Unread",
                systemImage: unread ? "checkmark.circle" : "envelope.badge"
            )
        }

        if store.isArchived(task) {
            Button {
                withAnimation(RemoteMotion.rowAction) {
                    store.unarchiveTask(task)
                }
            } label: {
                Label("Restore from Archive", systemImage: "tray.and.arrow.up")
            }
        } else if task.canRemoteArchive {
            Button {
                withAnimation(RemoteMotion.rowAction) {
                    store.archiveTask(task)
                }
            } label: {
                Label("Archive Task", systemImage: "archivebox")
            }
        }

        Divider()

        Button {
            copyToPasteboard(task.taskRef)
        } label: {
            Label("Copy Task ID", systemImage: "doc.on.doc")
        }

        if task.remoteStatus.isLive {
            Divider()
            Button(role: .destructive) {
                pendingCancelTask = task
                showCancelConfirm = true
            } label: {
                Label("Cancel Task", systemImage: "stop.circle")
            }
        }
    }

    private var degradedConnectionRow: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(LoopPalette.warning)
                .frame(width: 7, height: 7)

            Text("Hub unreachable")
                .font(.subheadline.weight(.medium))

            Spacer()

            Button("Retry") {
                Task { await store.refreshNow() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(LoopPalette.warning)

            Button("Pair") {
                showPairing = true
            }
            .buttonStyle(.borderless)
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    // MARK: - Helpers

    private func copyToPasteboard(_ value: String) {
        #if os(iOS)
        UIPasteboard.general.string = value
        RemoteHaptics.lightImpact()
        #endif
    }

    // MARK: - Unpaired Onboarding View

    private var unpairedView: some View {
        VStack(spacing: 26) {
            LoopRemoteMark(size: 78, flat: false)

            Text("Loop")
                .font(.title.weight(.bold))
                .foregroundStyle(.primary)

            GlassEffectContainer(spacing: 12) {
                VStack(spacing: 12) {
                    Button {
                        showPairing = true
                    } label: {
                        Text("Pair P620 Hub")
                            .font(.body.weight(.semibold))
                            .frame(width: 210)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)

                    Button {
                        withAnimation(RemoteMotion.smooth) {
                            store.enterDemoMode()
                        }
                    } label: {
                        Text("Preview Demo")
                            .font(.subheadline.weight(.medium))
                            .frame(width: 210)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RemoteSemanticSurface.canvas.ignoresSafeArea())
    }

    private var connectionSummaryText: String {
        switch store.connectionState {
        case .connected:
            if let snap = store.nodesSnapshot {
                return "P620 Hub · \(snap.onlineCount)/\(snap.nodes.count) online"
            }
            return "P620 Hub · Connected"
        case .demo:
            return "Demo Preview · 3/3 online"
        case .connecting:
            return "Connecting…"
        case .degraded:
            return "Hub Offline"
        case .unpaired:
            return "Unpaired"
        }
    }

    private func nodeSymbol(for node: String) -> String {
        switch node {
        case "p620": return "server.rack"
        case "imac": return "desktopcomputer"
        case "air": return "laptopcomputer"
        default: return "cpu"
        }
    }
}

// MARK: - Dedicated Full-Page Archived Tasks View

private struct RemoteArchivedTasksView: View {
    @Bindable var store: RemoteHubStore
    let onSelectTask: (ObservedTask) -> Void

    var body: some View {
        let archived = store.archivedTasksForNode

        List {
            ForEach(archived) { task in
                Button {
                    onSelectTask(task)
                } label: {
                    LinearTaskRow(
                        task: task,
                        title: store.threadTitle(for: task),
                        isArchived: true
                    )
                }
                .tint(.primary)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                .listRowSeparator(.hidden)
                .listRowBackground(RemoteSemanticSurface.canvas)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button {
                        withAnimation(RemoteMotion.rowAction) {
                            store.unarchiveTask(task)
                        }
                    } label: {
                        Label("Restore", systemImage: "arrow.uturn.backward")
                    }
                    .tint(LoopPalette.accent)
                }
                .contextMenu {
                    Button {
                        onSelectTask(task)
                    } label: {
                        Label("Open Task", systemImage: "arrow.up.right.square")
                    }

                    Button {
                        withAnimation(RemoteMotion.rowAction) {
                            store.unarchiveTask(task)
                        }
                    } label: {
                        Label("Restore from Archive", systemImage: "tray.and.arrow.up")
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(RemoteSemanticSurface.canvas.ignoresSafeArea())
        .navigationTitle("Archived")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .overlay {
            if archived.isEmpty {
                ContentUnavailableView(
                    "No Archived Tasks",
                    systemImage: "archivebox",
                    description: Text("已归档的任务会集中保存在这里。")
                )
            }
        }
        .refreshable {
            await store.refreshNow()
        }
    }
}

// MARK: - Linear Row Views & Status Glyph

/// Crisp Linear-style status glyph.
struct LinearStatusGlyph: View {
    let status: RemoteTaskStatus
    var size: CGFloat = 15

    var body: some View {
        switch status {
        case .waitingInput, .blocked:
            ZStack {
                Circle()
                    .stroke(Color(red: 0.91, green: 0.45, blue: 0.16), lineWidth: 1.75)
                Image(systemName: "exclamationmark")
                    .font(.system(size: size * 0.55, weight: .bold))
                    .foregroundStyle(Color(red: 0.91, green: 0.45, blue: 0.16))
            }
            .frame(width: size, height: size)

        case .running:
            ZStack {
                Circle()
                    .stroke(Color(red: 0.89, green: 0.71, blue: 0.08), lineWidth: 1.75)
                Circle()
                    .trim(from: 0, to: 0.5)
                    .fill(Color(red: 0.89, green: 0.71, blue: 0.08))
                    .rotationEffect(.degrees(-90))
                    .padding(2.6)
            }
            .frame(width: size, height: size)

        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(Color(red: 0.37, green: 0.42, blue: 0.82))

        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(LoopPalette.error)

        case .cancelled, .unknown:
            Circle()
                .stroke(Color.secondary.opacity(0.45), lineWidth: 1.5)
                .frame(width: size, height: size)
        }
    }
}

/// Original clean 1-line Linear task row (`[StatusGlyph]  Title...          node`).
private struct LinearTaskRow: View {
    let task: ObservedTask
    let title: String
    var isArchived: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            LinearStatusGlyph(status: task.remoteStatus, size: 16)

            Text(title)
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(isArchived ? Color.secondary : Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            Text(task.normalizedNodeID)
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 12.5)
        .contentShape(Rectangle())
    }
}

/// Clean Linear `Inbox` row inside `.plain` `List` (no disclosure chevron).
private struct NativeInboxRowView: View {
    let task: ObservedTask
    let title: String
    let isUnread: Bool

    var body: some View {
        let status = task.remoteStatus
        let subtitle: String = {
            if status == .running, let pct = task.progressPercent, pct > 0 {
                return "\(status.label) · \(Int(pct.rounded()))%"
            }
            return status.label
        }()

        HStack(alignment: .center, spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                Circle()
                    .fill(isUnread ? Color(red: 0.11, green: 0.11, blue: 0.12) : Color.primary.opacity(0.08))
                    .frame(width: 38, height: 38)
                    .overlay(
                        Text(nodeMonogram(task.normalizedNodeID))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(isUnread ? Color.white : Color.primary.opacity(0.72))
                    )

                Circle()
                    .fill(RemoteSemanticSurface.canvas)
                    .frame(width: 16, height: 16)
                    .overlay(LinearStatusGlyph(status: status, size: 11))
                    .offset(x: 2, y: 2)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15.5, weight: isUnread ? .medium : .regular))
                    .foregroundStyle(isUnread ? Color.primary : Color.primary.opacity(0.62))
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Text(subtitle)
                        .monospacedDigit()
                        .lineLimit(1)
                    Text("·")
                    Text(RelativeTime.ago(since: task.remoteUpdatedDate))
                        .monospacedDigit()
                }
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            if isUnread {
                Circle()
                    .fill(Color(red: 0.30, green: 0.40, blue: 0.92))
                    .frame(width: 7, height: 7)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    private func nodeMonogram(_ node: String) -> String {
        switch node {
        case "p620": return "P6"
        case "imac": return "iM"
        case "air": return "AR"
        default: return String(node.prefix(2)).uppercased()
        }
    }
}

/// Minimalist Loop app mark — white Apple continuous squircle with bold `#0B0B0C` ring,
/// matching macOS `AppMark.swift`.
struct LoopRemoteMark: View {
    var size: CGFloat = 64
    var flat = false

    private var scale: CGFloat { size / 1024 }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 218 * scale, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color.white, Color(red: 0.968, green: 0.968, blue: 0.973)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 824 * scale, height: 824 * scale)
                .shadow(color: flat ? .clear : .black.opacity(0.14), radius: 18 * scale, x: 0, y: 12 * scale)

            RoundedRectangle(cornerRadius: 216.5 * scale, style: .continuous)
                .strokeBorder(Color.black.opacity(0.08), lineWidth: max(0.75, 3 * scale))
                .frame(width: 821 * scale, height: 821 * scale)

            Circle()
                .stroke(Color(red: 0.043, green: 0.043, blue: 0.047), lineWidth: 92 * scale)
                .frame(width: 472 * scale, height: 472 * scale)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - Standalone Liquid Glass Proactive Cruise Orb Button

/// Standalone circular Proactive Cruise button in the bottom dock:
/// - Larger bold ring (29x29pt, 3.8pt stroke) inside a 58x58pt Liquid Glass orb
/// - Tap to immediately toggle Proactive Cruise on/off
/// - Long-press (0.42s) to open detailed Cruise settings & proposals sheet
/// - When active, smoothly rotates a vibrant warm-orange AngularGradient ring with ambient glow
private struct RemoteCruiseOrbButton: View {
    let isActive: Bool
    let pendingProposalCount: Int
    let onToggle: () -> Void
    let onOpenSettings: () -> Void

    @State private var isPressing = false

    private static let orangeRingGradient = AngularGradient(
        gradient: Gradient(colors: [
            Color(red: 1.00, green: 0.71, blue: 0.15), // #FFB627
            Color(red: 1.00, green: 0.54, blue: 0.00), // #FF8A00
            Color(red: 1.00, green: 0.33, blue: 0.00), // #FF5500
            Color(red: 1.00, green: 0.20, blue: 0.00), // #FF3300
            Color(red: 1.00, green: 0.42, blue: 0.00), // #FF6B00
            Color(red: 1.00, green: 0.71, blue: 0.15)  // #FFB627 seamless loop
        ]),
        center: .center
    )

    var body: some View {
        TimelineView(.animation(paused: !isActive)) { timeline in
            let seconds = timeline.date.timeIntervalSinceReferenceDate
            let rotationDegrees = isActive ? (seconds * 160).truncatingRemainder(dividingBy: 360) : 0

            ZStack {
                if isActive {
                    Circle()
                        .stroke(Self.orangeRingGradient, lineWidth: 3.8)
                        .frame(width: 29, height: 29)
                        .rotationEffect(.degrees(rotationDegrees))
                        .shadow(
                            color: Color(red: 1.0, green: 0.42, blue: 0.0).opacity(0.48),
                            radius: 7,
                            x: 0,
                            y: 0
                        )
                        .transition(.opacity)
                } else {
                    Circle()
                        .stroke(Color.primary, lineWidth: 3.8)
                        .frame(width: 29, height: 29)
                        .transition(.opacity)
                }
            }
            .frame(width: 58, height: 58)
            .contentShape(Circle())
            .glassEffect(.regular.interactive(), in: .circle)
            .scaleEffect(isPressing ? 0.90 : 1.0)
            .animation(.spring(response: 0.24, dampingFraction: 0.72), value: isPressing)
            .animation(RemoteMotion.snappy, value: isActive)
        }
        .onTapGesture {
            onToggle()
        }
        .onLongPressGesture(minimumDuration: 0.42, pressing: { pressing in
            isPressing = pressing
        }) {
            onOpenSettings()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isActive ? "Proactive Cruise Active" : "Proactive Cruise")
        .accessibilityHint(
            pendingProposalCount > 0
                ? "Tap to toggle Proactive Cruise, long press for settings and \(pendingProposalCount) proposals"
                : "Tap to toggle Proactive Cruise, long press for settings"
        )
        .accessibilityAddTraits(.isButton)
    }
}
