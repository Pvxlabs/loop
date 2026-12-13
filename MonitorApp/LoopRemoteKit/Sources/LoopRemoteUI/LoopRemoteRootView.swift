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

/// Root navigation shell for `LoopRemote` (iOS), fusing Linear iOS precision with
/// Gemini iOS high-translucency Liquid Glass & dual-rim specular highlights:
/// - 120Hz native UIKit directional swipe engine (zero ScrollView conflict, zero cancel-tap bug, zero pill overflow)
/// - Full `/v1/archives` parity with Loop macOS + swipe-to-archive & long-press context actions on both Inbox & Tasks
/// - Unclipped Liquid Glass filter pills & elastic spring transitions.
public struct LoopRemoteRootView: View {
    private enum RemoteTab: String, CaseIterable {
        case inbox
        case tasks
        case nodes
    }

    @Bindable var store: RemoteHubStore
    @State private var activeTab: RemoteTab = .tasks
    @State private var navigatedTask: NavigatedRemoteTask?
    @State private var quickPaneTask: NavigatedRemoteTask?
    @State private var quickPaneSnapshot: RemotePaneSnapshot?
    @State private var isLoadingQuickPane = false
    @State private var pendingCancelTask: ObservedTask?
    @State private var showCancelConfirm = false

    @State private var showComposer = false
    @State private var composerDefaultNode = "auto"
    @State private var showPairing = false
    @State private var showHubMenu = false
    @State private var showTopMenu = false
    @Namespace private var tabNamespace
    @Namespace private var filterNamespace

