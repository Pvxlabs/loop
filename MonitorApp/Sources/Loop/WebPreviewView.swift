import AppKit
import SwiftUI
import WebKit

/// Codex Desktop & Linear-grade embedded browser pane with zero-pollution Shadow DOM
/// element inspection, single-pane Design Preview Development Mode, and docked task composer.
struct WebPreviewView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    @EnvironmentObject private var dispatch: DispatchStore
    @EnvironmentObject private var webPreview: WebPreviewStore

    let paneID: UUID
    let side: PaneSide
    let isSplit: Bool
    var siblingHasComposer: Bool = false
    var onFocusPane: () -> Void = {}

    @State private var addressInput: String = ""
    @FocusState private var isAddressFocused: Bool
    @State private var swapHovering = false
    @State private var closeSplitHovering = false
    @State private var inspectHovering = false
    @State private var consoleHovering = false
    @State private var viewportHovering = false
    @State private var targetPillHovering = false

    private static let inspectBlue = Color(red: 0.23, green: 0.51, blue: 0.96)

    private var currentTab: WebBrowserTab {
        webPreview.tab(for: paneID)
    }

    private var boundTaskRef: String? {
        webPreview.boundTaskRef(for: paneID)
    }

    private var resolvedBoundTask: ObservedTask? {
        guard let ref = boundTaskRef else { return nil }
        return workspace.resolve(target: .thread(taskRef: ref, executionRef: nil), store: store)
    }

    var body: some View {
        VStack(spacing: 0) {
            navigationToolbar
            Rectangle()
                .fill(DS.Palette.divider)
                .frame(height: 1)

            previewBody

            if !siblingHasComposer {
                Rectangle()
                    .fill(DS.Palette.divider)
                    .frame(height: 1)

                bottomComposerDock
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Palette.surface)
        .onAppear {
            webPreview.activateTab(id: paneID)
            syncAddressFieldFromCurrentTab()
            if currentTab.resolvedURL == nil {
                DispatchQueue.main.async {
                    isAddressFocused = true
                }
            }
        }
        .onChange(of: paneID) { _, newPaneID in
            webPreview.activateTab(id: newPaneID)
            syncAddressFieldFromCurrentTab()
            if webPreview.tab(for: newPaneID).resolvedURL == nil {
                DispatchQueue.main.async {
                    isAddressFocused = true
                }
            }
        }
        .onChange(of: currentTab.urlString) { _, newValue in
            if !isAddressFocused {
                addressInput = newValue
            }
        }
    }

    private func syncAddressFieldFromCurrentTab() {
        addressInput = currentTab.urlString
    }

    // MARK: - Top Navigation Toolbar (Single Compact Bar)

    private var navigationToolbar: some View {
        let tab = currentTab
        let pinCount = webPreview.pins(for: paneID).count
        let errorCount = tab.consoleErrors.count

        return HStack(spacing: 5) {
            HStack(spacing: 2) {
                WebToolbarIconButton(
                    systemName: "chevron.left",
                    size: 11.5,
                    disabled: !tab.canGoBack,
                    help: "后退"
                ) {
                    onFocusPane()
                    webPreview.activateTab(id: paneID)
                    webPreview.goBack(in: paneID)
                }

                WebToolbarIconButton(
                    systemName: "chevron.right",
                    size: 11.5,
                    disabled: !tab.canGoForward,
                    help: "前进"
                ) {
                    onFocusPane()
                    webPreview.activateTab(id: paneID)
                    webPreview.goForward(in: paneID)
                }

                WebToolbarIconButton(
                    systemName: tab.isLoading ? "xmark" : "arrow.clockwise",
                    size: 11.5,
                    disabled: tab.resolvedURL == nil && !tab.isLoading,
                    help: tab.isLoading ? "停止加载" : "刷新"
                ) {
                    onFocusPane()
                    webPreview.activateTab(id: paneID)
                    webPreview.reloadOrStop(in: paneID)
                }
            }

            inspectModeCapsule(pinCount: pinCount, hasLoadedPage: tab.resolvedURL != nil)

            addressBarField(tab: tab)

            viewportPresetMenu(current: tab.viewportPreset)

            consoleErrorCapsule(errorCount: errorCount, tab: tab)

            WebToolbarIconButton(
                systemName: "arrow.up.right.square",
                size: 12,
                disabled: tab.resolvedURL == nil,
                help: "在系统浏览器中打开"
            ) {
                webPreview.openInExternalBrowser(in: paneID)
            }

            if isSplit {
                Rectangle()
                    .fill(DS.Palette.divider)
                    .frame(width: 1, height: 14)
                    .padding(.horizontal, 2)

                HStack(spacing: 2) {
                    Button {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        tx.animation = nil
                        withTransaction(tx) { workspace.swapPanes() }
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(swapHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                            .frame(width: 25, height: 25)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(swapHovering ? DS.Palette.hover : Color.clear)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .onHover { swapHovering = $0 }
                    .help("切换左右分屏")

                    Button {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        tx.animation = nil
                        withTransaction(tx) { workspace.closeSplit(side: side) }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(closeSplitHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                            .frame(width: 25, height: 25)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(closeSplitHovering ? DS.Palette.hover : Color.clear)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .onHover { closeSplitHovering = $0 }
                    .help("关闭此分屏")
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(DS.Palette.surface)
    }

    private func inspectModeCapsule(pinCount: Int, hasLoadedPage: Bool) -> some View {
        let armed = webPreview.isInspectMode && webPreview.activeTabID == paneID
        let hasPins = pinCount > 0
        let fgColor: Color = {
            if !hasLoadedPage { return DS.Palette.textTertiary }
            if armed { return Self.inspectBlue }
            if hasPins { return DS.Palette.textPrimary }
            return inspectHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary
        }()
        let bgColor: Color = {
            if armed { return Self.inspectBlue.opacity(inspectHovering ? 0.20 : 0.14) }
            if hasPins { return Self.inspectBlue.opacity(inspectHovering ? 0.12 : 0.08) }
            return inspectHovering && hasLoadedPage ? DS.Palette.hover : DS.Palette.surfaceSecondary
        }()
        let strokeColor: Color = {
            if armed { return Self.inspectBlue.opacity(0.55) }
            if hasPins { return Self.inspectBlue.opacity(0.32) }
            return DS.Palette.border.opacity(0.85)
        }()

        return Button {
            onFocusPane()
            withAnimation(.snappy(duration: 0.10)) {
                webPreview.toggleInspectMode(in: paneID)
            }
        } label: {
            HStack(spacing: 4.5) {
                Image(systemName: "cursorarrow.rays")
                    .font(.system(size: 11, weight: armed ? .semibold : .medium))
                Text(hasPins ? "提出修改 · \(pinCount)" : "提出修改")
                    .interfaceFont(size: 11.5, weight: armed || hasPins ? .medium : .regular)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .foregroundStyle(fgColor)
            .padding(.horizontal, 9)
            .frame(height: 25)
            .background(Capsule().fill(bgColor))
            .overlay(Capsule().strokeBorder(strokeColor, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!hasLoadedPage)
        .onHover { inspectHovering = $0 }
        .help("提出修改  ⌘⇧C")
        .accessibilityLabel(hasPins ? "提出修改，已标记 \(pinCount) 处" : "提出修改")
    }

    private func addressBarField(tab: WebBrowserTab) -> some View {
        ZStack(alignment: .bottomLeading) {
            HStack(spacing: 6) {
                Image(systemName: tab.resolvedURL?.scheme == "https" ? "lock.fill" : "globe")
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(DS.Palette.textTertiary)

                TextField("输入网址或端口（如 :3403）", text: $addressInput)
                    .textFieldStyle(.plain)
                    .font(DS.Font.mono(11.5))
                    .foregroundStyle(DS.Palette.textPrimary)
                    .focused($isAddressFocused)
                    .onSubmit {
                        onFocusPane()
                        webPreview.activateTab(id: paneID)
                        webPreview.navigate(to: addressInput, in: paneID)
                        isAddressFocused = false
                    }

                if !addressInput.isEmpty && isAddressFocused {
                    Button {
                        addressInput = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 25)

            if tab.isLoading {
                GeometryReader { geo in
                    let pct = max(0.06, min(1.0, tab.estimatedProgress))
                    Rectangle()
                        .fill(Self.inspectBlue)
                        .frame(width: geo.size.width * pct, height: 1.5)
                        .frame(maxHeight: .infinity, alignment: .bottomLeading)
                        .animation(.easeOut(duration: 0.12), value: pct)
                }
                .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 25)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(DS.Palette.surfaceSecondary)
        )
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    isAddressFocused ? DS.Palette.accent.opacity(0.55) : DS.Palette.border.opacity(0.85),
                    lineWidth: 1
                )
        )
    }

    private func viewportPresetMenu(current: WebViewportPreset) -> some View {
        let isConstrained = current != .responsive
        return Menu {
            ForEach(WebViewportPreset.allCases) { preset in
                Button {
                    withAnimation(.snappy(duration: 0.12)) {
                        webPreview.setViewportPreset(preset, for: paneID)
                    }
                } label: {
                    if preset == current {
                        Label(preset.title, systemImage: "checkmark")
                    } else {
                        Label(preset.title, systemImage: preset.symbolName)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: current.symbolName)
                    .font(.system(size: 11, weight: .regular))
                if isConstrained {
                    Text(current.shortLabel)
                        .font(DS.Font.mono(10.5))
                        .monospacedDigit()
                }
            }
            .foregroundStyle(isConstrained ? DS.Palette.accent : (viewportHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary))
            .padding(.horizontal, isConstrained ? 7 : 6)
            .frame(height: 25)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isConstrained
                            ? DS.Palette.accent.opacity(0.11)
                            : (viewportHovering ? DS.Palette.hover : Color.clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isConstrained ? DS.Palette.accent.opacity(0.32) : Color.clear,
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { viewportHovering = $0 }
        .help("视口尺寸：\(current.title)")
    }

    private func consoleErrorCapsule(errorCount: Int, tab: WebBrowserTab) -> some View {
        let hasErrors = errorCount > 0
        let attached = webPreview.attachConsoleErrors && hasErrors
        let fgColor: Color = {
            if attached { return DS.Palette.error }
            if hasErrors { return DS.Palette.warning }
            return consoleHovering ? DS.Palette.textSecondary : DS.Palette.textTertiary
        }()
        let bgColor: Color = {
            if attached { return DS.Palette.error.opacity(0.14) }
            if hasErrors { return DS.Palette.warning.opacity(0.11) }
            return consoleHovering ? DS.Palette.hover : Color.clear
        }()
        let borderColor: Color = {
            if attached { return DS.Palette.error.opacity(0.42) }
            if hasErrors { return DS.Palette.warning.opacity(0.30) }
            return Color.clear
        }()
        let tooltip: String = {
            guard hasErrors else { return "Console 无报错" }
            let latest = tab.consoleErrors.last?.message ?? ""
            let stateText = attached ? "已勾选随指令附带（点击取消）" : "点击勾选随指令附带 Console 报错"
            return latest.isEmpty ? stateText : "\(stateText)\n最新：\(latest)"
        }()

        return Button {
            onFocusPane()
            webPreview.activateTab(id: paneID)
            guard hasErrors else { return }
            withAnimation(.snappy(duration: 0.10)) {
                webPreview.attachConsoleErrors.toggle()
            }
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: attached ? "checkmark.circle.fill" : (hasErrors ? "exclamationmark.triangle.fill" : "exclamationmark.triangle"))
                    .font(.system(size: 10.5, weight: .medium))
                if hasErrors {
                    Text("\(errorCount)")
                        .font(DS.Font.mono(10.5, weight: .medium))
                        .monospacedDigit()
                }
            }
            .foregroundStyle(fgColor)
            .padding(.horizontal, hasErrors ? 7 : 6)
            .frame(height: 25)
            .background(Capsule().fill(bgColor))
            .overlay(Capsule().strokeBorder(borderColor, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { consoleHovering = $0 }
        .help(tooltip)
        .contextMenu {
            if hasErrors {
                Button(webPreview.attachConsoleErrors ? "取消附带 Console 报错" : "提交时附带 Console 报错") {
                    webPreview.attachConsoleErrors.toggle()
                }
                Button("复制 Console 报错") {
                    let text = tab.consoleErrors
                        .map { "[\($0.level)] \($0.message)\($0.source.map { " (\($0))" } ?? "")" }
                        .joined(separator: "\n")
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(text, forType: .string)
                }
                Divider()
                Button("清空报错记录") {
                    webPreview.clearActiveConsoleErrors(for: paneID)
                }
            }
        }
    }

    // MARK: - Preview Canvas (Clean Blank Surface vs Live WKWebView)

    @ViewBuilder
    private var previewBody: some View {
        let tab = currentTab
        VStack(spacing: 0) {
            if let err = tab.errorMessage, !err.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DS.Palette.error)
                    Text(err)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    if tab.resolvedURL != nil {
                        Button("重试") {
                            webPreview.reloadOrStop(in: paneID)
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.metaEmphasis)
                        .foregroundStyle(DS.Palette.accent)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(DS.Palette.error.opacity(0.07))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(DS.Palette.error.opacity(0.18)).frame(height: 1)
                }
            }

            if tab.resolvedURL == nil {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(DS.Palette.surface)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onFocusPane()
                        webPreview.activateTab(id: paneID)
                    }
            } else {
                GeometryReader { geo in
                    let constrainedWidth: CGFloat? = {
                        guard let targetWidth = tab.viewportPreset.fixedWidth,
                              geo.size.width > targetWidth + 16 else {
                            return nil
                        }
                        return targetWidth
                    }()
                    let hostWidth = max(0, constrainedWidth ?? geo.size.width)

                    ZStack {
                        WebPreviewWebViewHost(
                            store: webPreview,
                            tabID: tab.id
                        )
                        .frame(width: hostWidth, height: max(0, geo.size.height))
                        .background(DS.Palette.surface)
                        .overlay(alignment: .leading) {
                            if constrainedWidth != nil {
                                Rectangle().fill(DS.Palette.border).frame(width: 1)
                            }
                        }
                        .overlay(alignment: .trailing) {
                            if constrainedWidth != nil {
                                Rectangle().fill(DS.Palette.border).frame(width: 1)
                            }
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .background(constrainedWidth != nil ? DS.Palette.canvas : DS.Palette.surface)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Docked Bottom Task Composer

    private var bottomComposerDock: some View {
        let task = resolvedBoundTask
        let resolving = (boundTaskRef != nil && task == nil)
        let threadKey = task.map { store.threadIdentity(for: $0) } ?? "design-preview-new::\(paneID.uuidString)"

        return PaneComposerView(
            store: store,
            targetTask: task,
            explicitWebTabID: paneID,
            isTargetResolving: resolving,
            trailingAccessory: AnyView(previewTargetPill(task: task, isResolving: resolving)),
            onTaskCreated: { createdRef in
                webPreview.bindTask(createdRef, to: paneID)
            },
            onFocus: {
                onFocusPane()
                webPreview.activateTab(id: paneID)
            }
        )
        .id(threadKey)
        .background(DS.Palette.surface)
    }

    private var availableTargetProjects: [String] {
        switch dispatch.selectedTarget {
        case .local:
            return dispatch.localProjects
        case .ssh:
            return dispatch.currentHostProfile?.recentProjects ?? []
        }
    }

    private func previewTargetPill(task: ObservedTask?, isResolving: Bool) -> some View {
        let recentThreads = Array(workspace.sidebarThreads(store: store).prefix(8))
        let selectedProjectName: String? = {
            let trimmed = dispatch.selectedProject.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return (trimmed as NSString).lastPathComponent
        }()

        return Menu {
            if let ref = boundTaskRef {
                if !isSplit {
                    Button {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        tx.animation = nil
                        withTransaction(tx) {
                            workspace.splitDesignPreviewWithConversation(taskRef: ref)
                        }
                    } label: {
                        Label("在左侧分屏查看对话", systemImage: "rectangle.split.2x1")
                    }
                }
                if let task {
                    Button {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        tx.animation = nil
                        withTransaction(tx) {
                            workspace.open(task: task, store: store, placement: .newTab)
                        }
                    } label: {
                        Label("在新标签页查看对话", systemImage: "plus.square.on.square")
                    }
                }
                Divider()
                Button {
                    webPreview.unbindTask(for: paneID)
                } label: {
                    Label("切换为新建任务", systemImage: "plus.bubble")
                }
            } else {
                Section("运行主机") {
                    Button {
                        dispatch.selectedTarget = .local
                        Task { await dispatch.probeSelectedTargetIfNeeded() }
                    } label: {
                        Label(
                            "此计算机",
                            systemImage: dispatch.selectedTarget == .local ? "checkmark" : "laptopcomputer"
                        )
                    }
                    ForEach(dispatch.hosts) { host in
                        Button {
                            dispatch.selectedTarget = .ssh(alias: host.alias)
                            Task { await dispatch.probeSelectedTargetIfNeeded() }
                        } label: {
                            let selected = dispatch.selectedTarget == .ssh(alias: host.alias)
                            Label(host.alias, systemImage: selected ? "checkmark" : "network")
                        }
                    }
                }

                let projects = availableTargetProjects
                if !projects.isEmpty {
                    Menu("工作目录") {
                        Button {
                            dispatch.selectedProject = ""
                        } label: {
                            Label(
                                "自动路由",
                                systemImage: dispatch.selectedProject.isEmpty ? "checkmark" : "sparkles"
                            )
                        }
                        Divider()
                        ForEach(projects, id: \.self) { path in
                            let leaf = (path as NSString).lastPathComponent
                            Button {
                                dispatch.selectedProject = path
                            } label: {
                                Label(
                                    leaf,
                                    systemImage: dispatch.selectedProject == path ? "checkmark" : "folder"
                                )
                            }
                        }
                    }
                }
            }

            if !recentThreads.isEmpty {
                Divider()
                Menu("关联已有会话") {
                    ForEach(recentThreads) { thread in
                        Button {
                            webPreview.bindTask(thread.task.taskRef, to: paneID)
                        } label: {
                            let isCurrent = task.map { store.threadIdentity(for: $0) == thread.id } ?? false
                            Label(
                                thread.title,
                                systemImage: isCurrent ? "checkmark" : "bubble.left.and.bubble.right"
                            )
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4.5) {
                if let task {
                    StatusGlyphView(
                        glyph: store.status(of: task).glyph,
                        color: store.status(of: task).color,
                        size: 9
                    )
                    Text(store.threadTitle(for: task))
                        .interfaceFont(size: 11, weight: .medium)
                        .foregroundStyle(targetPillHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 132, alignment: .leading)
                } else if isResolving {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.6)
                        .frame(width: 10, height: 10)
                    Text("连接中…")
                        .interfaceFont(size: 11, weight: .regular)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                } else {
                    Image(systemName: dispatch.selectedTarget.isSSH ? "network" : "laptopcomputer")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(targetPillHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                    Text(
                        selectedProjectName.map { "\(dispatch.selectedTarget.displayName) · \($0)" }
                            ?? dispatch.selectedTarget.displayName
                    )
                    .interfaceFont(size: 11, weight: .regular)
                    .foregroundStyle(targetPillHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 140, alignment: .leading)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                Capsule()
                    .fill(targetPillHovering ? Color.primary.opacity(0.06) : Color.clear)
            )
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { targetPillHovering = $0 }
        .help(task != nil ? "当前关联会话（点击可分屏查看或切换为新任务）" : "目标运行主机与工作目录")
    }
}

// MARK: - Compact Toolbar Icon Button

private struct WebToolbarIconButton: View {
    let systemName: String
    var size: CGFloat = 12
    var disabled: Bool = false
    let help: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(
                    disabled
                        ? DS.Palette.textTertiary.opacity(0.45)
                        : (hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                )
                .frame(width: 25, height: 25)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(!disabled && hovering ? DS.Palette.hover : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(disabled)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Persistent WKWebView NSViewRepresentable Host & Deterministic Slot Coordinator

/// Arbitrates exclusive AppKit `NSView` ownership for each reusable `WKWebView` across pane swaps,
/// split promotions, and workspace tab switches. Prevents a dying outgoing `NSViewRepresentable`
/// from stealing the `WKWebView` back during its final pre-dismantle `updateNSView` pass.
@MainActor
final class WebPreviewSlotCoordinator {
    static let shared = WebPreviewSlotCoordinator()

    private final class WeakSlot {
        weak var slot: WebPreviewWebViewHost.WebPreviewSlotView?
        init(_ slot: WebPreviewWebViewHost.WebPreviewSlotView) { self.slot = slot }
    }

    private var slotsByWebView: [ObjectIdentifier: [WeakSlot]] = [:]

    func register(_ slot: WebPreviewWebViewHost.WebPreviewSlotView, for webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        var list = (slotsByWebView[key] ?? []).filter { $0.slot != nil && !$0.slot!.isDismantled }
        // Preserve registration order so a late updateNSView on an outgoing slot never outranks
        // a newly mounted incoming slot.
        if !list.contains(where: { $0.slot === slot }) {
            list.append(WeakSlot(slot))
        }
        slotsByWebView[key] = list
        reconcile(webView: webView)
    }

    func unregister(_ slot: WebPreviewWebViewHost.WebPreviewSlotView, for webView: WKWebView?) {
        guard let webView else { return }
        let key = ObjectIdentifier(webView)
        let list = (slotsByWebView[key] ?? []).filter {
            guard let existing = $0.slot else { return false }
            return existing !== slot && !existing.isDismantled
        }
        if list.isEmpty {
            slotsByWebView.removeValue(forKey: key)
        } else {
            slotsByWebView[key] = list
        }
        reconcile(webView: webView)
    }

    func reconcile(webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        let liveSlots = (slotsByWebView[key] ?? []).compactMap(\.slot).filter { !$0.isDismantled }
        if liveSlots.isEmpty {
            slotsByWebView.removeValue(forKey: key)
            return
        }
        slotsByWebView[key] = liveSlots.map(WeakSlot.init)

        if let visibleWindowed = liveSlots.last(where: { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }) {
            visibleWindowed.attachHostedWebView(webView)
        } else if let anyWindowed = liveSlots.last(where: { $0.window != nil }) {
            anyWindowed.attachHostedWebView(webView)
        } else if webView.window == nil, let pending = liveSlots.last {
            pending.attachHostedWebView(webView)
        }
    }
}

struct WebPreviewWebViewHost: NSViewRepresentable {
    let store: WebPreviewStore
    let tabID: UUID

    func makeNSView(context: Context) -> WebPreviewSlotView {
        let slot = WebPreviewSlotView()
        slot.setDesiredWebView(store.webView(for: tabID))
        return slot
    }

    func updateNSView(_ slot: WebPreviewSlotView, context: Context) {
        slot.setDesiredWebView(store.webView(for: tabID))
    }

    static func dismantleNSView(_ slot: WebPreviewSlotView, coordinator: ()) {
        slot.dismantle()
    }

    final class WebPreviewSlotView: NSView {
        private(set) var isDismantled = false
        private weak var desiredWebView: WKWebView?
        private weak var hostedWebView: WKWebView?

        func setDesiredWebView(_ webView: WKWebView) {
            guard !isDismantled else { return }
            if let previous = desiredWebView, previous !== webView {
                if hostedWebView === previous, previous.superview === self {
                    previous.removeFromSuperview()
                }
                hostedWebView = nil
                WebPreviewSlotCoordinator.shared.unregister(self, for: previous)
            }
            desiredWebView = webView
            WebPreviewSlotCoordinator.shared.register(self, for: webView)
        }

        fileprivate func attachHostedWebView(_ webView: WKWebView) {
            guard !isDismantled else { return }
            if hostedWebView === webView, webView.superview === self {
                if webView.frame != bounds {
                    webView.frame = bounds
                }
                return
            }
            if let previous = hostedWebView, previous !== webView, previous.superview === self {
                previous.removeFromSuperview()
            }
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.autoresizingMask = [.width, .height]
            webView.frame = bounds
            addSubview(webView)
            hostedWebView = webView
            needsLayout = true
            needsDisplay = true
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let webView = desiredWebView {
                WebPreviewSlotCoordinator.shared.reconcile(webView: webView)
            }
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            if let webView = desiredWebView {
                WebPreviewSlotCoordinator.shared.reconcile(webView: webView)
            }
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            if let webView = hostedWebView, webView.superview === self, webView.frame != bounds {
                webView.frame = bounds
            }
        }

        override func layout() {
            super.layout()
            if let webView = hostedWebView, webView.superview === self, webView.frame != bounds {
                webView.frame = bounds
            }
        }

        func dismantle() {
            guard !isDismantled else { return }
            isDismantled = true
            let previous = desiredWebView
            desiredWebView = nil
            if let hosted = hostedWebView, hosted.superview === self {
                hosted.removeFromSuperview()
            }
            hostedWebView = nil
            WebPreviewSlotCoordinator.shared.unregister(self, for: previous)
        }
    }
}
