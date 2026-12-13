import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Root navigation shell for `LoopRemote` (iOS), modeled after Linear iOS:
/// pure edge-to-edge canvas, crisp 1-line task rows, Linear-style bidirectional
/// swipeable Inbox rows (Unread/Read & Delete/Archive), translucent Liquid Glass
/// chrome with specular rim highlights, and lively spring physics.
public struct LoopRemoteRootView: View {
    private enum RemoteTab: String, CaseIterable {
        case inbox
        case tasks
        case nodes
    }

    @Bindable var store: RemoteHubStore
    @State private var activeTab: RemoteTab = .tasks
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
                        Color.black.opacity(0.04)
                            .ignoresSafeArea()
                            .onTapGesture {
                                withAnimation(RemoteMotion.popover) {
                                    showHubMenu = false
                                    showTopMenu = false
                                }
                            }
                            .transition(.opacity)
                    }

                    // Top-right unified Liquid Glass popover (replaces native iOS Menu)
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
            .task {
                if store.isPaired && !store.isDemoMode {
                    store.startPolling()
                }
            }
        }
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
        .padding(.bottom, 10)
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
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(LoopPalette.warning.opacity(0.08))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(LoopPalette.warning.opacity(0.24), lineWidth: 0.75)
        )
    }

    private var topActionsPopover: some View {
        RemoteGlassPopoverContainer(maxWidth: 256) {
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

    // MARK: - Inbox Tab (Linear iOS Bidirectional Swipeable Rows)

    private var inboxView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                let items = store.inboxTasks
                if items.isEmpty {
                    emptyState(store.showReadInInbox ? "All clear" : "No unread items")
                } else {
                    ForEach(items) { task in
                        LinearSwipeableInboxRow(
                            task: task,
                            isUnread: store.isInboxUnread(task),
                            onToggleRead: {
                                withAnimation(RemoteMotion.rowAction) {
                                    store.toggleInboxRead(task)
                                }
                            },
                            onDelete: {
                                withAnimation(RemoteMotion.rowAction) {
                                    store.dismissFromInbox(task)
                                }
                            },
                            destination: {
                                RemoteTaskDetailView(store: store, initialTask: task)
                                    .onAppear {
                                        store.markInboxRead(task)
                                    }
                            }
                        )
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .move(edge: .top)),
                            removal: .opacity.combined(with: .scale(scale: 0.94))
                        ))
                    }
                }
                Spacer().frame(height: 110)
            }
            .animation(RemoteMotion.rowAction, value: store.inboxTasks.map(\.taskRef))
        }
        .refreshable {
            await store.refreshNow()
        }
    }

    // MARK: - Tasks Tab

    private var tasksView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                nodeFilterStrip
                    .padding(.horizontal, 18)
                    .padding(.top, 2)
                    .padding(.bottom, 14)

                if !store.attentionTasks.isEmpty {
                    linearSectionHeader("Needs Input", defaultNode: activeDefaultNode)
                    ForEach(store.attentionTasks) { task in
                        NavigationLink {
                            RemoteTaskDetailView(store: store, initialTask: task)
                        } label: {
                            LinearTaskRow(task: task)
                        }
                        .buttonStyle(.plain)
                    }
                    sectionDivider
                }

                if !store.liveTasks.isEmpty {
                    linearSectionHeader("In Progress", defaultNode: activeDefaultNode)
                    ForEach(store.liveTasks) { task in
                        NavigationLink {
                            RemoteTaskDetailView(store: store, initialTask: task)
                        } label: {
                            LinearTaskRow(task: task)
                        }
                        .buttonStyle(.plain)
                    }
                    sectionDivider
                }

                linearSectionHeader("Completed", defaultNode: activeDefaultNode)
                if store.completedTasks.isEmpty {
                    emptyState("No completed tasks")
                } else {
                    ForEach(store.completedTasks.prefix(40)) { task in
                        NavigationLink {
                            RemoteTaskDetailView(store: store, initialTask: task)
                        } label: {
                            LinearTaskRow(task: task)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer().frame(height: 110)
            }
        }
        .refreshable {
            await store.refreshNow()
        }
    }

    private var activeDefaultNode: String {
        store.selectedNode == "all" ? "auto" : store.selectedNode
    }

    private var nodeFilterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                filterTab(id: "all", label: "All")
                ForEach(store.nodesSnapshot?.nodes ?? []) { node in
                    filterTab(id: node.displayName, label: node.displayName)
                }
            }
            .padding(.vertical, 4)
        }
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
                    .font(.system(size: 15, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)

                if selected {
                    Rectangle()
                        .fill(Color.primary.opacity(0.12))
                        .frame(width: 0.75, height: 13)
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                }
            }
            .padding(.horizontal, selected ? 14 : 6)
            .padding(.vertical, 8)
            .background {
                if selected {
                    RemoteLiquidGlassSurface(
                        shape: Capsule(),
                        tintOpacity: 0.34,
                        shadowRadius: 8,
                        shadowY: 3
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

                Spacer().frame(height: 110)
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

    // MARK: - Floating Bottom Liquid Glass Dock + Direct `+` Full-Screen Composer Button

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
                    tintOpacity: 0.24,
                    shadowRadius: 22,
                    shadowY: 9
                )
            )

            // Direct `+` button — immediately switches into Gemini iOS-style composer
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
                                .fill(Color.primary.opacity(0.08))
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.white.opacity(0.45), lineWidth: 0.6)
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

    // MARK: - Floating Hub Switcher Popover (Unified Liquid Glass Card)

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

