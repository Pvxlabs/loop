import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Root navigation shell for `LoopRemote` (iOS), modeled after Linear iOS:
/// pure edge-to-edge canvas, crisp 1-line task rows, unified 24pt frosted-glass popovers,
/// floating liquid-glass bottom dock, and detached circular `+` launching the full-screen composer.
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
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                } else {
                    VStack(spacing: 0) {
                        topHeaderBar
                        if case .degraded = store.connectionState {
                            degradedConnectionPill
                                .padding(.horizontal, 20)
                                .padding(.bottom, 8)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                        tabContent
                    }
                    .transition(.opacity)

                    // Unified tap-outside backdrop for any open frosted-glass popover
                    if showHubMenu || showTopMenu {
                        Color.black.opacity(0.06)
                            .ignoresSafeArea()
                            .onTapGesture {
                                withAnimation(.snappy(duration: 0.22)) {
                                    showHubMenu = false
                                    showTopMenu = false
                                }
                            }
                            .transition(.opacity)
                    }

                    // Top-right unified frosted-glass popover (replaces native iOS Menu)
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
                        .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .topTrailing)))
                    }

                    // Bottom dock + Hub switcher popover
                    VStack(alignment: .leading, spacing: 12) {
                        if showHubMenu {
                            floatingHubMenu
                                .padding(.horizontal, 18)
                                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottomLeading)))
                        }
                        floatingBottomDock
                    }
                }
            }
            .animation(.snappy(duration: 0.24), value: store.isPaired)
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

    // MARK: - Top Header (Linear iOS Style — Unified Glass Popover)

    private var topHeaderBar: some View {
        HStack(alignment: .center) {
            Text(headerTitle)
                .font(.system(size: 28, weight: .bold))
                .tracking(-0.4)
                .foregroundStyle(.primary)

            Spacer()

            Button {
                triggerLightHaptic()
                withAnimation(.snappy(duration: 0.22)) {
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
            .buttonStyle(.plain)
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
            .buttonStyle(.plain)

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
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(LoopPalette.warning.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(LoopPalette.warning.opacity(0.22), lineWidth: 0.75)
        )
    }

    private var topActionsPopover: some View {
        RemoteGlassPopoverContainer(maxWidth: 256) {
            RemotePopoverSectionHeader(title: connectionSummaryText)

            RemotePopoverRow(title: "Refresh", icon: "arrow.clockwise") {
                withAnimation(.snappy(duration: 0.2)) { showTopMenu = false }
                Task { await store.refreshNow() }
            }

            RemotePopoverRow(title: "Hub Pairing", icon: "link") {
                withAnimation(.snappy(duration: 0.2)) {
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
                withAnimation(.snappy(duration: 0.2)) {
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
                    withAnimation(.snappy(duration: 0.2)) {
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
                    withAnimation(.snappy(duration: 0.22)) {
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

    // MARK: - Inbox Tab

    private var inboxView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                let items = store.attentionTasks + store.liveTasks + store.completedTasks.prefix(10)
                if items.isEmpty {
                    emptyState("All clear")
                } else {
                    ForEach(items) { task in
                        NavigationLink {
                            RemoteTaskDetailView(store: store, initialTask: task)
                        } label: {
                            LinearInboxRow(task: task)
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
            .padding(.vertical, 2)
        }
    }

    private func filterTab(id: String, label: String) -> some View {
        let selected = store.selectedNode == id
        return Button {
            triggerLightHaptic()
            withAnimation(.snappy(duration: 0.22)) {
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
                    Capsule()
                        .fill(linearPillFill)
                        .shadow(color: .black.opacity(0.04), radius: 4, y: 1)
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75))
                        .matchedGeometryEffect(id: "activeFilterPill", in: filterNamespace)
                }
            }
        }
        .buttonStyle(.plain)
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
            .buttonStyle(.plain)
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
                        withAnimation(.snappy(duration: 0.22)) {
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
                    .buttonStyle(.plain)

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

    // MARK: - Floating Bottom Glass Dock + Direct `+` Full-Screen Composer Button

    private var floatingBottomDock: some View {
        HStack(spacing: 12) {
            HStack(spacing: 2) {
                dockTabButton(tab: .inbox, systemImage: "tray", badge: store.attentionTasks.count)
                dockTabButton(tab: .nodes, systemImage: "point.3.connected.trianglepath.dotted", badge: 0)
                dockTabButton(tab: .tasks, systemImage: "viewfinder", badge: 0)

                Button {
                    triggerLightHaptic()
                    withAnimation(.snappy(duration: 0.24)) {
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
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 6)
            .frame(height: 58)
            .background(
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay(Capsule().fill(linearPillFill.opacity(0.62)))
                    .shadow(color: .black.opacity(0.08), radius: 16, y: 6)
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
            )

            // Direct `+` button — immediately switches into Gemini iOS-style composer
            Button {
                triggerLightHaptic()
                showHubMenu = false
                showTopMenu = false
                composerDefaultNode = activeDefaultNode
                showComposer = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 21, weight: .regular))
                    .foregroundStyle(.primary)
                    .frame(width: 58, height: 58)
                    .background(LinearGlassCircle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private func dockTabButton(tab: RemoteTab, systemImage: String, badge: Int) -> some View {
        let selected = activeTab == tab
        return Button {
            triggerLightHaptic()
            withAnimation(.snappy(duration: 0.22)) {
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
                                .matchedGeometryEffect(id: "dockActiveTab", in: tabNamespace)
                        }
                    }

                if badge > 0 {
                    Circle()
                        .fill(LoopPalette.warning)
                        .frame(width: 7, height: 7)
                        .offset(x: -16, y: 10)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Floating Hub Switcher Popover (Unified Glass Card)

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
                withAnimation(.snappy(duration: 0.22)) {
                    activeTab = .inbox
                    showHubMenu = false
                }
            }
            RemotePopoverRow(title: "Tasks", icon: "viewfinder", active: activeTab == .tasks) {
                withAnimation(.snappy(duration: 0.22)) {
                    activeTab = .tasks
                    showHubMenu = false
                }
            }
            RemotePopoverRow(title: "Nodes", icon: "point.3.connected.trianglepath.dotted", active: activeTab == .nodes) {
                withAnimation(.snappy(duration: 0.22)) {
                    activeTab = .nodes
                    showHubMenu = false
                }
            }

            RemotePopoverDivider()

            RemotePopoverRow(title: "Hub Pairing", icon: "link") {
                withAnimation(.snappy(duration: 0.22)) {
                    showHubMenu = false
                    showPairing = true
                }
            }
            RemotePopoverRow(title: "Refresh All Nodes", icon: "arrow.clockwise") {
                withAnimation(.snappy(duration: 0.22)) { showHubMenu = false }
                Task { await store.refreshNow() }
            }
            if store.isDemoMode {
                RemotePopoverRow(
                    title: "Exit Demo Preview",
                    icon: "rectangle.portrait.and.arrow.right",
                    destructive: true
                ) {
                    withAnimation(.snappy(duration: 0.22)) {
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
                    showPairing = true
                } label: {
                    Text("Pair P620 Hub")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 220)
                        .padding(.vertical, 12)
                        .background(Capsule().fill(Color(red: 0.08, green: 0.08, blue: 0.09)))
                }
                .buttonStyle(.plain)

                Button {
                    triggerLightHaptic()
                    withAnimation(.snappy(duration: 0.24)) {
                        store.enterDemoMode()
                    }
                } label: {
                    Text("Preview Demo")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 220)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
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

    private var linearPillFill: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        LoopPalette.surface
        #endif
    }

    private func triggerLightHaptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }
}

// MARK: - Reusable Linear iOS Visual Primitives

/// Floating liquid-glass circular button background matching Linear iOS (`<`, `...`, `+`).
struct LinearGlassCircle: View {
    var body: some View {
        Circle()
            .fill(.ultraThinMaterial)
            .overlay(Circle().fill(circleSurface.opacity(0.62)))
            .shadow(color: .black.opacity(0.08), radius: 12, y: 5)
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75))
    }

    private var circleSurface: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        LoopPalette.surface
        #endif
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

/// Linear Inbox row — circular node emblem with overlaid status badge + concise status & time subtitle.
private struct LinearInboxRow: View {
    let task: ObservedTask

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
                    .fill(status.needsAttention ? Color(red: 0.11, green: 0.11, blue: 0.12) : Color.primary.opacity(0.08))
                    .frame(width: 38, height: 38)
                    .overlay(
                        Text(nodeMonogram(task.normalizedNodeID))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(status.needsAttention ? Color.white : Color.primary.opacity(0.75))
                    )

                Circle()
                    .fill(badgeBackground)
                    .frame(width: 16, height: 16)
                    .overlay(LinearStatusGlyph(status: status, size: 11))
                    .offset(x: 2, y: 2)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(task.remoteDisplayTitle)
                    .font(.system(size: 15.5, weight: status.needsAttention ? .medium : .regular))
                    .foregroundStyle(status.needsAttention ? Color.primary : Color.primary.opacity(0.72))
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
