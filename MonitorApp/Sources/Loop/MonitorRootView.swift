import AppKit
import SwiftUI

/// Linear-style desktop shell: one merged sidebar, a workspace tab strip in the window
/// header, and a floating canvas that can host one conversation or two independent panes.
///
/// The window header remains a single 38pt bar directly under the native traffic lights.
/// The old 52pt icon rail, the separate task list column and the 40pt bottom band are gone;
/// width is spent on the conversation instead.
struct MonitorRootView: View {
    @ObservedObject var store: MonitorStore
    @EnvironmentObject private var webPreview: WebPreviewStore
    @StateObject private var updateManager: AppUpdateManager
    @StateObject private var workspace: WorkspaceStore
    @State private var listPopover: ListPopover?
    @Environment(\.displayScale) private var displayScale

    private var borderWidth: CGFloat { 1 / max(displayScale, 1) }

    init(store: MonitorStore) {
        _store = ObservedObject(wrappedValue: store)
        _workspace = StateObject(wrappedValue: WorkspaceStore())
        _updateManager = StateObject(wrappedValue: AppUpdateManager(serviceProvider: { [weak store] in
            store?.appUpdateService
        }))
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    topBar
                        .zIndex(2)

                    let pinnedSidebar = workspace.sidebarVisible && !workspace.usesOverlaySidebar
                    HStack(spacing: 0) {
                        if pinnedSidebar {
                            SidebarView(store: store, workspace: workspace)
                                .frame(width: DS.Metric.workspaceSidebarWidth)
                        }

                        WorkspaceCanvasView(store: store, workspace: workspace, flushLeadingTab: pinnedSidebar)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DS.Palette.canvas)

                // Synthetic-mode edge anchored to the window's absolute top (y=0).
                if store.syntheticScenario != nil {
                    Rectangle().fill(DS.Palette.synthetic)
                        .frame(height: 2)
                        .frame(maxWidth: .infinity)
                }

                if workspace.usesOverlaySidebar {
                    overlaySidebar(proxy)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) { popoverOverlay }
            .onAppear {
                SettingsOpener.inlineHandler = { section in
                    var tx = Transaction()
                    tx.animation = nil
                    withTransaction(tx) {
                        if let section {
                            workspace.enterSettings(section: section)
                        } else if workspace.isSettingsMode {
                            workspace.exitSettings()
                        } else {
                            workspace.enterSettings()
                        }
                    }
                }
                workspace.updateWindowWidth(proxy.size.width)
                LoopNotificationManager.shared.activeTaskRefProvider = { [weak workspace] in
                    workspace?.focusedTarget.taskRef
                }
                updateManager.start()
            }
            .onReceive(NotificationCenter.default.publisher(for: .loopOpenSSHSettings)) { _ in
                var tx = Transaction()
                tx.animation = nil
                withTransaction(tx) {
                    workspace.enterSettings(section: .ssh)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .loopOpenNotificationTarget)) { note in
                let kind = note.userInfo?["kind"] as? String ?? ""
                let taskRef = note.userInfo?["taskRef"] as? String
                var tx = Transaction()
                tx.animation = nil
                withTransaction(tx) {
                    if workspace.isSettingsMode {
                        workspace.exitSettings()
                    }
                    if let taskRef, !taskRef.isEmpty {
                        if let task = store.allTasks.first(where: { $0.taskRef == taskRef }) {
                            workspace.open(task: task, store: store, placement: .currentPane)
                        } else {
                            store.beginSelection(taskRef, executionRef: nil)
                        }
                    } else if kind == "cruiseProposal" {
                        workspace.openFlywheel(placement: .currentPane)
                    }
                }
            }
            .onChange(of: proxy.size.width) { workspace.updateWindowWidth($0) }
            .onChange(of: store.selectedRef) { _ in workspace.followSelection(store: store) }
            .onChange(of: workspace.activeTabHasWebPreview) { _, hasPreview in
                if !hasPreview && webPreview.isInspectMode {
                    webPreview.setInspectMode(false)
                }
            }
            .onChange(of: workspace.openWebPreviewPaneIDs) { _, openIDs in
                webPreview.reconcileOpenPaneTabs(keeping: openIDs)
            }
            .modifier(RemotePreviewCommandObserver(store: store, workspace: workspace, webPreview: webPreview))
        }
        .background(FullSizeContentConfigurator())
        .background {
            if workspace.activeTabHasWebPreview {
                Button("") {
                    webPreview.toggleInspectMode()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            }
        }
        .onExitCommand {
            if listPopover != nil {
                listPopover = nil
            } else if workspace.isSettingsMode {
                var tx = Transaction()
                tx.animation = nil
                withTransaction(tx) { workspace.exitSettings() }
            } else if store.selectedRef != nil {
                store.clearSelection()
            }
        }
    }

