import AppKit
import SwiftUI
import WebKit

/// Codex Desktop & Linear-grade embedded browser pane with zero-pollution Shadow DOM
/// element inspection, single-pane Design Preview Development Mode, unified glass top bar,
/// and docked task composer.
struct WebPreviewView: View {
    static let toolbarBarHeight: CGFloat = ManagedJobsPanelView<EmptyView>.barHeight
    static let maxTargetLabelTextWidth: CGFloat = 96
    static let maxTargetPillTotalWidth: CGFloat = 136

    static func clampedTargetLabelWidth(for title: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        let measured = (title as NSString).size(withAttributes: [.font: font]).width
        return min(maxTargetLabelTextWidth, max(20, ceil(measured) + 2))
    }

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
    @State private var inspectHovering = false
    @State private var consoleHovering = false
    @State private var viewportHovering = false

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

    static let addressBarPlaceholder = "Search or enter website name"

    private var addressFilterQuery: String {
        let currentURL = currentTab.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let draft = addressInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !draft.isEmpty && draft != currentURL {
            return draft
        }
        return ""
    }

    private var shouldShowLoadedPageSuggestions: Bool {
        currentTab.resolvedURL != nil &&
        isAddressFocused &&
        !webPreview.recentHistory(matching: addressFilterQuery, limit: WebVisitHistoryItem.recentDisplayLimit).isEmpty
    }

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                GlassEffectContainer(spacing: 8) {
                    navigationToolbar
                        .frame(height: Self.toolbarBarHeight)
                        .loopGlassSurface(cornerRadius: DS.Glass.cornerRadius, elevated: false)
                }
                .padding(.top, 10)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

                previewBody

