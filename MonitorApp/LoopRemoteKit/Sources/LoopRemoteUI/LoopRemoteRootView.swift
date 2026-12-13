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

/// Pure native iOS 26 / 27 root shell for `LoopRemote`:
/// - System `TabView` (`Tab`) with native GPU Liquid Glass tab bar, thumb-drag scrubbing, and `.tabBarMinimizeBehavior(.onScrollDown)`
/// - Independent per-tab `NavigationStack` preserving scroll position, large-title collapse, and 120Hz interactive edge-swipe back
/// - System `.toolbar` + `ToolbarSpacer` + morphing Liquid Glass `Menu` (zero fake popover backdrops)
/// - System `List` on `Inbox` with native `.swipeActions` + `.contextMenu` (zero custom pan gesture conflicts)
/// - System `List` (`.insetGrouped`) on `Tasks` with native Liquid Glass segmented node filter, **no horizontal swipe**, and rich `.contextMenu` long-press actions.
public struct LoopRemoteRootView: View {
    private enum RemoteTab: String, Hashable {
        case inbox
        case tasks
        case nodes
    }

    @Bindable var store: RemoteHubStore
    @State private var activeTab: RemoteTab = .tasks
    @State private var inboxPath: [NavigatedRemoteTask] = []
    @State private var tasksPath: [NavigatedRemoteTask] = []

    @State private var quickPaneTask: NavigatedRemoteTask?
    @State private var quickPaneSnapshot: RemotePaneSnapshot?
    @State private var isLoadingQuickPane = false
    @State private var pendingCancelTask: ObservedTask?
    @State private var showCancelConfirm = false

    @State private var showComposer = false
    @State private var composerDefaultNode = "auto"
    @State private var showPairing = false

