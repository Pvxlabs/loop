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

/// Pure native iOS 26 / 27 root shell for `LoopRemote` preserving Loop's signature Linear layout:
/// - Compact `52pt` **3 + 1** Liquid Glass floating bottom dock (`Inbox` / `Tasks` / `Nodes` in a single capsule + standalone `Loop` circle button with `LoopRingGlyph`) via `.safeAreaBar(edge: .bottom)`
/// - Genuine iOS 27 Liquid Glass lens physics: 120Hz thumb-scrubbing horizontal drag with elastic lens magnification + selection haptics, and scroll-down auto-minimize morphing (`GlassEffectContainer` + `glassEffectID`)
/// - Persistent 3-tab `NavigationStack` shell preserving scroll position and navigation paths across tab switches
/// - `Inbox`: native UIKit `List` (`.plain`) with native `.swipeActions` + `.contextMenu`
/// - `Tasks`: original pure-canvas Linear layout (`All | p620 | imac | air` Liquid Glass filter strip, flat section headers with `+`, 1-line clean rows) backed by native 120Hz `List` with long-press `.contextMenu` and zero horizontal swipe conflict.
public struct LoopRemoteRootView: View {
    private enum RemoteTab: String, Hashable, CaseIterable {
        case inbox
        case tasks
        case nodes

        var label: String {
            switch self {
            case .inbox: return "Inbox"
            case .tasks: return "Tasks"
            case .nodes: return "Nodes"
            }
        }

        var systemImage: String {
            switch self {
            case .inbox: return "tray"
            case .tasks: return "checklist"
            case .nodes: return "server.rack"
            }
        }
    }

    @Bindable var store: RemoteHubStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var activeTab: RemoteTab = .tasks
    @State private var inboxPath: [NavigatedRemoteTask] = []
    @State private var tasksPath: [NavigatedRemoteTask] = []

    // Bottom Liquid Glass dock interaction state (thumb scrubbing + scroll-down minimize)
    @State private var tabTrackWidth: CGFloat = 0
    @State private var isScrubbingTabs = false
    @State private var scrubFingerX: CGFloat? = nil
    @State private var dragStartTab: RemoteTab? = nil
    @State private var isDockMinimized = false
    @State private var scrollAnchorY: [RemoteTab: CGFloat] = [:]
    @State private var lastScrollDirectionDown: [RemoteTab: Bool] = [:]

    @State private var quickPaneTask: NavigatedRemoteTask?
    @State private var quickPaneSnapshot: RemotePaneSnapshot?
    @State private var isLoadingQuickPane = false
    @State private var pendingCancelTask: ObservedTask?
    @State private var showCancelConfirm = false

    @State private var showComposer = false
    @State private var composerDefaultNode = "auto"
    @State private var showPairing = false

    @Namespace private var filterNamespace
    @Namespace private var tabNamespace

    public init(store: RemoteHubStore) {
        self.store = store
    }

    private var activeDefaultNode: String {
        store.selectedNode == "all" ? "auto" : store.selectedNode
    }