// MARK: - Reusable Linear iOS Visual Primitives

/// Floating translucent Liquid Glass circular button background (`<`, `...`, `+`).
struct LinearGlassCircle: View {
    var body: some View {
        RemoteLiquidGlassSurface(
            shape: Circle(),
            tintOpacity: 0.24,
            shadowRadius: 16,
            shadowY: 6
        )
    }
}

/// Crisp Linear-style status glyph (half-filled yellow/amber progress ring, indigo checkmark, etc.).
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

/// Ultra-clean 1-line Linear task row — single status glyph + title + node label.
private struct LinearTaskRow: View {
    let task: ObservedTask

    var body: some View {
        let status = task.remoteStatus
        HStack(spacing: 10) {
            LinearStatusGlyph(status: status, size: 16)

            Text(task.remoteDisplayTitle)
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            Text(task.normalizedNodeID)
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12.5)
        .contentShape(Rectangle())
    }
}

// MARK: - Linear iOS Bidirectional Swipeable Inbox Row

/// Linear iOS-style swipeable Inbox row:
/// - Swipe right: soft gray pill -> haptic snap to indigo `#4B63E7` (`Unread` / `Read`)
/// - Swipe left: soft gray pill -> haptic snap to coral red `#E54D4D` (`Delete` / archive)
/// - Dynamic rounded card cutout (`26pt`) while dragging, directional lock so vertical scrolling stays smooth.
private struct LinearSwipeableInboxRow<Destination: View>: View {
    private enum DragAxis {
        case undecided
        case horizontal
        case vertical
    }

    let task: ObservedTask
    let isUnread: Bool
    let onToggleRead: () -> Void
    let onDelete: () -> Void
    @ViewBuilder let destination: () -> Destination

    @State private var offset: CGFloat = 0
    @State private var dragAxis: DragAxis = .undecided
    @State private var armedDirection: Int = 0 // -1 = delete, 0 = none, 1 = toggle read

    private let triggerThreshold: CGFloat = 84
    private let maxRubberBand: CGFloat = 132

    private var rightArmed: Bool { offset >= triggerThreshold }
    private var leftArmed: Bool { offset <= -triggerThreshold }

    private var indigoFill: Color { Color(red: 0.30, green: 0.40, blue: 0.92) }
    private var coralRedFill: Color { Color(red: 0.90, green: 0.31, blue: 0.31) }