    public init(store: RemoteHubStore) {
        self.store = store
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
            RemoteComposerSheet(store: store, defaultNode: composerDefaultNode)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showPairing) {
            RemotePairingSheet(store: store)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $quickPaneTask) { target in
            quickPaneSheet(for: target.task)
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

    // MARK: - Native iOS 27 Liquid Glass TabView

    private var pairedTabView: some View {
        TabView(selection: $activeTab) {
            Tab("Inbox", systemImage: "tray", value: RemoteTab.inbox) {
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
            }
            .badge(store.inboxUnreadCount)

            Tab("Tasks", systemImage: "checklist", value: RemoteTab.tasks) {
                NavigationStack(path: $tasksPath) {
                    tasksListView
                        .navigationTitle("Tasks")
                        #if os(iOS)
                        .navigationBarTitleDisplayMode(.large)
                        #endif
                        .toolbar { tasksToolbar }
                        .navigationDestination(for: NavigatedRemoteTask.self) { target in
                            RemoteTaskDetailView(store: store, initialTask: target.task)
                                .onAppear {
                                    store.markInboxRead(target.task)
                                }
                        }
                }
            }

            Tab("Nodes", systemImage: "server.rack", value: RemoteTab.nodes) {
                NavigationStack {
                    nodesListView
                        .navigationTitle("Nodes")
                        #if os(iOS)
                        .navigationBarTitleDisplayMode(.large)
                        #endif
                        .toolbar { nodesToolbar }
                }
            }
        }
        #if os(iOS)
        .tabBarMinimizeBehavior(.onScrollDown)
        #endif
    }

    // MARK: - Inbox Tab (Native UIKit List + Native Swipe Actions + Context Menu)

    private var inboxListView: some View {
        let items = store.inboxTasks
        return List {
            if case .degraded = store.connectionState {
                degradedConnectionRow
            }

            ForEach(items) { task in
                let unread = store.isInboxUnread(task)
                let canArchive = task.canRemoteArchive

                NavigationLink(value: NavigatedRemoteTask(task: task)) {
                    NativeInboxRowView(task: task, isUnread: unread)
                }
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    Button {
                        withAnimation(RemoteMotion.rowAction) {
                            store.toggleInboxRead(task)
                        }
                    } label: {
                        Label(
                            unread ? "Read" : "Unread",
                            systemImage: unread ? "envelope.open.fill" : "envelope.badge.fill"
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
                    taskContextMenuItems(for: task)
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if items.isEmpty {
                ContentUnavailableView(
                    store.showReadInInbox ? "Inbox Clear" : "No Unread Updates",
                    systemImage: "tray",
                    description: Text(store.showReadInInbox ? "All recent task updates are archived." : "Swipe down to refresh or enable Show Read in the menu.")
                )
            }
        }
        .refreshable {
            await store.refreshNow()
        }
    }

    // MARK: - Tasks Tab (Native Inset-Grouped List + Segmented Liquid Glass Filter + Long-Press Context Menu Only)

    private var tasksListView: some View {
        let attention = store.attentionTasks
        let live = store.liveTasks
        let completed = Array(store.completedTasks.prefix(40))
        let archived = store.showArchivedInTasks ? Array(store.archivedTasksForNode.prefix(40)) : []
        let allEmpty = attention.isEmpty && live.isEmpty && completed.isEmpty && archived.isEmpty

        return List {
            if case .degraded = store.connectionState {
                Section {
                    degradedConnectionRow
                }
            }

            Section {
                Picker("Node", selection: $store.selectedNode) {
                    Text("All").tag("all")
                    ForEach(store.nodesSnapshot?.nodes ?? []) { node in
                        Text(node.displayName).tag(node.displayName)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            if !attention.isEmpty {
                Section("Needs Input") {
                    ForEach(attention) { task in
                        taskNavigationRow(for: task, isArchived: false)
                    }
                }
            }

            if !live.isEmpty {
                Section("In Progress") {
                    ForEach(live) { task in
                        taskNavigationRow(for: task, isArchived: false)
                    }
                }
            }

            if !completed.isEmpty {
                Section("Completed") {
                    ForEach(completed) { task in
                        taskNavigationRow(for: task, isArchived: false)
                    }
                }
            }

            if !archived.isEmpty {
                Section("Archived · \(store.archivedTasksForNode.count)") {
                    ForEach(archived) { task in
                        taskNavigationRow(for: task, isArchived: true)
                    }
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .overlay {
            if allEmpty {
                ContentUnavailableView(
                    "No Tasks",
                    systemImage: "checklist",
                    description: Text(store.selectedNode == "all" ? "Tap + to dispatch a new task." : "No active or unarchived tasks on \(store.selectedNode).")
                )
            }
        }
        .refreshable {
            await store.refreshNow()
        }
    }

    /// Tasks row: tap navigates cleanly, long-press exposes full `.contextMenu` actions,
    /// and horizontal swipe is intentionally omitted per operator workflow preference.
    private func taskNavigationRow(for task: ObservedTask, isArchived: Bool) -> some View {
        NavigationLink(value: NavigatedRemoteTask(task: task)) {
            NativeTaskRowView(
                task: task,
                showNodeBadge: store.selectedNode == "all",
                isArchived: isArchived
            )
        }
        .contextMenu {
            taskContextMenuItems(for: task)
        }
    }

    // MARK: - Nodes Tab (Native Inset-Grouped List)

    private var nodesListView: some View {
        List {
            if case .degraded = store.connectionState {
                Section {
                    degradedConnectionRow
                }
            }

            Section("Cluster Nodes") {
                ForEach(store.nodesSnapshot?.nodes ?? []) { node in
                    Button {
                        RemoteHaptics.lightImpact()
                        store.selectedNode = node.displayName
                        activeTab = .tasks
                    } label: {
                        HStack(spacing: 14) {
                            ZStack(alignment: .bottomTrailing) {
                                Image(systemName: nodeSymbol(for: node.displayName))
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .frame(width: 36, height: 36)
                                    .background(Circle().fill(RemoteSemanticSurface.subtleFill))

                                Circle()
                                    .fill(node.online ? LoopPalette.success : LoopPalette.unknown)
                                    .frame(width: 10, height: 10)
                                    .overlay(Circle().stroke(RemoteSemanticSurface.elevatedCard, lineWidth: 2))
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text(node.displayName)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(node.online ? "\(node.activeCount) active · \(node.queuedCount) queued" : (node.error ?? "Offline"))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            if node.activeCount > 0 {
                                Text("\(node.activeCount)")
                                    .font(.footnote.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(LoopPalette.accent)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(LoopPalette.accent.opacity(0.12)))
                            }

                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                    }
                    .tint(.primary)
                }
            }

            Section("Hub") {
                LabeledContent("Status", value: connectionSummaryText)
                    .font(.subheadline.monospacedDigit())

                if !store.hubEndpoint.isEmpty {
                    LabeledContent("Endpoint") {
                        Text(store.hubEndpoint.replacingOccurrences(of: "https://", with: ""))
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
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
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .refreshable {
            await store.refreshNow()
        }
    }

    // MARK: - Native iOS 27 Liquid Glass Toolbars & Morphing Menus

    @ToolbarContentBuilder
    private var inboxToolbar: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Section("Inbox") {
                    Toggle(isOn: $store.showReadInInbox) {
                        Label("Show Read", systemImage: "eye")
                    }

                    if store.inboxUnreadCount > 0 {
                        Button {
                            withAnimation(RemoteMotion.rowAction) {
                                store.markAllInboxRead()
                            }
                        } label: {
                            Label("Mark All as Read (\(store.inboxUnreadCount))", systemImage: "checkmark.circle")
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

        ToolbarSpacer(.fixed, placement: .topBarTrailing)

        ToolbarItem(placement: .topBarTrailing) {
            newTaskToolbarButton
        }
        #else
        ToolbarItem(placement: .primaryAction) {
            newTaskToolbarButton
        }
        #endif
    }

    @ToolbarContentBuilder
    private var tasksToolbar: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Section("Tasks") {
                    let archivedCount = store.archivedTasksForNode.count
                    Toggle(isOn: $store.showArchivedInTasks) {
                        Label(
                            archivedCount > 0 ? "Show Archived (\(archivedCount))" : "Show Archived",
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

        ToolbarSpacer(.fixed, placement: .topBarTrailing)

        ToolbarItem(placement: .topBarTrailing) {
            newTaskToolbarButton
        }
        #else
        ToolbarItem(placement: .primaryAction) {
            newTaskToolbarButton
        }
        #endif
    }

    @ToolbarContentBuilder
    private var nodesToolbar: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                Task { await store.refreshNow() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
        }

        ToolbarSpacer(.fixed, placement: .topBarTrailing)

        ToolbarItem(placement: .topBarTrailing) {
            newTaskToolbarButton
        }
        #else
        ToolbarItem(placement: .primaryAction) {
            newTaskToolbarButton
        }
        #endif
    }

    private var newTaskToolbarButton: some View {
        Button {
            composerDefaultNode = store.selectedNode == "all" ? "auto" : store.selectedNode
            showComposer = true
        } label: {
            Label("New Task", systemImage: "plus")
        }
    }

    @ViewBuilder
    private var nodeScopeMenuSection: some View {
        Section("Filter Node") {
            Picker("Node", selection: $store.selectedNode) {
                Label("All Nodes", systemImage: "square.grid.2x2").tag("all")
                ForEach(store.nodesSnapshot?.nodes ?? []) { node in
                    Label(node.displayName, systemImage: nodeSymbol(for: node.displayName))
                        .tag(node.displayName)
                }
            }
        }
    }

    @ViewBuilder
    private var hubSystemMenuSection: some View {
        Section(connectionSummaryText) {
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
    private func taskContextMenuItems(for task: ObservedTask) -> some View {
        Button {
            openQuickPane(task)
        } label: {
            Label("Peek Terminal", systemImage: "terminal")
        }

        let unread = store.isInboxUnread(task)
        Button {
            withAnimation(RemoteMotion.rowAction) {
                store.toggleInboxRead(task)
            }
        } label: {
            Label(
                unread ? "Mark as Read" : "Mark as Unread",
                systemImage: unread ? "envelope.open" : "envelope.badge"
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

        if let attach = task.attachNewCommand ?? task.attachCommand ?? task.tmuxSession.map({ "tmux new -As \($0)" }),
           !attach.isEmpty {
            Button {
                copyToPasteboard(attach)
            } label: {
                Label("Copy tmux Command", systemImage: "apple.terminal")
            }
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
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(LoopPalette.warning)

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

    // MARK: - Actions & Quick Terminal Sheet

    private func openQuickPane(_ task: ObservedTask) {
        quickPaneSnapshot = nil
        quickPaneTask = NavigatedRemoteTask(task: task)
        isLoadingQuickPane = true
        Task {
            defer { isLoadingQuickPane = false }
            quickPaneSnapshot = try? await store.fetchPane(taskRef: task.taskRef, lines: 120)
        }
    }

    private func copyToPasteboard(_ value: String) {
        #if os(iOS)
        UIPasteboard.general.string = value
        RemoteHaptics.lightImpact()
        #endif
    }

    private func quickPaneSheet(for task: ObservedTask) -> some View {
        NavigationStack {
            Group {
                if isLoadingQuickPane && quickPaneSnapshot == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView([.vertical, .horizontal]) {
                        Text(quickPaneSnapshot?.captured ?? "No pane output")
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(.primary.opacity(0.9))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                }
            }
            .background(RemoteSemanticSurface.canvas)
            .navigationTitle("\(task.normalizedNodeID) · Terminal")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { quickPaneTask = nil }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        openQuickPane(task)
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
            }
        }
    }

    // MARK: - Unpaired Onboarding View (Native Glass Prominent Controls)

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
        .background(RemoteSemanticSurface.groupedCanvas.ignoresSafeArea())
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

// MARK: - Native Row Views & Status Glyph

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

/// Native `Tasks` row inside `.insetGrouped` `List`.
private struct NativeTaskRowView: View {
    let task: ObservedTask
    let showNodeBadge: Bool
    let isArchived: Bool

    var body: some View {
        HStack(spacing: 11) {
            LinearStatusGlyph(status: task.remoteStatus, size: 16)

            Text(task.remoteDisplayTitle)
                .font(.body)
                .foregroundStyle(isArchived ? Color.secondary : Color.primary)
                .lineLimit(1)

            Spacer(minLength: 6)

            if showNodeBadge {
                Text(task.normalizedNodeID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Native `Inbox` row inside `.plain` `List`.
private struct NativeInboxRowView: View {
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

        HStack(alignment: .center, spacing: 13) {
            ZStack(alignment: .bottomTrailing) {
                Circle()
                    .fill(isUnread ? Color.primary.opacity(0.88) : RemoteSemanticSurface.subtleFill)
                    .frame(width: 38, height: 38)
                    .overlay(
                        Text(nodeMonogram(task.normalizedNodeID))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(isUnread ? RemoteSemanticSurface.canvas : Color.primary.opacity(0.72))
                    )

                Circle()
                    .fill(RemoteSemanticSurface.canvas)
                    .frame(width: 16, height: 16)
                    .overlay(LinearStatusGlyph(status: status, size: 11))
                    .offset(x: 2, y: 2)
            }

            VStack(alignment: .leading, spacing: 2.5) {
                Text(task.remoteDisplayTitle)
                    .font(.body.weight(isUnread ? .medium : .regular))
                    .foregroundStyle(isUnread ? Color.primary : Color.secondary)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Text(subtitle)
                        .monospacedDigit()
                        .lineLimit(1)
                    Text("·")
                    Text(RelativeTime.ago(since: task.remoteUpdatedDate))
                        .monospacedDigit()
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            if isUnread {
                Circle()
                    .fill(Color.indigo)
                    .frame(width: 8, height: 8)
            }
        }
        .padding(.vertical, 3)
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