    public init(store: RemoteHubStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                linearCanvasBackground.ignoresSafeArea()

                if !store.isPaired {
                    unpairedView
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                } else {
                    VStack(spacing: 0) {
                        topHeaderBar
                        if case .degraded = store.connectionState {
                            degradedConnectionPill
                                .padding(.horizontal, 20)
                                .padding(.bottom, 8)
                                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)).combined(with: .move(edge: .top)))
                        }
                        tabContent
                    }
                    .transition(.opacity)

                    // Unified tap-outside backdrop for any open Liquid Glass popover
                    if showHubMenu || showTopMenu {
                        Color.black.opacity(0.03)
                            .ignoresSafeArea()
                            .onTapGesture {
                                withAnimation(RemoteMotion.popover) {
                                    showHubMenu = false
                                    showTopMenu = false
                                }
                            }
                            .transition(.opacity)
                    }

                    // Top-right unified Liquid Glass popover
                    if showTopMenu {
                        VStack {
                            HStack {
                                Spacer()
                                topActionsPopover
                                    .padding(.trailing, 18)
                                    .padding(.top, 56)
                            }
                            Spacer()
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.88, anchor: .topTrailing)))
                    }

                    // Bottom dock + Hub switcher popover
                    VStack(alignment: .leading, spacing: 12) {
                        if showHubMenu {
                            floatingHubMenu
                                .padding(.horizontal, 18)
                                .transition(.opacity.combined(with: .scale(scale: 0.88, anchor: .bottomLeading)))
                        }
                        floatingBottomDock
                    }
                }
            }
            .animation(RemoteMotion.popover, value: store.isPaired)
            .navigationDestination(item: $navigatedTask) { target in
                RemoteTaskDetailView(store: store, initialTask: target.task)
                    .onAppear {
                        store.markInboxRead(target.task)
                    }
            }
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            .fullScreenCover(isPresented: $showComposer) {
                RemoteComposerSheet(store: store, defaultNode: composerDefaultNode)
            }
            #else
            .sheet(isPresented: $showComposer) {
                RemoteComposerSheet(store: store, defaultNode: composerDefaultNode)
            }
            #endif
            .sheet(isPresented: $showPairing) {
                RemotePairingSheet(store: store)
            }
            .sheet(item: $quickPaneTask) { target in
                quickPaneSheet(for: target.task)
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
    }

    // MARK: - Row Action Helpers

    private func openTaskDetail(_ task: ObservedTask) {
        store.markInboxRead(task)
        navigatedTask = NavigatedRemoteTask(task: task)
    }

    private func openQuickPane(_ task: ObservedTask) {
        quickPaneSnapshot = nil
        quickPaneTask = NavigatedRemoteTask(task: task)
        isLoadingQuickPane = true
        Task {
            defer { isLoadingQuickPane = false }
            quickPaneSnapshot = try? await store.fetchPane(taskRef: task.taskRef, lines: 120)
        }
    }

    private func requestCancelTask(_ task: ObservedTask) {
        pendingCancelTask = task
        showCancelConfirm = true
    }

    private func copyToPasteboard(_ value: String) {
        #if os(iOS)
        UIPasteboard.general.string = value
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    // MARK: - Top Header (Linear iOS Style — Liquid Glass Popover)

    private var topHeaderBar: some View {
        HStack(alignment: .center) {
            Text(headerTitle)
                .font(.system(size: 28, weight: .bold))
                .tracking(-0.4)
                .foregroundStyle(.primary)
                .contentTransition(.numericText())

            Spacer()

            Button {
                triggerLightHaptic()
                withAnimation(RemoteMotion.popover) {
                    showHubMenu = false
                    showTopMenu.toggle()
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(showTopMenu ? LoopPalette.accent : Color.primary)
                    .frame(width: 40, height: 40)
                    .background(LinearGlassCircle())
            }
            .buttonStyle(RemoteBouncyButtonStyle())
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var degradedConnectionPill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(LoopPalette.warning)
                .frame(width: 7, height: 7)

            Text("Hub unreachable")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                triggerLightHaptic()
                Task { await store.refreshNow() }
            } label: {
                Text("Retry")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(LoopPalette.warning)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(LoopPalette.warning.opacity(0.14)))
            }
            .buttonStyle(RemoteBouncyButtonStyle())

            Button {
                triggerLightHaptic()
                showPairing = true
            } label: {
                Text("Pair")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
            }
            .buttonStyle(RemoteBouncyButtonStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RemoteLiquidGlassSurface(
                shape: RoundedRectangle(cornerRadius: 14, style: .continuous),
                tintOpacity: 0.08,
                materialOpacity: 0.68,
                shadowRadius: 10,
                shadowY: 4
            )
        )
    }

    private var topActionsPopover: some View {
        RemoteGlassPopoverContainer(maxWidth: 262) {
            if activeTab == .inbox {
                RemotePopoverSectionHeader(title: "Inbox")

                RemotePopoverRow(
                    title: "Show read",
                    icon: "eye",
                    checked: store.showReadInInbox
                ) {
                    withAnimation(RemoteMotion.rowAction) {
                        store.showReadInInbox.toggle()
                    }
                }

                if store.inboxUnreadCount > 0 {
                    RemotePopoverRow(
                        title: "Mark all as read",
                        icon: "checkmark.circle",
                        trailingText: "\(store.inboxUnreadCount)"
                    ) {
                        withAnimation(RemoteMotion.rowAction) {
                            store.markAllInboxRead()
                            showTopMenu = false
                        }
                    }
                }

                if !store.inboxDismissedRefs.isEmpty {
                    RemotePopoverRow(
                        title: "Restore hidden",
                        icon: "arrow.uturn.backward",
                        trailingText: "\(store.inboxDismissedRefs.count)"
                    ) {
                        withAnimation(RemoteMotion.rowAction) {
                            store.restoreDismissedInbox()
                            showTopMenu = false
                        }
                    }
                }

                RemotePopoverDivider()
            } else if activeTab == .tasks {
                RemotePopoverSectionHeader(title: "Tasks")

                let archivedCount = store.archivedTasksForNode.count
                RemotePopoverRow(
                    title: "Show archived",
                    icon: "archivebox",
                    checked: store.showArchivedInTasks,
                    trailingText: archivedCount > 0 ? "\(archivedCount)" : nil
                ) {
                    withAnimation(RemoteMotion.rowAction) {
                        store.showArchivedInTasks.toggle()
                        showTopMenu = false
                    }
                }

                RemotePopoverDivider()
            }

            RemotePopoverSectionHeader(title: connectionSummaryText)

            RemotePopoverRow(title: "Refresh", icon: "arrow.clockwise") {
                withAnimation(RemoteMotion.popover) { showTopMenu = false }
                Task { await store.refreshNow() }
            }

            RemotePopoverRow(title: "Hub Pairing", icon: "link") {
                withAnimation(RemoteMotion.popover) {
                    showTopMenu = false
                    showPairing = true
                }
            }

            RemotePopoverDivider()
            RemotePopoverSectionHeader(title: "Filter Node")

            RemotePopoverRow(
                title: "All Nodes",
                icon: "square.grid.2x2",
                active: store.selectedNode == "all",
                checked: store.selectedNode == "all"
            ) {
                withAnimation(RemoteMotion.switchTab) {
                    store.selectedNode = "all"
                    showTopMenu = false
                }
            }

            ForEach(store.nodesSnapshot?.nodes ?? []) { node in
                RemotePopoverRow(
                    title: node.displayName,
                    icon: nodeSymbol(for: node.displayName),
                    active: store.selectedNode == node.displayName,
                    checked: store.selectedNode == node.displayName,
                    trailingText: node.activeCount > 0 ? "\(node.activeCount)" : nil
                ) {
                    withAnimation(RemoteMotion.switchTab) {
                        store.selectedNode = node.displayName
                        showTopMenu = false
                    }
                }
            }

            if store.isDemoMode {
                RemotePopoverDivider()
                RemotePopoverRow(
                    title: "Exit Demo Preview",
                    icon: "rectangle.portrait.and.arrow.right",
                    destructive: true
                ) {
                    withAnimation(RemoteMotion.popover) {
                        showTopMenu = false
                        store.unpair()
                    }
                }
            }
        }
    }

    private var headerTitle: String {
        switch activeTab {
        case .inbox: return "Inbox"
        case .tasks: return "Tasks"
        case .nodes: return "Nodes"
        }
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

    // MARK: - Tab Content

    @ViewBuilder
    private var tabContent: some View {
        switch activeTab {
        case .inbox:
            inboxView
        case .tasks:
            tasksView
        case .nodes:
            nodesView
        }
    }

    // MARK: - Inbox Tab (120Hz Native UIKit Swipe + Long-Press Context Actions)

    private var inboxView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                let items = store.inboxTasks
                if items.isEmpty {
                    emptyState(store.showReadInInbox ? "All clear" : "No unread items")
                } else {
                    ForEach(items) { task in
                        let unread = store.isInboxUnread(task)
                        let canArchive = task.canRemoteArchive
                        LinearSwipeableRow(
                            leadingAction: SwipeRowAction(
                                title: unread ? "Read" : "Unread",
                                icon: unread ? "tray.and.arrow.down" : "tray.and.arrow.down.fill",
                                tint: Color(red: 0.30, green: 0.40, blue: 0.92),
                                removesRow: !store.showReadInInbox && unread
                            ) {
                                withAnimation(RemoteMotion.rowAction) {
                                    store.toggleInboxRead(task)
                                }
                            },
                            trailingAction: SwipeRowAction(
                                title: canArchive ? "Archive" : "Hide",
                                icon: canArchive ? "archivebox.fill" : "eye.slash.fill",
                                tint: Color(red: 0.90, green: 0.31, blue: 0.31),
                                removesRow: true
                            ) {
                                withAnimation(RemoteMotion.rowAction) {
                                    store.dismissFromInbox(task)
                                }
                            },
                            contextActions: buildContextActions(for: task),
                            onTap: {
                                openTaskDetail(task)
                            }
                        ) {
                            LinearInboxRow(task: task, isUnread: unread)
                        }
                    }
                }
                Spacer().frame(height: 112)
            }
        }
        .refreshable {
            await store.refreshNow()
        }
    }

    // MARK: - Tasks Tab (Synced Archives + Swipe-to-Archive + Long-Press + Unclipped Glass Pills)

    private var tasksView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                nodeFilterStrip
                    .padding(.top, 2)
                    .padding(.bottom, 10)

                if !store.attentionTasks.isEmpty {
                    linearSectionHeader("Needs Input", defaultNode: activeDefaultNode)
                    ForEach(store.attentionTasks) { task in
                        taskSwipeRow(for: task)
                    }
                    sectionDivider
                }

                if !store.liveTasks.isEmpty {
                    linearSectionHeader("In Progress", defaultNode: activeDefaultNode)
                    ForEach(store.liveTasks) { task in
                        taskSwipeRow(for: task)
                    }
                    sectionDivider
                }

                linearSectionHeader("Completed", defaultNode: activeDefaultNode)
                if store.completedTasks.isEmpty {
                    emptyState("No unarchived completed tasks")
                } else {
                    ForEach(store.completedTasks.prefix(40)) { task in
                        taskSwipeRow(for: task)
                    }
                }

                if store.showArchivedInTasks {
                    let archivedList = store.archivedTasksForNode
                    if !archivedList.isEmpty {
                        sectionDivider
                        HStack {
                            Text("Archived · \(archivedList.count)")
                                .font(.system(size: 14, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 10)
                        .padding(.bottom, 6)

                        ForEach(archivedList.prefix(40)) { task in
                            taskSwipeRow(for: task, isArchivedSection: true)
                        }
                    }
                }

                Spacer().frame(height: 112)
            }
        }
        .refreshable {
            await store.refreshNow()
        }
    }

    private func taskSwipeRow(for task: ObservedTask, isArchivedSection: Bool = false) -> some View {
        let unread = store.isInboxUnread(task)
        let leading = SwipeRowAction(
            title: unread ? "Read" : "Unread",
            icon: unread ? "tray.and.arrow.down" : "tray.and.arrow.down.fill",
            tint: Color(red: 0.30, green: 0.40, blue: 0.92),
            removesRow: false
        ) {
            withAnimation(RemoteMotion.rowAction) {
                store.toggleInboxRead(task)
            }
        }

        let trailing: SwipeRowAction = {
            if isArchivedSection || store.isArchived(task) {
                return SwipeRowAction(
                    title: "Restore",
                    icon: "tray.and.arrow.up.fill",
                    tint: Color(red: 0.30, green: 0.40, blue: 0.92),
                    removesRow: true
                ) {
                    withAnimation(RemoteMotion.rowAction) {
                        store.unarchiveTask(task)
                    }
                }
            } else if task.canRemoteArchive {
                return SwipeRowAction(
                    title: "Archive",
                    icon: "archivebox.fill",
                    tint: Color(red: 0.90, green: 0.31, blue: 0.31),
                    removesRow: true
                ) {
                    withAnimation(RemoteMotion.rowAction) {
                        store.archiveTask(task)
                    }
                }
            } else {
                return SwipeRowAction(
                    title: "Terminal",
                    icon: "terminal.fill",
                    tint: Color(red: 0.24, green: 0.27, blue: 0.34),
                    removesRow: false
                ) {
                    openQuickPane(task)
                }
            }
        }()

        return LinearSwipeableRow(
            leadingAction: leading,
            trailingAction: trailing,
            contextActions: buildContextActions(for: task),
            onTap: {
                openTaskDetail(task)
            }
        ) {
            LinearTaskRow(task: task, isArchived: isArchivedSection)
        }
    }

    private func buildContextActions(for task: ObservedTask) -> [RowContextAction] {
        var actions: [RowContextAction] = []

        actions.append(RowContextAction(title: "Open Task", systemImage: "arrow.up.right.square") {
            openTaskDetail(task)
        })

        actions.append(RowContextAction(title: "Peek Terminal", systemImage: "terminal") {
            openQuickPane(task)
        })

        let unread = store.isInboxUnread(task)
        actions.append(RowContextAction(
            title: unread ? "Mark as Read" : "Mark as Unread",
            systemImage: unread ? "envelope.open" : "envelope.badge"
        ) {
            withAnimation(RemoteMotion.rowAction) {
                store.toggleInboxRead(task)
            }
        })

        if store.isArchived(task) {
            actions.append(RowContextAction(title: "Restore from Archive", systemImage: "tray.and.arrow.up") {
                withAnimation(RemoteMotion.rowAction) {
                    store.unarchiveTask(task)
                }
            })
        } else if task.canRemoteArchive {
            actions.append(RowContextAction(title: "Archive Task", systemImage: "archivebox") {
                withAnimation(RemoteMotion.rowAction) {
                    store.archiveTask(task)
                }
            })
        }

        actions.append(RowContextAction(title: "Copy Task ID", systemImage: "doc.on.doc") {
            copyToPasteboard(task.taskRef)
        })

        if let attach = task.attachNewCommand ?? task.attachCommand ?? task.tmuxSession.map({ "tmux new -As \($0)" }),
           !attach.isEmpty {
            actions.append(RowContextAction(title: "Copy tmux Command", systemImage: "apple.terminal") {
                copyToPasteboard(attach)
            })
        }

        if task.remoteStatus.isLive {
            actions.append(RowContextAction(title: "Cancel Task", systemImage: "stop.circle", destructive: true) {
                requestCancelTask(task)
            })
        }

        return actions
    }

    private var activeDefaultNode: String {
        store.selectedNode == "all" ? "auto" : store.selectedNode
    }

    /// Unclipped horizontal filter strip — `.scrollClipDisabled()` + inside horizontal padding
    /// prevents the `All` Liquid Glass capsule shadow from ever clipping into a gray box.
    private var nodeFilterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                filterTab(id: "all", label: "All")
                ForEach(store.nodesSnapshot?.nodes ?? []) { node in
                    filterTab(id: node.displayName, label: node.displayName)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 6)
        }
        .scrollClipDisabled()
    }

    private func filterTab(id: String, label: String) -> some View {
        let selected = store.selectedNode == id
        return Button {
            triggerLightHaptic()
            withAnimation(RemoteMotion.switchTab) {
                store.selectedNode = id
            }
        } label: {
            HStack(spacing: 8) {
                Text(label)
                    .font(.system(size: 15, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)

                if selected {
                    Rectangle()
                        .fill(Color.primary.opacity(0.14))
                        .frame(width: 0.75, height: 12)
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                }
            }
            .padding(.horizontal, selected ? 14 : 7)
            .padding(.vertical, 7.5)
            .background {
                if selected {
                    RemoteLiquidGlassSurface(
                        shape: Capsule(),
                        tintOpacity: 0.05,
                        materialOpacity: 0.62,
                        shadowRadius: 10,
                        shadowY: 4
                    )
                    .matchedGeometryEffect(id: "activeFilterPill", in: filterNamespace)
                }
            }
        }
        .buttonStyle(RemoteBouncyButtonStyle(pressedScale: 0.95))
    }

    private func linearSectionHeader(_ title: String, defaultNode: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                triggerLightHaptic()
                composerDefaultNode = defaultNode
                showComposer = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(RemoteBouncyButtonStyle())
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var sectionDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.07))
            .frame(height: 0.5)
            .padding(.top, 10)
            .padding(.bottom, 4)
    }

    // MARK: - Nodes Tab

    private var nodesView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(store.nodesSnapshot?.nodes ?? []) { node in
                    Button {
                        triggerLightHaptic()
                        withAnimation(RemoteMotion.switchTab) {
                            store.selectedNode = node.displayName
                            activeTab = .tasks
                        }
                    } label: {
                        HStack(spacing: 14) {
                            ZStack(alignment: .bottomTrailing) {
                                Circle()
                                    .fill(Color.primary.opacity(0.06))
                                    .frame(width: 38, height: 38)
                                    .overlay(
                                        Image(systemName: nodeSymbol(for: node.displayName))
                                            .font(.system(size: 15, weight: .medium))
                                            .foregroundStyle(.primary)
                                    )
                                Circle()
                                    .fill(node.online ? LoopPalette.success : LoopPalette.unknown)
                                    .frame(width: 10, height: 10)
                                    .overlay(Circle().stroke(linearCanvasBackground, lineWidth: 2))
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                Text(node.displayName)
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(.primary)
                                Text(node.online ? "\(node.activeCount) active · \(node.queuedCount) queued" : (node.error ?? "Offline"))
                                    .font(.system(size: 13.5))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            if node.activeCount > 0 {
                                Text("\(node.activeCount)")
                                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(Color.primary.opacity(0.05)))
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 13)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RemoteBouncyButtonStyle(pressedScale: 0.98))

                    Rectangle()
                        .fill(Color.primary.opacity(0.05))
                        .frame(height: 0.5)
                        .padding(.leading, 72)
                }

                Spacer().frame(height: 112)
            }
        }
        .refreshable {
            await store.refreshNow()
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

    // MARK: - Floating Bottom High-Clarity Liquid Glass Dock + `+` Orb

    private var floatingBottomDock: some View {
        HStack(spacing: 12) {
            HStack(spacing: 2) {
                dockTabButton(tab: .inbox, systemImage: "tray", badge: store.inboxUnreadCount)
                dockTabButton(tab: .nodes, systemImage: "point.3.connected.trianglepath.dotted", badge: 0)
                dockTabButton(tab: .tasks, systemImage: "viewfinder", badge: 0)

                Button {
                    triggerLightHaptic()
                    withAnimation(RemoteMotion.popover) {
                        showTopMenu = false
                        showHubMenu.toggle()
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(showHubMenu ? LoopPalette.accent : Color.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .contentShape(Capsule())
                }
                .buttonStyle(RemoteBouncyButtonStyle(pressedScale: 0.90))
            }
            .padding(.horizontal, 6)
            .frame(height: 58)
            .background(
                RemoteLiquidGlassSurface(
                    shape: Capsule(),
                    tintOpacity: 0.04,
                    materialOpacity: 0.58,
                    shadowRadius: 20,
                    shadowY: 8
                )
            )

            Button {
                triggerLightHaptic()
                withAnimation(RemoteMotion.popover) {
                    showHubMenu = false
                    showTopMenu = false
                }
                composerDefaultNode = activeDefaultNode
                showComposer = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 21, weight: .regular))
                    .foregroundStyle(.primary)
                    .frame(width: 58, height: 58)
                    .background(LinearGlassCircle())
            }
            .buttonStyle(RemoteBouncyButtonStyle(pressedScale: 0.90))
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private func dockTabButton(tab: RemoteTab, systemImage: String, badge: Int) -> some View {
        let selected = activeTab == tab
        return Button {
            triggerLightHaptic()
            withAnimation(RemoteMotion.switchTab) {
                activeTab = tab
                showHubMenu = false
                showTopMenu = false
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: selected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background {
                        if selected {
                            Capsule()
                                .fill(Color.primary.opacity(0.075))
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            LinearGradient(
                                                colors: [
                                                    Color.white.opacity(0.85),
                                                    Color(red: 0.44, green: 0.54, blue: 0.96).opacity(0.25),
                                                    Color.white.opacity(0.45),
                                                ],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            ),
                                            lineWidth: 0.85
                                        )
                                )
                                .matchedGeometryEffect(id: "dockActiveTab", in: tabNamespace)
                        }
                    }

                if badge > 0 {
                    Circle()
                        .fill(LoopPalette.warning)
                        .frame(width: 7, height: 7)
                        .offset(x: -16, y: 10)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(RemoteBouncyButtonStyle(pressedScale: 0.91))
    }

    // MARK: - Floating Hub Switcher Popover

    private var floatingHubMenu: some View {
        RemoteGlassPopoverContainer(maxWidth: 270) {
            HStack(spacing: 10) {
                LoopRemoteMark(size: 26, flat: true)
                Text(store.isDemoMode ? "Loop Demo" : "Pvxlabs Hub")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Circle()
                    .fill(store.isDemoMode ? LoopPalette.accent : LoopPalette.success)
                    .frame(width: 8, height: 8)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            RemotePopoverDivider()

            RemotePopoverRow(title: "Inbox", icon: "tray", active: activeTab == .inbox) {
                withAnimation(RemoteMotion.switchTab) {
                    activeTab = .inbox
                    showHubMenu = false
                }
            }
            RemotePopoverRow(title: "Tasks", icon: "viewfinder", active: activeTab == .tasks) {
                withAnimation(RemoteMotion.switchTab) {
                    activeTab = .tasks
                    showHubMenu = false
                }
            }
            RemotePopoverRow(title: "Nodes", icon: "point.3.connected.trianglepath.dotted", active: activeTab == .nodes) {
                withAnimation(RemoteMotion.switchTab) {
                    activeTab = .nodes
                    showHubMenu = false
                }
            }

            RemotePopoverDivider()

            RemotePopoverRow(title: "Hub Pairing", icon: "link") {
                withAnimation(RemoteMotion.popover) {
                    showHubMenu = false
                    showPairing = true
                }
            }
            RemotePopoverRow(title: "Refresh All Nodes", icon: "arrow.clockwise") {
                withAnimation(RemoteMotion.popover) { showHubMenu = false }
                Task { await store.refreshNow() }
            }
            if store.isDemoMode {
                RemotePopoverRow(
                    title: "Exit Demo Preview",
                    icon: "rectangle.portrait.and.arrow.right",
                    destructive: true
                ) {
                    withAnimation(RemoteMotion.popover) {
                        showHubMenu = false
                        store.unpair()
                    }
                }
            }
        }
    }

    // MARK: - Quick Terminal Pane Sheet

    private func quickPaneSheet(for task: ObservedTask) -> some View {
        NavigationStack {
            Group {
                if isLoadingQuickPane && quickPaneSnapshot == nil {
                    ProgressView()
                } else {
                    ScrollView([.vertical, .horizontal]) {
                        Text(quickPaneSnapshot?.captured ?? "No pane output")
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(.primary.opacity(0.9))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                    .background(linearCanvasBackground)
                }
            }
            .navigationTitle("\(task.normalizedNodeID) · Terminal")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { quickPaneTask = nil }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        openQuickPane(task)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
    }

    // MARK: - Unpaired View

    private var unpairedView: some View {
        VStack(spacing: 24) {
            LoopRemoteMark(size: 76, flat: false)

            Text("Loop")
                .font(.system(size: 24, weight: .bold))
                .tracking(-0.3)
                .foregroundStyle(.primary)

            VStack(spacing: 10) {
                Button {
                    triggerLightHaptic()
                    showPairing = true
                } label: {
                    Text("Pair P620 Hub")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 220)
                        .padding(.vertical, 12)
                        .background(Capsule().fill(Color(red: 0.08, green: 0.08, blue: 0.09)))
                }
                .buttonStyle(RemoteBouncyButtonStyle())

                Button {
                    triggerLightHaptic()
                    withAnimation(RemoteMotion.popover) {
                        store.enterDemoMode()
                    }
                } label: {
                    Text("Preview Demo")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 220)
                        .padding(.vertical, 10)
                }
                .buttonStyle(RemoteBouncyButtonStyle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptyState(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 15))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 44)
    }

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
}

// MARK: - Reusable Linear + Gemini iOS Visual Primitives

/// Floating high-translucency Liquid Glass circular orb (`<`, `...`, `+`).
struct LinearGlassCircle: View {
    var body: some View {
        RemoteLiquidGlassSurface(
            shape: Circle(),
            tintOpacity: 0.04,
            materialOpacity: 0.58,
            shadowRadius: 15,
            shadowY: 6
        )
    }
}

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

/// Ultra-clean 1-line Linear task row (`10pt` inner horizontal padding inside the `10pt` outer swipe stage = `20pt` total).
private struct LinearTaskRow: View {
    let task: ObservedTask
    var isArchived: Bool = false

    var body: some View {
        let status = task.remoteStatus
        HStack(spacing: 10) {
            LinearStatusGlyph(status: status, size: 16)

            Text(task.remoteDisplayTitle)
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(isArchived ? Color.secondary : Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            Text(task.normalizedNodeID)
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12.5)
        .contentShape(Rectangle())
    }
}

// MARK: - 120Hz Native UIKit Directional Swipe + Long-Press Row Engine

struct SwipeRowAction {
    let title: String
    let icon: String
    let tint: Color
    let removesRow: Bool
    let handler: () -> Void
}

struct RowContextAction {
    let title: String
    let systemImage: String
    var destructive: Bool = false
    let handler: () -> Void
}

/// Linear iOS-grade bidirectional swipeable & long-pressable row shared across `Inbox` and `Tasks`:
/// - Uses a native UIKit horizontal `UIPanGestureRecognizer` (`abs(vx) > abs(vy) * 1.15`) so vertical
///   `UIScrollView` scrolling runs at 120Hz ProMotion with zero touch delay or conflict.
/// - `UITapGestureRecognizer` requires the horizontal pan recognizer to fail (`tap.require(toFail: pan)`),
///   so cancelling or releasing a swipe NEVER triggers row navigation!
/// - Entire active swipe stage is clipped inside `RoundedRectangle(cornerRadius: 22)` inset by `10pt`
///   with a 100% opaque foreground card, preventing any pill overflow or color bleed.
private struct LinearSwipeableRow<RowContent: View>: View {
    let leadingAction: SwipeRowAction?
    let trailingAction: SwipeRowAction?
    let contextActions: [RowContextAction]
    let onTap: () -> Void
    @ViewBuilder let content: () -> RowContent

    @State private var offset: CGFloat = 0
    @State private var armedDirection: Int = 0 // -1 = trailing, 0 = none, 1 = leading
    @State private var isPressedTap: Bool = false

    private let triggerThreshold: CGFloat = 80
    private let maxRubberBand: CGFloat = 124

    private var isSwiping: Bool { abs(offset) > 0.5 }
    private var rightArmed: Bool { offset >= triggerThreshold && leadingAction != nil }
    private var leftArmed: Bool { offset <= -triggerThreshold && trailingAction != nil }

    var body: some View {
        ZStack {
            if isSwiping {
                swipeBackdrop
            }

            content()
                .background(
                    RoundedRectangle(cornerRadius: isSwiping ? 22 : 0, style: .continuous)
                        .fill(isPressedTap && !isSwiping ? pressedRowFill : canvasBackground)
                )
                .offset(x: offset)
        }
        .clipShape(RoundedRectangle(cornerRadius: isSwiping ? 22 : 0, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.vertical, 1)
        #if os(iOS)
        .overlay(
            UIKitRowGestureOverlay(
                allowLeading: leadingAction != nil,
                allowTrailing: trailingAction != nil,
                contextActions: contextActions,
                onPressChanged: { pressing in
                    isPressedTap = pressing
                },
                onTap: {
                    guard abs(offset) < 1 else { return }
                    onTap()
                },
                onPanChanged: { dx in
                    handlePanChanged(dx)
                },
                onPanEnded: { dx, vx in
                    handlePanEnded(dx: dx, vx: vx)
                }
            )
            .padding(.horizontal, 10)
        )
        #else
        .onTapGesture { onTap() }
        #endif
    }

    @ViewBuilder
    private var swipeBackdrop: some View {
        let isRight = offset > 0
        let action = isRight ? leadingAction : trailingAction
        let armed = isRight ? rightArmed : leftArmed
        let fillColor = armed ? (action?.tint ?? Color.accentColor) : Color.primary.opacity(0.075)
        let fgColor: Color = armed ? .white : .secondary
        let revealProgress = min(1.0, abs(offset) / triggerThreshold)

        RoundedRectangle(cornerRadius: 22, style: .continuous)
            .fill(fillColor)
            .overlay {
                if let action {
                    HStack {
                        if isRight {
                            HStack(spacing: 7) {
                                Image(systemName: action.icon)
                                    .font(.system(size: 15, weight: .semibold))
                                Text(action.title)
                                    .font(.system(size: 14.5, weight: .medium))
                            }
                            .foregroundStyle(fgColor)
                            .padding(.leading, 18)
                            .scaleEffect(armed ? 1.03 : (0.94 + 0.06 * revealProgress))
                            .opacity(Double(min(1.0, revealProgress * 1.45)))

                            Spacer(minLength: 0)
                        } else {
                            Spacer(minLength: 0)

                            HStack(spacing: 7) {
                                Text(action.title)
                                    .font(.system(size: 14.5, weight: .medium))
                                Image(systemName: action.icon)
                                    .font(.system(size: 15, weight: .semibold))
                            }
                            .foregroundStyle(fgColor)
                            .padding(.trailing, 18)
                            .scaleEffect(armed ? 1.03 : (0.94 + 0.06 * revealProgress))
                            .opacity(Double(min(1.0, revealProgress * 1.45)))
                        }
                    }
                }
            }
            .animation(RemoteMotion.rowAction, value: armed)
    }

    private func handlePanChanged(_ rawDx: CGFloat) {
        var dx = rawDx
        if dx > 0 && leadingAction == nil { dx *= 0.16 }
        if dx < 0 && trailingAction == nil { dx *= 0.16 }

        let clamped: CGFloat
        if abs(dx) <= maxRubberBand {
            clamped = dx
        } else {
            let overflow = abs(dx) - maxRubberBand
            clamped = (dx > 0 ? 1 : -1) * (maxRubberBand + overflow * 0.22)
        }

        // Disable implicit animation during finger tracking so row follows thumb at 120Hz with 0ms lag
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            offset = clamped
        }

        let nextArmed: Int
        if clamped >= triggerThreshold && leadingAction != nil {
            nextArmed = 1
        } else if clamped <= -triggerThreshold && trailingAction != nil {
            nextArmed = -1
        } else {
            nextArmed = 0
        }

        if nextArmed != armedDirection {
            armedDirection = nextArmed
            if nextArmed != 0 {
                triggerMediumHaptic()
            } else {
                triggerLightHaptic()
            }
        }
    }

    private func handlePanEnded(dx: CGFloat, vx: CGFloat) {
        defer { armedDirection = 0 }

        // Velocity-assisted flick or displacement threshold
        let projectedRight = (offset >= triggerThreshold || (offset > 44 && vx > 620)) && leadingAction != nil
        let projectedLeft = (offset <= -triggerThreshold || (offset < -44 && vx < -620)) && trailingAction != nil

        if projectedRight, let action = leadingAction {
            if action.removesRow {
                withAnimation(RemoteMotion.rowAction) {
                    offset = 400
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                    offset = 0
                    action.handler()
                }
            } else {
                withAnimation(RemoteMotion.rowAction) {
                    offset = 0
                }
                action.handler()
            }
        } else if projectedLeft, let action = trailingAction {
            if action.removesRow {
                withAnimation(RemoteMotion.rowAction) {
                    offset = -400
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                    offset = 0
                    action.handler()
                }
            } else {
                withAnimation(RemoteMotion.rowAction) {
                    offset = 0
                }
                action.handler()
            }
        } else {
            // Cancelled swipe -> pure snap back to 0, ZERO navigation!
            withAnimation(RemoteMotion.rowAction) {
                offset = 0
            }
        }
    }

    private var canvasBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        LoopPalette.canvas
        #endif
    }

    private var pressedRowFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemBackground)
        #else
        LoopPalette.selection
        #endif
    }

    private func triggerLightHaptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    private func triggerMediumHaptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
    }
}

#if os(iOS)
/// Lightweight UIKit gesture & context-menu bridge that coexists seamlessly with SwiftUI `ScrollView`:
/// - `UIPanGestureRecognizer` fails on frame 0 for vertical scrolls (`abs(vx) <= abs(vy) * 1.15`),
///   giving `UIScrollView` native 120Hz scrolling without delay.
/// - `UITapGestureRecognizer` requires `panGesture` to fail, making accidental tap-on-swipe-cancel impossible.
/// - `UIContextMenuInteraction` provides native haptic long-press action menus on every row.
private struct UIKitRowGestureOverlay: UIViewRepresentable {
    let allowLeading: Bool
    let allowTrailing: Bool
    let contextActions: [RowContextAction]
    let onPressChanged: (Bool) -> Void
    let onTap: () -> Void
    let onPanChanged: (CGFloat) -> Void
    let onPanEnded: (CGFloat, CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> TouchPassthroughGestureView {
        let view = TouchPassthroughGestureView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.coordinator = context.coordinator

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = context.coordinator
        pan.cancelsTouchesInView = true
        view.addGestureRecognizer(pan)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.delegate = context.coordinator
        tap.require(toFail: pan)
        view.addGestureRecognizer(tap)

        let menuInteraction = UIContextMenuInteraction(delegate: context.coordinator)
        view.addInteraction(menuInteraction)

        context.coordinator.panGesture = pan
        context.coordinator.tapGesture = tap
        return view
    }

    func updateUIView(_ uiView: TouchPassthroughGestureView, context: Context) {
        context.coordinator.parent = self
    }

    final class TouchPassthroughGestureView: UIView {
        weak var coordinator: Coordinator?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesBegan(touches, with: event)
            coordinator?.parent.onPressChanged(true)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesEnded(touches, with: event)
            coordinator?.parent.onPressChanged(false)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesCancelled(touches, with: event)
            coordinator?.parent.onPressChanged(false)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate {
        var parent: UIKitRowGestureOverlay
        weak var panGesture: UIPanGestureRecognizer?
        weak var tapGesture: UITapGestureRecognizer?
        private var isPanningHorizontally = false

        init(parent: UIKitRowGestureOverlay) {
            self.parent = parent
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === panGesture, let pan = panGesture {
                let v = pan.velocity(in: pan.view)
                return abs(v.x) > abs(v.y) * 1.15
            }
            if gestureRecognizer === tapGesture {
                return !isPanningHorizontally
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Once our horizontal pan begins, prevent UIScrollView from scrolling vertically simultaneously
            if gestureRecognizer === panGesture {
                return false
            }
            return false
        }

        @objc func handlePan(_ pan: UIPanGestureRecognizer) {
            let dx = pan.translation(in: pan.view).x
            let vx = pan.velocity(in: pan.view).x

            switch pan.state {
            case .began:
                isPanningHorizontally = true
                parent.onPressChanged(false)
                parent.onPanChanged(dx)
            case .changed:
                parent.onPanChanged(dx)
            case .ended, .cancelled, .failed:
                parent.onPanEnded(dx, vx)
                DispatchQueue.main.async { [weak self] in
                    self?.isPanningHorizontally = false
                }
            default:
                break
            }
        }

        @objc func handleTap(_ tap: UITapGestureRecognizer) {
            guard tap.state == .ended, !isPanningHorizontally else { return }
            parent.onPressChanged(false)
            parent.onTap()
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            guard !isPanningHorizontally, !parent.contextActions.isEmpty else { return nil }
            parent.onPressChanged(false)
            let actions = parent.contextActions
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
                let uiActions = actions.map { item in
                    UIAction(
                        title: item.title,
                        image: UIImage(systemName: item.systemImage),
                        attributes: item.destructive ? [.destructive] : []
                    ) { _ in
                        item.handler()
                    }
                }
                return UIMenu(title: "", children: uiActions)
            }
        }
    }
}
#endif

/// Linear Inbox row — circular node emblem with overlaid status badge + concise status & time subtitle.
private struct LinearInboxRow: View {
    let task: ObservedTask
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
                    .fill(badgeBackground)
                    .frame(width: 16, height: 16)
                    .overlay(LinearStatusGlyph(status: status, size: 11))
                    .offset(x: 2, y: 2)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(task.remoteDisplayTitle)
                    .font(.system(size: 15.5, weight: isUnread ? .medium : .regular))
                    .foregroundStyle(isUnread ? Color.primary : Color.primary.opacity(0.62))
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Text(subtitle)
                        .lineLimit(1)
                    Text("·")
                    Text(RelativeTime.ago(since: task.remoteUpdatedDate))
                        .monospacedDigit()
                }
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            if isUnread {
                Circle()
                    .fill(Color(red: 0.30, green: 0.40, blue: 0.92))
                    .frame(width: 7, height: 7)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private var badgeBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        LoopPalette.canvas
        #endif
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