    private var isShowingTaskDetail: Bool {
        switch activeTab {
        case .inbox: return !inboxPath.isEmpty
        case .tasks: return !tasksPath.isEmpty
        case .nodes: return false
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

    // MARK: - Persistent 3-Tab Shell + Compact 3 + 1 Liquid Glass Bottom Dock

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
            .zIndex(activeTab == .inbox ? 1 : 0)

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
            .opacity(activeTab == .tasks ? 1 : 0)
            .allowsHitTesting(activeTab == .tasks)
            .zIndex(activeTab == .tasks ? 1 : 0)

            NavigationStack {
                nodesListView
                    .navigationTitle("Nodes")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.large)
                    #endif
                    .toolbar { nodesToolbar }
            }
            .opacity(activeTab == .nodes ? 1 : 0)
            .allowsHitTesting(activeTab == .nodes)
            .zIndex(activeTab == .nodes ? 1 : 0)
        }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            if !isShowingTaskDetail {
                compactThreePlusOneDock
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.28, bounce: 0.1), value: isShowingTaskDetail)
        .onChange(of: isShowingTaskDetail) { _, showingDetail in
            if !showingDetail && isDockMinimized {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    isDockMinimized = false
                }
            }
        }
    }

    // MARK: - Compact 52pt 3 + 1 Liquid Glass Lens Dock (Thumb Scrubbing + Scroll Minimize)

    private var compactThreePlusOneDock: some View {
        let dockHeight: CGFloat = isDockMinimized ? 44 : 52

        return GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                if isDockMinimized {
                    // Minimized scroll-down state: active tab morphs into a compact Liquid Glass circle
                    Button {
                        RemoteHaptics.lightImpact()
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.80)) {
                            isDockMinimized = false
                        }
                    } label: {
                        tabGlyph(for: activeTab, isSelected: true)
                            .frame(width: dockHeight, height: dockHeight)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassEffectID("tabDockBar", in: tabNamespace)
                    .accessibilityLabel("Expand navigation bar")

                    Spacer(minLength: 0)
                } else {
                    // Expanded 3-tab Liquid Glass capsule with 120Hz thumb scrubbing lens
                    liquidLensTabCapsule(height: dockHeight)
                        .glassEffectID("tabDockBar", in: tabNamespace)
                }

                // Right standalone circle: Loop composer trigger
                Button {
                    RemoteHaptics.lightImpact()
                    composerDefaultNode = activeDefaultNode
                    showComposer = true
                } label: {
                    LoopRingGlyph(size: isDockMinimized ? 17 : 19.5, color: .primary)
                        .frame(width: dockHeight, height: dockHeight)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectID("loopComposeButton", in: tabNamespace)
                .accessibilityLabel("New Loop")
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 2)
        .animation(.spring(response: 0.36, dampingFraction: 0.82), value: isDockMinimized)
    }

    private func liquidLensTabCapsule(height: CGFloat) -> some View {
        let tabs = RemoteTab.allCases
        let tabCount = CGFloat(tabs.count)
        let activeIndex = tabs.firstIndex(of: activeTab) ?? 0
        let slotWidth = tabTrackWidth > 0 ? tabTrackWidth / tabCount : 0
        let lensOffsetX = computedLensOffsetX(activeIndex: activeIndex, slotWidth: slotWidth, trackWidth: tabTrackWidth)

        return ZStack(alignment: .leading) {
            // Sliding Liquid Glass lens pill — inflates & tracks thumb at 120Hz while scrubbing
            if slotWidth > 0 {
                liquidLensPill(width: slotWidth, trackHeight: height - 8)
                    .offset(x: lensOffsetX)
                    .animation(
                        isScrubbingTabs
                            ? .interactiveSpring(response: 0.16, dampingFraction: 0.84)
                            : .spring(response: 0.34, dampingFraction: 0.68),
                        value: lensOffsetX
                    )
                    .animation(.spring(response: 0.28, dampingFraction: 0.66), value: isScrubbingTabs)
            }

            // 3 icon-only tab slots
            HStack(spacing: 0) {
                ForEach(tabs, id: \.self) { tab in
                    let isSelected = activeTab == tab
                    tabGlyph(for: tab, isSelected: isSelected)
                        .scaleEffect(isScrubbingTabs && isSelected ? 1.16 : 1.0)
                        .animation(.spring(response: 0.24, dampingFraction: 0.65), value: isScrubbingTabs && isSelected)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Capsule())
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(
                            tab == .inbox && store.inboxUnreadCount > 0
                                ? "\(tab.label), \(store.inboxUnreadCount) unread"
                                : tab.label
                        )
                        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            tabTrackWidth = newWidth
        }
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    handleTabScrubChanged(value, tabs: tabs, slotWidth: slotWidth)
                }
                .onEnded { value in
                    handleTabScrubEnded(value, tabs: tabs, slotWidth: slotWidth)
                }
        )
        .padding(4)
        .frame(height: height)
        .glassEffect(.regular.interactive(), in: .capsule)
        .scaleEffect(isScrubbingTabs ? 1.02 : 1.0)
        .animation(.spring(response: 0.28, dampingFraction: 0.68), value: isScrubbingTabs)
    }

    private func liquidLensPill(width: CGFloat, trackHeight: CGFloat) -> some View {
        ZStack {
            if isScrubbingTabs {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(colorScheme == .dark ? 0.24 : 0.72),
                                        Color.white.opacity(colorScheme == .dark ? 0.05 : 0.16)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(colorScheme == .dark ? 0.45 : 0.92),
                                        Color.white.opacity(colorScheme == .dark ? 0.10 : 0.28)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 1.0
                            )
                    )
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.32 : 0.10), radius: 10, x: 0, y: 4)
            } else {
                Capsule()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.07))
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                Color.white.opacity(colorScheme == .dark ? 0.14 : 0.55),
                                lineWidth: 0.6
                            )
                    )
            }
        }
        .frame(width: width, height: trackHeight)
        .scaleEffect(x: isScrubbingTabs ? 1.12 : 1.0, y: isScrubbingTabs ? 1.24 : 1.0)
    }

    private func tabGlyph(for tab: RemoteTab, isSelected: Bool) -> some View {
        let hasUnreadDot = tab == .inbox && store.inboxUnreadCount > 0
        return Image(systemName: tab.systemImage)
            .font(.system(size: tab == .nodes ? 18 : 19, weight: isSelected ? .semibold : .medium))
            .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.68))
            .overlay(alignment: .topTrailing) {
                if hasUnreadDot {
                    Circle()
                        .fill(Color(red: 0.30, green: 0.40, blue: 0.92))
                        .frame(width: 6.5, height: 6.5)
                        .offset(x: 4, y: -3)
                }
            }
    }

    private func computedLensOffsetX(activeIndex: Int, slotWidth: CGFloat, trackWidth: CGFloat) -> CGFloat {
        guard slotWidth > 0 else { return 0 }
        if isScrubbingTabs, let fingerX = scrubFingerX {
            let maxOffset = max(0, trackWidth - slotWidth)
            let rawOffset = fingerX - slotWidth / 2
            if rawOffset < 0 {
                return rawOffset * 0.22
            } else if rawOffset > maxOffset {
                return maxOffset + (rawOffset - maxOffset) * 0.22
            }
            return rawOffset
        }
        return CGFloat(activeIndex) * slotWidth
    }

    private func handleTabScrubChanged(_ value: DragGesture.Value, tabs: [RemoteTab], slotWidth: CGFloat) {
        guard slotWidth > 0 else { return }
        if dragStartTab == nil {
            dragStartTab = activeTab
        }
        let dragDistance = abs(value.translation.width)
        if !isScrubbingTabs && dragDistance >= 4 {
            isScrubbingTabs = true
            triggerSelectionHaptic()
        }
        scrubFingerX = value.location.x

        let index = min(max(Int(value.location.x / slotWidth), 0), tabs.count - 1)
        let targetTab = tabs[index]
        if targetTab != activeTab {
            triggerSelectionHaptic()
            withAnimation(.spring(response: 0.26, dampingFraction: 0.78)) {
                activeTab = targetTab
            }
        }
    }

    private func handleTabScrubEnded(_ value: DragGesture.Value, tabs: [RemoteTab], slotWidth: CGFloat) {
        defer {
            isScrubbingTabs = false
            scrubFingerX = nil
            dragStartTab = nil
        }
        guard slotWidth > 0 else { return }
        let index = min(max(Int(value.location.x / slotWidth), 0), tabs.count - 1)
        let targetTab = tabs[index]
        let isTap = hypot(value.translation.width, value.translation.height) < 8

        if isTap, let started = dragStartTab, started == targetTab {
            RemoteHaptics.lightImpact()
            switch targetTab {
            case .inbox: inboxPath.removeAll()
            case .tasks: tasksPath.removeAll()
            case .nodes: break
            }
        } else if targetTab != activeTab {
            RemoteHaptics.lightImpact()
            withAnimation(.spring(response: 0.30, dampingFraction: 0.76)) {
                activeTab = targetTab
            }
        }
    }

    private func triggerSelectionHaptic() {
        #if os(iOS)
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
    }

    private func handleScrollOffset(tab: RemoteTab, oldY: CGFloat, newY: CGFloat) {
        guard activeTab == tab, !isShowingTaskDetail else { return }
        let delta = newY - oldY
        guard abs(delta) > 0.25 else { return }

        if newY <= 8 {
            scrollAnchorY[tab] = newY
            lastScrollDirectionDown[tab] = false
            if isDockMinimized {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    isDockMinimized = false
                }
            }
            return
        }

        let scrollingDown = delta > 0
        if lastScrollDirectionDown[tab] != scrollingDown {
            lastScrollDirectionDown[tab] = scrollingDown
            scrollAnchorY[tab] = oldY
        }
        let anchor = scrollAnchorY[tab] ?? oldY

        if scrollingDown, newY - anchor > 28, newY > 36 {
            scrollAnchorY[tab] = newY
            if !isDockMinimized {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
                    isDockMinimized = true
                }
            }
        } else if !scrollingDown, anchor - newY > 16 {
            scrollAnchorY[tab] = newY
            if isDockMinimized {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    isDockMinimized = false
                }
            }
        }
    }

    // MARK: - Inbox Tab (Pure Canvas + Native UIKit List Swipe Actions + Context Menu)

    private var inboxListView: some View {
        let items = store.inboxTasks
        return List {
            if case .degraded = store.connectionState {
                degradedConnectionRow
                    .listRowBackground(RemoteSemanticSurface.canvas)
            }

            ForEach(items) { task in
                let unread = store.isInboxUnread(task)
                let canArchive = task.canRemoteArchive

                Button {
                    store.markInboxRead(task)
                    inboxPath.append(NavigatedRemoteTask(task: task))
                } label: {
                    NativeInboxRowView(task: task, isUnread: unread)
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
                    taskContextMenuItems(for: task, tab: .inbox)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(RemoteSemanticSurface.canvas.ignoresSafeArea())
        .overlay {
            if items.isEmpty {
                ContentUnavailableView(
                    store.showReadInInbox ? "Inbox Clear" : "No Unread Updates",
                    systemImage: "tray",
                    description: Text(store.showReadInInbox ? "All recent task updates are archived." : "Pull down to refresh or enable Show Read in the menu.")
                )
            }
        }
        .onScrollGeometryChange(for: CGFloat.self) { geo in
            geo.contentOffset.y + geo.contentInsets.top
        } action: { oldY, newY in
            handleScrollOffset(tab: .inbox, oldY: oldY, newY: newY)
        }
        .refreshable {
            await store.refreshNow()
        }
    }

    // MARK: - Tasks Tab (Restored Original Pure-Canvas Linear Layout + Native 120Hz List Feel)

    private var tasksListView: some View {
        let attention = store.attentionTasks
        let live = store.liveTasks
        let completed = Array(store.completedTasks.prefix(40))
        let archived = store.showArchivedInTasks ? Array(store.archivedTasksForNode.prefix(40)) : []

        return List {
            if case .degraded = store.connectionState {
                degradedConnectionRow
                    .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
                    .listRowSeparator(.hidden)
                    .listRowBackground(RemoteSemanticSurface.canvas)
            }

            // Original horizontal node filter pill strip (`All | ≡   p620   imac   air`)
            // powered by native iOS 27 `.glassEffect` so there is zero shadow box clipping.
            nodeFilterStripRow
                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 8, trailing: 0))
                .listRowSeparator(.hidden)
                .listRowBackground(RemoteSemanticSurface.canvas)

            if !attention.isEmpty {
                linearSectionHeaderRow("Needs Input", defaultNode: activeDefaultNode)
                ForEach(attention) { task in
                    linearTaskListRow(for: task, isArchived: false)
                }
                linearSectionDividerRow
            }

            if !live.isEmpty {
                linearSectionHeaderRow("In Progress", defaultNode: activeDefaultNode)
                ForEach(live) { task in
                    linearTaskListRow(for: task, isArchived: false)
                }
                linearSectionDividerRow
            }

            linearSectionHeaderRow("Completed", defaultNode: activeDefaultNode)
            if completed.isEmpty {
                Text("No unarchived completed tasks")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 36)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(RemoteSemanticSurface.canvas)
            } else {
                ForEach(completed) { task in
                    linearTaskListRow(for: task, isArchived: false)
                }
            }

            if !archived.isEmpty {
                linearSectionDividerRow
                HStack {
                    Text("Archived · \(store.archivedTasksForNode.count)")
                        .font(.system(size: 14, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 6)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(RemoteSemanticSurface.canvas)

                ForEach(archived) { task in
                    linearTaskListRow(for: task, isArchived: true)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(RemoteSemanticSurface.canvas.ignoresSafeArea())
        .onScrollGeometryChange(for: CGFloat.self) { geo in
            geo.contentOffset.y + geo.contentInsets.top
        } action: { oldY, newY in
            handleScrollOffset(tab: .tasks, oldY: oldY, newY: newY)
        }
        .refreshable {
            await store.refreshNow()
        }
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

    private func linearSectionHeaderRow(_ title: String, defaultNode: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)

            Spacer()

            Button {
                RemoteHaptics.lightImpact()
                composerDefaultNode = defaultNode
                showComposer = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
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
            tasksPath.append(NavigatedRemoteTask(task: task))
        } label: {
            LinearTaskRow(task: task, isArchived: isArchived)
        }
        .tint(.primary)
        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
        .listRowSeparator(.hidden)
        .listRowBackground(RemoteSemanticSurface.canvas)
        .contextMenu {
            taskContextMenuItems(for: task, tab: .tasks)
        }
    }

    // MARK: - Nodes Tab (Pure Canvas Linear Layout + Native List Feel)

    private var nodesListView: some View {
        List {
            if case .degraded = store.connectionState {
                degradedConnectionRow
                    .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
                    .listRowBackground(RemoteSemanticSurface.canvas)
            }

            ForEach(store.nodesSnapshot?.nodes ?? []) { node in
                Button {
                    RemoteHaptics.lightImpact()
                    store.selectedNode = node.displayName
                    activeTab = .tasks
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
                                .overlay(Circle().stroke(RemoteSemanticSurface.canvas, lineWidth: 2))
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text(node.displayName)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(.primary)
                            Text(node.online ? "\(node.activeCount) active · \(node.queuedCount) queued" : (node.error ?? "Offline"))
                                .font(.system(size: 13.5).monospacedDigit())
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
                    .padding(.vertical, 7)
                }
                .tint(.primary)
                .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
                .listRowBackground(RemoteSemanticSurface.canvas)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(RemoteSemanticSurface.canvas.ignoresSafeArea())
        .onScrollGeometryChange(for: CGFloat.self) { geo in
            geo.contentOffset.y + geo.contentInsets.top
        } action: { oldY, newY in
            handleScrollOffset(tab: .nodes, oldY: oldY, newY: newY)
        }
        .refreshable {
            await store.refreshNow()
        }
    }

    // MARK: - Native iOS 27 Top-Right Morphing Menu Toolbars (No Top-Right `+`)

    @ToolbarContentBuilder
    private var inboxToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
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
    }

    @ToolbarContentBuilder
    private var tasksToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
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
    }

    @ToolbarContentBuilder
    private var nodesToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                hubSystemMenuSection
            } label: {
                Label("More", systemImage: "ellipsis")
            }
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
    private func taskContextMenuItems(for task: ObservedTask, tab: RemoteTab) -> some View {
        Button {
            store.markInboxRead(task)
            switch tab {
            case .inbox:
                inboxPath.append(NavigatedRemoteTask(task: task))
            case .tasks, .nodes:
                tasksPath.append(NavigatedRemoteTask(task: task))
            }
        } label: {
            Label("Open Task", systemImage: "arrow.up.right.square")
        }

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
    var isArchived: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            LinearStatusGlyph(status: task.remoteStatus, size: 16)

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
        .padding(.vertical, 12.5)
        .contentShape(Rectangle())
    }
}

/// Clean Linear `Inbox` row inside `.plain` `List` (no disclosure chevron).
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
                Text(task.remoteDisplayTitle)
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