                if !siblingHasComposer {
                    bottomComposerDock
                }
            }

            if shouldShowLoadedPageSuggestions {
                loadedPageHistoryDropdown
                    .padding(.top, 10 + Self.toolbarBarHeight + 6)
                    .padding(.horizontal, 28)
                    .zIndex(20)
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

    // MARK: - Top Unified Glass Toolbar (Matched 1:1 with Task Page Runtime Master Bar)

    private var navigationToolbar: some View {
        let tab = currentTab
        let pinCount = webPreview.pins(for: paneID).count
        let errorCount = tab.consoleErrors.count

        return HStack(spacing: 0) {
            HStack(spacing: 2) {
                WebGlassIconButton(
                    systemName: "chevron.left",
                    iconSize: 11.5,
                    disabled: !tab.canGoBack,
                    help: "后退"
                ) {
                    onFocusPane()
                    webPreview.activateTab(id: paneID)
                    webPreview.goBack(in: paneID)
                }

                WebGlassIconButton(
                    systemName: "chevron.right",
                    iconSize: 11.5,
                    disabled: !tab.canGoForward,
                    help: "前进"
                ) {
                    onFocusPane()
                    webPreview.activateTab(id: paneID)
                    webPreview.goForward(in: paneID)
                }

                WebGlassIconButton(
                    systemName: tab.isLoading ? "xmark" : "arrow.clockwise",
                    iconSize: 11.5,
                    disabled: tab.resolvedURL == nil && !tab.isLoading,
                    help: tab.isLoading ? "停止加载" : "刷新"
                ) {
                    onFocusPane()
                    webPreview.activateTab(id: paneID)
                    webPreview.reloadOrStop(in: paneID)
                }

                inspectModeIconButton(pinCount: pinCount, hasLoadedPage: tab.resolvedURL != nil)
            }
            .padding(.leading, 4)
            .padding(.trailing, 5)

            addressBarField(tab: tab)
                .padding(.trailing, 6)

            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 1, height: 16)

            HStack(spacing: 2) {
                viewportPresetMenu(current: tab.viewportPreset)

                consoleErrorButton(errorCount: errorCount, tab: tab)

                WebGlassIconButton(
                    systemName: "arrow.up.right.square",
                    iconSize: 11.5,
                    disabled: tab.resolvedURL == nil,
                    help: "在系统浏览器中打开"
                ) {
                    webPreview.openInExternalBrowser(in: paneID)
                }

                if isSplit {
                    WebGlassIconButton(
                        systemName: "arrow.left.arrow.right",
                        iconSize: 11.5,
                        help: "切换左右分屏"
                    ) {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        tx.animation = nil
                        withTransaction(tx) { workspace.swapPanes() }
                    }

                    WebGlassIconButton(
                        systemName: "xmark",
                        iconSize: 11,
                        help: "关闭此分屏"
                    ) {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        tx.animation = nil
                        withTransaction(tx) { workspace.closeSplit(side: side) }
                    }
                }
            }
            .padding(.leading, 4)
            .padding(.trailing, 3)
        }
        .frame(maxWidth: .infinity, minHeight: Self.toolbarBarHeight, maxHeight: Self.toolbarBarHeight)
    }

    private func inspectModeIconButton(pinCount: Int, hasLoadedPage: Bool) -> some View {
        let armed = webPreview.isInspectMode && webPreview.activeTabID == paneID
        let hasPins = pinCount > 0
        let fgColor: Color = {
            if !hasLoadedPage { return DS.Palette.textTertiary.opacity(0.45) }
            if armed || hasPins { return Self.inspectBlue }
            return inspectHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary
        }()
        let fillOpacity: Double = {
            if !hasLoadedPage { return 0 }
            if armed { return inspectHovering ? 0.24 : 0.16 }
            if hasPins { return inspectHovering ? 0.16 : 0.10 }
            return 0
        }()
        let helpText = hasPins ? "提出修改（已标记 \(pinCount) 处）  ⌘⇧C" : "提出修改  ⌘⇧C"

        return Button {
            onFocusPane()
            withAnimation(.snappy(duration: 0.10)) {
                webPreview.toggleInspectMode(in: paneID)
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "cursorarrow.rays")
                    .font(.system(size: 12, weight: armed ? .semibold : .regular))
                    .foregroundStyle(fgColor)
                    .shadow(color: armed ? Self.inspectBlue.opacity(0.35) : .clear, radius: 3, y: 0)
                    .frame(width: 26, height: 26)
                    .background(
                        Circle()
                            .fill(
                                (armed || hasPins)
                                    ? Self.inspectBlue.opacity(fillOpacity)
                                    : Color.primary.opacity(!hasLoadedPage ? 0 : (inspectHovering ? 0.08 : 0))
                            )
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(
                                armed ? Self.inspectBlue.opacity(0.42) : Color.clear,
                                lineWidth: 1
                            )
                    )

                if hasPins {
                    Circle()
                        .fill(Self.inspectBlue)
                        .frame(width: 5, height: 5)
                        .offset(x: -3, y: 3)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!hasLoadedPage)
        .onHover { inspectHovering = $0 }
        .help(helpText)
        .accessibilityLabel(hasPins ? "提出修改，已标记 \(pinCount) 处" : "提出修改")
    }

    private func addressLeadingSymbol(for tab: WebBrowserTab) -> String {
        if tab.resolvedURL == nil || isAddressFocused {
            return "magnifyingglass"
        }
        return tab.resolvedURL?.scheme == "https" ? "lock.fill" : "globe"
    }

    private func addressBarField(tab: WebBrowserTab) -> some View {
        ZStack(alignment: .bottomLeading) {
            HStack(spacing: 6) {
                Image(systemName: addressLeadingSymbol(for: tab))
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(DS.Palette.textTertiary)

                TextField(Self.addressBarPlaceholder, text: $addressInput)
                    .textFieldStyle(.plain)
                    .interfaceFont(size: 12, weight: .regular)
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
                            .font(.system(size: 10.5))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 22)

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
        .frame(height: 22)
        .background(
            Capsule()
                .fill(Color.primary.opacity(isAddressFocused ? 0.08 : 0.045))
        )
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(
                    isAddressFocused ? DS.Palette.accent.opacity(0.45) : Color.primary.opacity(0.075),
                    lineWidth: 0.8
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
            if isConstrained {
                HStack(spacing: 3.5) {
                    Image(systemName: current.symbolName)
                        .font(.system(size: 10.5, weight: .regular))
                    Text(current.shortLabel)
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .monospacedDigit()
                }
                .foregroundStyle(DS.Palette.accent)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(Capsule().fill(DS.Palette.accent.opacity(0.12)))
                .overlay(Capsule().strokeBorder(DS.Palette.accent.opacity(0.32), lineWidth: 0.8))
                .contentShape(Capsule())
            } else {
                Image(systemName: current.symbolName)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(viewportHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(
                        Circle()
                            .fill(Color.primary.opacity(viewportHovering ? 0.08 : 0))
                    )
                    .contentShape(Circle())
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { viewportHovering = $0 }
        .help("视口尺寸：\(current.title)")
    }

    private func consoleErrorButton(errorCount: Int, tab: WebBrowserTab) -> some View {
        let hasErrors = errorCount > 0
        let attached = webPreview.attachConsoleErrors && hasErrors
        let fgColor: Color = {
            if attached { return DS.Palette.error }
            if hasErrors { return DS.Palette.warning }
            return consoleHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary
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
            if hasErrors {
                HStack(spacing: 3) {
                    Image(systemName: attached ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .medium))
                    Text("\(errorCount)")
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .monospacedDigit()
                }
                .foregroundStyle(fgColor)
                .padding(.horizontal, 6.5)
                .frame(height: 22)
                .background(
                    Capsule()
                        .fill(attached ? DS.Palette.error.opacity(0.14) : DS.Palette.warning.opacity(0.12))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            attached ? DS.Palette.error.opacity(0.42) : DS.Palette.warning.opacity(0.30),
                            lineWidth: 0.8
                        )
                )
                .contentShape(Capsule())
            } else {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(consoleHovering ? DS.Palette.textSecondary : DS.Palette.textTertiary)
                    .frame(width: 26, height: 26)
                    .background(
                        Circle()
                            .fill(Color.primary.opacity(consoleHovering ? 0.08 : 0))
                    )
                    .contentShape(Circle())
            }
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
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background(DS.Palette.error.opacity(0.07))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(DS.Palette.error.opacity(0.18)).frame(height: 1)
                }
            }

            if tab.resolvedURL == nil {
                blankCanvasCenterHistoryView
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

    // MARK: - Blank Canvas Centered Recent 5 History & Floating Address Suggestions

    private var blankCanvasCenterHistoryView: some View {
        let query = addressInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = webPreview.recentHistory(matching: query, limit: WebVisitHistoryItem.recentDisplayLimit)

        return ZStack {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    onFocusPane()
                    webPreview.activateTab(id: paneID)
                }

            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(query.isEmpty ? "最近访问" : "历史匹配")
                            .interfaceFont(size: 11, weight: .medium)
                            .foregroundStyle(DS.Palette.textTertiary)
                        Spacer(minLength: 8)
                        if query.isEmpty {
                            Button("清空") {
                                withAnimation(.snappy(duration: 0.12)) {
                                    webPreview.clearHistory()
                                }
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .interfaceFont(size: 11, weight: .regular)
                            .foregroundStyle(DS.Palette.textTertiary)
                        }
                    }
                    .padding(.horizontal, 8)

                    VStack(spacing: 2) {
                        ForEach(items) { item in
                            WebHistoryRowButton(
                                item: item,
                                onOpen: {
                                    onFocusPane()
                                    webPreview.activateTab(id: paneID)
                                    addressInput = item.urlString
                                    isAddressFocused = false
                                    webPreview.navigate(to: item.urlString, in: paneID)
                                },
                                onRemove: {
                                    withAnimation(.snappy(duration: 0.12)) {
                                        webPreview.removeHistoryItem(id: item.id)
                                    }
                                }
                            )
                        }
                    }
                }
                .frame(maxWidth: 440)
                .padding(.horizontal, 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DS.Palette.surface)
    }

    private var loadedPageHistoryDropdown: some View {
        let items = webPreview.recentHistory(
            matching: addressFilterQuery,
            limit: WebVisitHistoryItem.recentDisplayLimit
        )
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(items) { item in
                WebHistoryRowButton(
                    item: item,
                    compact: true,
                    onOpen: {
                        onFocusPane()
                        webPreview.activateTab(id: paneID)
                        addressInput = item.urlString
                        isAddressFocused = false
                        webPreview.navigate(to: item.urlString, in: paneID)
                    },
                    onRemove: {
                        withAnimation(.snappy(duration: 0.12)) {
                            webPreview.removeHistoryItem(id: item.id)
                        }
                    }
                )
            }
        }
        .padding(6)
        .frame(maxWidth: 480)
        .loopPopoverGlassSurface(cornerRadius: 12)
    }

    private var bottomComposerDock: some View {
        let task = resolvedBoundTask
        let resolving = (boundTaskRef != nil && task == nil)
        let threadKey = task.map { store.threadIdentity(for: $0) } ?? "design-preview-new::\(paneID.uuidString)"

        return PaneComposerView(
            store: store,
            targetTask: task,
            explicitWebTabID: paneID,
            entrySurface: .designPreview(paneID: paneID, isSplit: isSplit),
            isTargetResolving: resolving,
            trailingAccessory: AnyView(
                PreviewTargetPillButton(
                    store: store,
                    workspace: workspace,
                    dispatch: dispatch,
                    webPreview: webPreview,
                    paneID: paneID,
                    isSplit: isSplit,
                    boundTaskRef: boundTaskRef,
                    task: task,
                    isResolving: resolving
                )
            ),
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
}

// MARK: - Sidebar-Aligned Compact Target / Thread Pill (Pure SwiftUI Layout + Native NSMenu)

private struct PreviewTargetPillButton: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    @ObservedObject var dispatch: DispatchStore
    @ObservedObject var webPreview: WebPreviewStore

    let paneID: UUID
    let isSplit: Bool
    let boundTaskRef: String?
    let task: ObservedTask?
    let isResolving: Bool

    @State private var hovering = false
    @State private var anchorHolder = PopupMenuAnchorHolder()
    @ObservedObject private var turnStore = ConversationTurnStore.shared

    private var isPendingFollowUpActive: Bool {
        guard let task else { return false }
        let threadID = store.threadIdentity(for: task)
        guard let pending = turnStore.pendingFollowUp,
              pending.threadIdentity == threadID,
              let assigned = pending.assignedTaskRef else {
            return false
        }
        return !assigned.isEmpty
    }

    private var availableTargetProjects: [String] {
        switch dispatch.selectedTarget {
        case .local:
            return dispatch.localProjects
        case .ssh:
            return dispatch.currentHostProfile?.recentProjects ?? []
        }
    }

    private var selectedProjectName: String? {
        let trimmed = dispatch.selectedProject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return (trimmed as NSString).lastPathComponent
    }

    private var displayTitle: String {
        if let task {
            return store.threadTitle(for: task)
        }
        if isResolving {
            return "连接中…"
        }
        if let proj = selectedProjectName {
            return "\(dispatch.selectedTarget.displayName) · \(proj)"
        }
        return dispatch.selectedTarget.displayName
    }

    var body: some View {
        let title = displayTitle
        let clampedLabelWidth = WebPreviewView.clampedTargetLabelWidth(for: title)

        return Button {
            presentNativeMenu()
        } label: {
            HStack(spacing: 5) {
                if isPendingFollowUpActive {
                    LayerSpinner(color: DS.Palette.running)
                        .frame(width: 10, height: 10)
                        .frame(width: 12, height: 12)
                } else if let task, (task.stage == "WAITING_INPUT" || task.pendingQuestion != nil) {
                    Image(systemName: "questionmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.warning)
                        .frame(width: 12, height: 12)
                } else if let task {
                    let status = store.status(of: task)
                    StatusGlyphView(
                        glyph: status.glyph,
                        color: status.color,
                        size: 10
                    )
                    .frame(width: 12, height: 12)
                } else if isResolving {
                    LayerSpinner(color: DS.Palette.running)
                        .frame(width: 10, height: 10)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: dispatch.selectedTarget.isSSH ? "network" : "laptopcomputer")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(hovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                        .frame(width: 12, height: 12)
                }

                Text(title)
                    .interfaceFont(size: 11.5, weight: .regular)
                    .foregroundStyle(hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: clampedLabelWidth, alignment: .leading)

                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            .padding(.horizontal, 7)
            .frame(height: 24)
            .frame(maxWidth: WebPreviewView.maxTargetPillTotalWidth)
            .background(
                Capsule()
                    .fill(hovering ? Color.primary.opacity(0.06) : Color.clear)
            )
            .background(PopupMenuAnchorRepresentable(holder: anchorHolder))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .fixedSize()
        .onHover { hovering = $0 }
        .help(
            task.map { "\(store.threadTitle(for: $0))\n点击可分屏查看会话或切换为新建任务" }
                ?? "目标运行主机：\(displayTitle)"
        )
    }

    private func presentNativeMenu() {
        guard let anchorView = anchorHolder.view else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        var retainedActions: [ClosureMenuTarget] = []

        func addAction(
            _ title: String,
            symbol: String? = nil,
            checked: Bool = false,
            to targetMenu: NSMenu = menu,
            handler: @escaping @MainActor () -> Void
        ) {
            let item = NSMenuItem(title: title, action: #selector(ClosureMenuTarget.invoke), keyEquivalent: "")
            let target = ClosureMenuTarget(handler: handler)
            retainedActions.append(target)
            item.target = target
            item.representedObject = target
            if checked {
                item.state = .on
            } else if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
                item.image = img.withSymbolConfiguration(cfg) ?? img
            }
            targetMenu.addItem(item)
        }

        if let ref = boundTaskRef {
            if !isSplit {
                let waitingChoice = task.map { $0.stage == "WAITING_INPUT" || $0.pendingQuestion != nil } ?? false
                addAction(
                    waitingChoice ? "查看待确认选项（左侧分屏）" : "在左侧分屏查看对话",
                    symbol: waitingChoice ? "questionmark.circle" : "rectangle.split.2x1"
                ) {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    tx.animation = nil
                    withTransaction(tx) {
                        workspace.splitDesignPreviewWithConversation(taskRef: ref)
                    }
                }
            }
            if let task {
                addAction("在新标签页查看对话", symbol: "plus.square.on.square") {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    tx.animation = nil
                    withTransaction(tx) {
                        workspace.open(task: task, store: store, placement: .newTab)
                    }
                }
            }
            menu.addItem(.separator())
            addAction("切换为新建任务", symbol: "plus.bubble") {
                webPreview.unbindTask(for: paneID)
            }
        } else {
            let header = NSMenuItem(title: "运行主机", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            addAction("此计算机", symbol: "laptopcomputer", checked: dispatch.selectedTarget == .local) {
                dispatch.selectedTarget = .local
                Task { await dispatch.probeSelectedTargetIfNeeded() }
            }
            for host in dispatch.hosts {
                let selected = dispatch.selectedTarget == .ssh(alias: host.alias)
                addAction(host.alias, symbol: "network", checked: selected) {
                    dispatch.selectedTarget = .ssh(alias: host.alias)
                    Task { await dispatch.probeSelectedTargetIfNeeded() }
                }
            }

            let projects = availableTargetProjects
            if !projects.isEmpty {
                menu.addItem(.separator())
                let projectSubmenu = NSMenu(title: "工作目录")
                projectSubmenu.autoenablesItems = false
                addAction("自动路由", symbol: "sparkles", checked: dispatch.selectedProject.isEmpty, to: projectSubmenu) {
                    dispatch.selectedProject = ""
                }
                projectSubmenu.addItem(.separator())
                for path in projects {
                    let leaf = (path as NSString).lastPathComponent
                    addAction(leaf, symbol: "folder", checked: dispatch.selectedProject == path, to: projectSubmenu) {
                        dispatch.selectedProject = path
                    }
                }
                let subItem = NSMenuItem(title: "工作目录", action: nil, keyEquivalent: "")
                subItem.submenu = projectSubmenu
                menu.addItem(subItem)
            }
        }

        let recentThreads = Array(workspace.sidebarThreads(store: store).prefix(8))
        if !recentThreads.isEmpty {
            menu.addItem(.separator())
            let threadSubmenu = NSMenu(title: "关联已有会话")
            threadSubmenu.autoenablesItems = false
            for thread in recentThreads {
                let isCurrent = task.map { store.threadIdentity(for: $0) == thread.id } ?? false
                addAction(thread.title, symbol: "bubble.left.and.bubble.right", checked: isCurrent, to: threadSubmenu) {
                    webPreview.bindTask(thread.task.taskRef, to: paneID)
                }
            }
            let subItem = NSMenuItem(title: "关联已有会话", action: nil, keyEquivalent: "")
            subItem.submenu = threadSubmenu
            menu.addItem(subItem)
        }

        anchorHolder.retainedTargets = retainedActions
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.height + 4), in: anchorView)
        anchorHolder.retainedTargets = []
    }
}

@MainActor
private final class PopupMenuAnchorHolder {
    weak var view: NSView?
    var retainedTargets: [ClosureMenuTarget] = []
}

private struct PopupMenuAnchorRepresentable: NSViewRepresentable {
    let holder: PopupMenuAnchorHolder

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        holder.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        holder.view = nsView
    }
}

@MainActor
private final class ClosureMenuTarget: NSObject {
    private let handler: @MainActor () -> Void

    init(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
    }

    @objc func invoke() {
        handler()
    }
}

// MARK: - Circular Glass Toolbar Icon Button (Matched 1:1 with PaneFloatingIconButton)

private struct WebGlassIconButton: View {
    let systemName: String
    var iconSize: CGFloat = 11.5
    var active: Bool = false
    var disabled: Bool = false
    let help: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .regular))
                .foregroundStyle(
                    disabled
                        ? DS.Palette.textTertiary.opacity(0.42)
                        : (active || hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                )
                .frame(width: 26, height: 26)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(disabled ? 0 : (active ? 0.12 : (hovering ? 0.08 : 0))))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(disabled)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct WebHistoryRowButton: View {
    let item: WebVisitHistoryItem
    var compact: Bool = false
    let onOpen: () -> Void
    let onRemove: () -> Void

    @State private var hovering = false
    @State private var removeHovering = false

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: item.symbolName)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(hovering ? 0.08 : 0.045))
                )

            Text(item.displayTitle)
                .interfaceFont(size: 12, weight: .medium)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)

            if item.displaySubtitle != item.displayTitle {
                Text(item.displaySubtitle)
                    .font(DS.Font.mono(10.5))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            if hovering {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(removeHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                        .frame(width: 18, height: 18)
                        .background(
                            Circle()
                                .fill(Color.primary.opacity(removeHovering ? 0.10 : 0))
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { removeHovering = $0 }
                .help("移除此条记录")
            } else {
                Text(RelativeTime.ago(since: item.lastVisitedAt))
                    .font(DS.Font.mono(10))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: compact ? 30 : 34)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(hovering ? 0.055 : 0))
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onTapGesture(perform: onOpen)
        .onHover { hovering = $0 }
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