    var body: some View {
        ZStack {
            // Pill backdrop revealed behind the sliding row
            if abs(offset) > 1 {
                swipeBackdrop
                    .padding(.horizontal, 10)
                    .padding(.vertical, 2)
            }

            // Foreground row card with smooth rounded edge cutout during drag
            NavigationLink {
                destination()
            } label: {
                LinearInboxRow(task: task, isUnread: isUnread)
                    .background(
                        RoundedRectangle(cornerRadius: abs(offset) > 2 ? 26 : 0, style: .continuous)
                            .fill(canvasBackground)
                    )
            }
            .buttonStyle(.plain)
            .offset(x: offset)
            .simultaneousGesture(swipeGesture)
        }
        .clipped()
    }

    @ViewBuilder
    private var swipeBackdrop: some View {
        let isRight = offset > 0
        let armed = isRight ? rightArmed : leftArmed
        let activeColor = isRight ? indigoFill : coralRedFill
        let fillColor = armed ? activeColor : Color.primary.opacity(0.075)
        let fgColor: Color = armed ? .white : .secondary
        let revealProgress = min(1.0, abs(offset) / triggerThreshold)

        RoundedRectangle(cornerRadius: 24, style: .continuous)
            .fill(fillColor)
            .overlay {
                HStack {
                    if isRight {
                        HStack(spacing: 8) {
                            Image(systemName: isUnread ? "tray.and.arrow.down" : "tray.and.arrow.down.fill")
                                .font(.system(size: 16, weight: .semibold))
                            Text(isUnread ? "Read" : "Unread")
                                .font(.system(size: 15, weight: .medium))
                        }
                        .foregroundStyle(fgColor)
                        .padding(.leading, 22)
                        .scaleEffect(armed ? 1.03 : (0.94 + 0.06 * revealProgress))
                        .opacity(Double(min(1.0, revealProgress * 1.4)))

                        Spacer()
                    } else {
                        Spacer()

                        HStack(spacing: 8) {
                            Text("Delete")
                                .font(.system(size: 15, weight: .medium))
                            Image(systemName: "xmark.bin.fill")
                                .font(.system(size: 16, weight: .semibold))
                        }
                        .foregroundStyle(fgColor)
                        .padding(.trailing, 22)
                        .scaleEffect(armed ? 1.03 : (0.94 + 0.06 * revealProgress))
                        .opacity(Double(min(1.0, revealProgress * 1.4)))
                    }
                }
            }
            .animation(RemoteMotion.rowAction, value: armed)
    }

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .local)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height

                if dragAxis == .undecided {
                    if abs(dx) > abs(dy) * 1.2 {
                        dragAxis = .horizontal
                    } else if abs(dy) > 8 {
                        dragAxis = .vertical
                    }
                }

                guard dragAxis == .horizontal else { return }

                // Apply soft rubber-band resistance beyond maxRubberBand
                let raw = dx
                let clamped: CGFloat
                if abs(raw) <= maxRubberBand {
                    clamped = raw
                } else {
                    let overflow = abs(raw) - maxRubberBand
                    clamped = (raw > 0 ? 1 : -1) * (maxRubberBand + overflow * 0.25)
                }
                offset = clamped

                let nextArmed = clamped >= triggerThreshold ? 1 : (clamped <= -triggerThreshold ? -1 : 0)
                if nextArmed != armedDirection {
                    armedDirection = nextArmed
                    if nextArmed != 0 {
                        triggerMediumHaptic()
                    } else {
                        triggerLightHaptic()
                    }
                }
            }
            .onEnded { _ in
                defer {
                    dragAxis = .undecided
                    armedDirection = 0
                }
                guard dragAxis == .horizontal else { return }

                if offset >= triggerThreshold {
                    withAnimation(RemoteMotion.rowAction) {
                        offset = 0
                    }
                    onToggleRead()
                } else if offset <= -triggerThreshold {
                    withAnimation(RemoteMotion.rowAction) {
                        offset = -420
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                        onDelete()
                    }
                } else {
                    withAnimation(RemoteMotion.rowAction) {
                        offset = 0
                    }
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
        .padding(.horizontal, 20)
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