    // MARK: - Header

    private var topBar: some View {
        let pinnedSidebar = workspace.sidebarVisible && !workspace.usesOverlaySidebar

        return HStack(spacing: 0) {
            // Sidebar zone: traffic lights + 3 tools (筛选 / 搜索 / 折叠展开), bounded to sidebar width.
            HStack(spacing: 0) {
                WindowDragRegion().frame(width: 84)
                if pinnedSidebar {
                    WindowDragRegion()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                HStack(spacing: 4) {
                    if !workspace.isSettingsMode {
                        ToolbarIconButton(system: "line.3.horizontal.decrease", size: 13.5,
                                          help: "筛选与排序",
                                          active: listPopover == .options
                                            || store.projectFilter != nil
                                            || store.hostFilter != nil
                                            || store.view != .recent
                                            || store.timeWindow != .all
                                            || store.executionOrder != .activity) {
                            listPopover = listPopover == .options ? nil : .options
                        }
                        .accessibilityLabel("筛选与排序")

                        ToolbarIconButton(system: "magnifyingglass", size: 13,
                                          help: workspace.isFocusedPaneMemory ? "搜索记忆  ⌘F" : "搜索会话  ⌘F",
                                          active: workspace.searchVisible) {
                            if workspace.isFocusedPaneMemory {
                                NotificationCenter.default.post(name: .loopFocusMemorySearch, object: nil)
                            } else {
                                toggleSidebarSearch()
                            }
                        }
                        .keyboardShortcut("f", modifiers: .command)
                        .accessibilityLabel(workspace.isFocusedPaneMemory ? "搜索记忆" : "搜索会话")
                    }

                    ToolbarIconButton(system: "sidebar.left", size: 14,
                                      help: workspace.sidebarVisible ? "收起侧边栏  ⌘\\" : "展开侧边栏  ⌘\\",
                                      active: workspace.sidebarVisible) {
                        workspace.toggleSidebar()
                    }
                    .keyboardShortcut("\\", modifiers: .command)
                    .accessibilityLabel(workspace.sidebarVisible ? "收起侧边栏" : "展开侧边栏")
                }
                .padding(.trailing, 8)
            }
            .frame(width: pinnedSidebar ? DS.Metric.workspaceSidebarWidth : nil, alignment: .leading)

            // Main content zone: Chrome-style tabs flush with toolbar active buttons (y = 9pt)
            // and seamlessly joining the workspace canvas below.
            HStack(spacing: 0) {
                GeometryReader { tabZoneGeo in
                    let leadingInset: CGFloat = pinnedSidebar ? 0 : 6
                    let layout = WorkspaceTabStrip.computeLayout(
                        tabCount: workspace.tabs.count,
                        availableWidth: max(0, tabZoneGeo.size.width - leadingInset)
                    )
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            WindowDragRegion()
                                .frame(height: 9)
                            HStack(spacing: 0) {
                                if leadingInset > 0 {
                                    WindowDragRegion()
                                        .frame(width: leadingInset, height: 35)
                                }
                                WorkspaceTabStrip(
                                    store: store,
                                    workspace: workspace,
                                    layout: layout,
                                    flushLeadingEdge: pinnedSidebar,
                                    webPreviewTitleRevision: webPreview.titleRevision
                                )
                                .frame(width: layout.stripWidth, height: 35, alignment: .bottomLeading)
                            }
                        }
                        .frame(
                            width: layout.stripWidth + leadingInset,
                            height: DS.Metric.contentHeaderHeight,
                            alignment: .bottomLeading
                        )

                        WindowDragRegion()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                WindowDragRegion()
                    .frame(width: 36)
                    .frame(maxHeight: .infinity)

                HStack(spacing: 4) {
                    if updateManager.availableRelease != nil || updateManager.phase != .idle {
                        AppUpdatePill(manager: updateManager)
                            .padding(.trailing, 4)
                    }

                    ToolbarIconButton(system: "plus", size: 13.5,
                                      help: "新建 Loop  ⌘T") {
                        workspace.newTab()
                    }
                    .keyboardShortcut("t", modifiers: .command)
                    .accessibilityLabel("新建 Loop")

                    ToolbarIconButton(system: "globe", size: 13,
                                      help: "新建设计预览标签页  ⌘⇧B",
                                      active: workspace.activeTabHasWebPreview) {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        tx.animation = nil
                        let paneID = withTransaction(tx) {
                            workspace.openDesignPreviewTab()
                        }
                        webPreview.activateTab(id: paneID)
                    }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
                    .accessibilityLabel("网页预览")

                    ToolbarIconButton(system: "rectangle.split.2x1", size: 12.5,
                                      help: workspace.activeTabHasSplit ? "关闭左右分屏  ⌘D" : "左右分屏  ⌘D",
                                      active: workspace.activeTabHasSplit) {
                        workspace.toggleSplit()
                    }
                    .keyboardShortcut("d", modifiers: .command)
                    .accessibilityLabel("切换左右分屏")

                    ToolbarIconButton(system: "gearshape",
                                      help: workspace.isSettingsMode ? "退出设置  ⌘," : "设置  ⌘,",
                                      active: workspace.isSettingsMode) {
                        SettingsOpener.open()
                    }
                    .captureGeometry("settings")
                }
                .fixedSize()
                .padding(.trailing, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: DS.Metric.contentHeaderHeight)
        .captureGeometry("header")
        .background {
            ZStack {
                DS.Palette.canvas
                WindowDragRegion()
            }
        }
    }

    private func toggleSidebarSearch() {
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            if !workspace.sidebarVisible {
                workspace.toggleSidebar()
                workspace.searchVisible = true
            } else {
                workspace.searchVisible.toggle()
            }
        }
    }

    // MARK: - Overlays

    /// Narrow window + split: the sidebar floats above the canvas as a drawer instead of
    /// squeezing both panes. The dimmed backdrop dismisses it.
    private func overlaySidebar(_ proxy: GeometryProxy) -> some View {
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.16)
                .contentShape(Rectangle())
                .onTapGesture {
                    workspace.dismissOverlaySidebar()
                }
                .padding(.top, DS.Metric.contentHeaderHeight)

            SidebarView(store: store, workspace: workspace)
                .frame(width: DS.Metric.workspaceSidebarWidth,
                       height: max(0, proxy.size.height - DS.Metric.contentHeaderHeight - 12))
                .loopPopoverGlassSurface(cornerRadius: DS.Glass.cornerRadius)
                .padding(.top, DS.Metric.contentHeaderHeight + 6)
                .padding(.leading, 6)
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var popoverOverlay: some View {
        if let popover = listPopover {
            ZStack(alignment: .topLeading) {
                Color.clear.contentShape(Rectangle())
                    .onTapGesture { listPopover = nil }
                Group {
                    switch popover {
                    case .archive: LocalArchiveView(store: store)
                    case .options: FilterPopover(store: store)
                    }
                }
                .loopPopoverGlassSurface(cornerRadius: DS.Glass.cornerRadius)
                .padding(.leading, popover == .archive ? 12 : 96)
                .padding(.top, DS.Metric.contentHeaderHeight)
            }
            .ignoresSafeArea()
            .background {
                Button("Close list options", action: { listPopover = nil })
                    .keyboardShortcut(.cancelAction)
                    .hidden()
                    .accessibilityHidden(true)
            }
        }
    }
}

// MARK: - App update pill

/// Compact header affordance: only shown while a newer release exists or an
/// install is in flight/failed. Quiet by default, never a modal interruption.
private struct AppUpdatePill: View {
    @ObservedObject var manager: AppUpdateManager
    @State private var hovering = false

    private var isBusy: Bool {
        switch manager.phase {
        case .downloading, .verifying, .installing: return true
        case .idle, .failed: return false
        }
    }

    private var isFailed: Bool {
        if case .failed = manager.phase { return true }
        return false
    }

    private var label: String {
        switch manager.phase {
        case .idle: return "有新版本 · 点击一键更新"
        case .downloading: return "下载中…"
        case .verifying: return "校验中…"
        case .installing: return "正在安装重启…"
        case .failed: return "更新失败，点击重试"
        }
    }

    private var foreground: Color {
        if isFailed { return DS.Palette.error }
        if isBusy { return DS.Palette.textSecondary }
        return DS.Palette.accent
    }

    private var background: Color {
        if isFailed { return DS.Palette.error.opacity(hovering ? 0.20 : 0.12) }
        if isBusy { return DS.Palette.surfaceSecondary }
        return DS.Palette.accent.opacity(hovering ? 0.20 : 0.12)
    }

    private var helpText: String {
        let version = manager.availableRelease.map { "Loop \($0.version) (build \($0.build))" }
        switch manager.phase {
        case .idle, .downloading, .verifying, .installing:
            guard let release = manager.availableRelease else { return "Loop 更新" }
            let title = version ?? release.version
            let notes = release.notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return notes.isEmpty ? title : "\(title)\n\(notes)"
        case .failed(let message):
            return version.map { "\($0)\n\(message)" } ?? message
        }
    }

    var body: some View {
        Button(action: { manager.installUpdate() }) {
            HStack(spacing: 6) {
                if isBusy {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: isFailed ? "exclamationmark.triangle.fill"
                                               : "arrow.down.circle.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                Text(label)
                    .interfaceFont(size: 11.5, weight: .semibold)
                    .lineLimit(1)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(background)
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(foreground.opacity(isBusy ? 0.10 : 0.18),
                                            lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .onHover { hovering = $0 }
        .help(helpText)
        .accessibilityLabel(label)
        .accessibilityHint(helpText)
    }
}

// MARK: - Chrome pieces

struct ConnectivityStrip: View {
    @ObservedObject var store: MonitorStore
    let note: String

    private var color: Color {
        switch store.connection7 {
        case .connected: return DS.Palette.success
        case .degraded: return DS.Palette.stale
        case .offline: return DS.Palette.error
        }
    }

    private var glyph: StatusGlyph {
        store.connection7 == .offline ? .squareCross : .triangle
    }

    var body: some View {
        HStack(spacing: 8) {
            StatusGlyphView(glyph: glyph, color: color, size: 11)
            Text(note)
                .interfaceFont(size: 11.5, weight: .semibold)
                .foregroundStyle(DS.Palette.textPrimary)
            if let detail = store.connectivityDetail {
                Text(detail)
                    .interfaceFont(size: 11.5)
                    .foregroundStyle(DS.Palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let tail = store.connectivityTail {
                Text(tail)
                    .font(DS.Font.mono(10))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: DS.Metric.connectivityStripHeight)
        .background(color.opacity(0.08))
        .overlay(alignment: .bottom) { Rectangle().fill(color.opacity(0.25)).frame(height: 1) }
    }
}

/// Selectively rounded corners (macOS 13 has no `UnevenRoundedRectangle`).
struct PanelShape: InsettableShape {
    enum Corner { case topLeft, topRight, bottomLeft, bottomRight }

    let radius: CGFloat
    let corners: Set<Corner>
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let rect = rect.insetBy(dx: inset, dy: inset)
        var path = Path()
        let cornerRadius = max(0, min(radius - inset, min(rect.width, rect.height) / 2))
        let topLeft = corners.contains(.topLeft) ? cornerRadius : 0
        let topRight = corners.contains(.topRight) ? cornerRadius : 0
        let bottomRight = corners.contains(.bottomRight) ? cornerRadius : 0
        let bottomLeft = corners.contains(.bottomLeft) ? cornerRadius : 0

        path.move(to: CGPoint(x: rect.minX + topLeft, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - topRight, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.maxX - topRight, y: rect.minY + topRight),
                    radius: topRight, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomRight))
        path.addArc(center: CGPoint(x: rect.maxX - bottomRight, y: rect.maxY - bottomRight),
                    radius: bottomRight, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX + bottomLeft, y: rect.maxY))
        path.addArc(center: CGPoint(x: rect.minX + bottomLeft, y: rect.maxY - bottomLeft),
                    radius: bottomLeft, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + topLeft))
        path.addArc(center: CGPoint(x: rect.minX + topLeft, y: rect.minY + topLeft),
                    radius: topLeft, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }

    func inset(by amount: CGFloat) -> PanelShape {
        var copy = self
        copy.inset += amount
        return copy
    }
}

private struct RemotePreviewCommandObserver: ViewModifier {
    @ObservedObject var store: MonitorStore
    let workspace: WorkspaceStore
    let webPreview: WebPreviewStore

    func body(content: Content) -> some View {
        content
            .onReceive(store.$active) { active in
                webPreview.processRemotePreviewCommands(
                    tasks: active + store.recent,
                    monitor: store,
                    workspace: workspace
                )
            }
            .onReceive(store.$recent) { recent in
                webPreview.processRemotePreviewCommands(
                    tasks: store.active + recent,
                    monitor: store,
                    workspace: workspace
                )
            }
    }
}

/// Switches the main window directly into Linear-style inline Settings mode (no popup window).
@MainActor
enum SettingsOpener {
    static var inlineHandler: ((SettingsSection?) -> Void)?

    static func open(section: SettingsSection? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        inlineHandler?(section)
    }
}
