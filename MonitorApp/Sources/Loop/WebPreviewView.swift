import AppKit
import SwiftUI
import WebKit

/// Codex Desktop & Linear-grade embedded browser pane with zero-pollution Shadow DOM
/// element inspection, multi-tab session persistence, and responsive viewport presets.
struct WebPreviewView: View {
    let workspace: WorkspaceStore
    @EnvironmentObject private var webPreview: WebPreviewStore

    let side: PaneSide
    let isSplit: Bool
    var onFocusPane: () -> Void = {}

    @State private var addressInput: String = ""
    @State private var emptyStateInput: String = ""
    @FocusState private var isAddressFocused: Bool
    @FocusState private var isEmptyAddressFocused: Bool
    @State private var newSubTabHovering = false
    @State private var swapHovering = false
    @State private var closeSplitHovering = false
    @State private var inspectHovering = false
    @State private var consoleHovering = false
    @State private var viewportHovering = false

    private static let inspectBlue = Color(red: 0.23, green: 0.51, blue: 0.96)

    private var activeTab: WebBrowserTab {
        webPreview.activeTab
    }

    var body: some View {
        VStack(spacing: 0) {
            subTabStrip
            Rectangle()
                .fill(DS.Palette.divider)
                .frame(height: 1)

            navigationToolbar
            Rectangle()
                .fill(DS.Palette.divider)
                .frame(height: 1)

            previewBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Palette.surface)
        .onAppear {
            syncAddressFieldFromActiveTab()
            webPreview.refreshListeningPorts()
        }
        .onChange(of: webPreview.activeTabID) { _, _ in
            syncAddressFieldFromActiveTab()
        }
        .onChange(of: activeTab.urlString) { _, newValue in
            if !isAddressFocused {
                addressInput = newValue
            }
        }
    }

    private func syncAddressFieldFromActiveTab() {
        addressInput = activeTab.urlString
    }

    // MARK: - Layer 1: Browser Sub-Tab Bar + Integrated Split Controls

    private var subTabStrip: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(webPreview.tabs) { tab in
                        WebBrowserSubTabChip(
                            tab: tab,
                            isActive: tab.id == webPreview.activeTabID,
                            canClose: webPreview.tabs.count > 1 || tab.resolvedURL != nil,
                            onSelect: {
                                onFocusPane()
                                withAnimation(.snappy(duration: 0.12)) {
                                    webPreview.selectTab(tab.id)
                                }
                            },
                            onClose: {
                                onFocusPane()
                                withAnimation(.snappy(duration: 0.12)) {
                                    webPreview.closeTab(tab.id)
                                }
                            }
                        )
                    }

                    Button {
                        onFocusPane()
                        withAnimation(.snappy(duration: 0.12)) {
                            _ = webPreview.newTab()
                        }
                        isAddressFocused = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(newSubTabHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                            .frame(width: 24, height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(newSubTabHovering ? DS.Palette.hover : Color.clear)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .onHover { newSubTabHovering = $0 }
                    .help("新建预览标签页")
                }
                .padding(.vertical, 5)
            }

            Spacer(minLength: 4)

            if isSplit {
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
                            .frame(width: 26, height: 26)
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
                            .frame(width: 26, height: 26)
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
        .padding(.leading, 10)
        .padding(.trailing, 10)
        .frame(height: DS.Metric.paneHeaderHeight)
        .background(DS.Palette.surface)
    }

    // MARK: - Layer 2: Navigation, Inspect Pill, Address Bar, Viewport & Console

    private var navigationToolbar: some View {
        let tab = activeTab
        let pinCount = webPreview.activePins.count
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
                    webPreview.goBack()
                }

                WebToolbarIconButton(
                    systemName: "chevron.right",
                    size: 11.5,
                    disabled: !tab.canGoForward,
                    help: "前进"
                ) {
                    onFocusPane()
                    webPreview.goForward()
                }

                WebToolbarIconButton(
                    systemName: tab.isLoading ? "xmark" : "arrow.clockwise",
                    size: 11.5,
                    disabled: tab.resolvedURL == nil && !tab.isLoading,
                    help: tab.isLoading ? "停止加载" : "刷新"
                ) {
                    onFocusPane()
                    webPreview.reloadOrStop()
                }
            }

            inspectModeCapsule(pinCount: pinCount, hasLoadedPage: tab.resolvedURL != nil)

            addressBarField(tab: tab)

            viewportPresetMenu(current: tab.viewportPreset)

            consoleErrorCapsule(errorCount: errorCount)

            WebToolbarIconButton(
                systemName: "arrow.up.right.square",
                size: 12,
                disabled: tab.resolvedURL == nil,
                help: "在系统浏览器中打开"
            ) {
                webPreview.openInExternalBrowser()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(DS.Palette.surface)
    }

    private func inspectModeCapsule(pinCount: Int, hasLoadedPage: Bool) -> some View {
        let armed = webPreview.isInspectMode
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
                webPreview.toggleInspectMode()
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
                        webPreview.navigate(to: addressInput)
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
                        webPreview.setViewportPreset(preset)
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

    private func consoleErrorCapsule(errorCount: Int) -> some View {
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
            let latest = activeTab.consoleErrors.last?.message ?? ""
            let stateText = attached ? "已勾选随指令附带（点击取消）" : "点击勾选随指令附带 Console 报错"
            return latest.isEmpty ? stateText : "\(stateText)\n最新：\(latest)"
        }()

        return Button {
            onFocusPane()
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
                    let text = activeTab.consoleErrors
                        .map { "[\($0.level)] \($0.message)\($0.source.map { " (\($0))" } ?? "")" }
                        .joined(separator: "\n")
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(text, forType: .string)
                }
                Divider()
                Button("清空报错记录") {
                    webPreview.clearActiveConsoleErrors()
                }
            }
        }
    }

    // MARK: - Layer 3: Preview Body (Empty Port Launcher vs Live WKWebView Canvas)

    @ViewBuilder
    private var previewBody: some View {
        let tab = activeTab
        if tab.resolvedURL == nil {
            emptyAddressState
        } else {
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
                        Button("重试") {
                            webPreview.reloadOrStop()
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.metaEmphasis)
                        .foregroundStyle(DS.Palette.accent)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(DS.Palette.error.opacity(0.07))
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(DS.Palette.error.opacity(0.18)).frame(height: 1)
                    }
                }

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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var emptyAddressState: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 24)

            HStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(DS.Palette.textTertiary)

                TextField("输入网址或端口（如 :3403）", text: $emptyStateInput)
                    .textFieldStyle(.plain)
                    .font(DS.Font.mono(12.5))
                    .foregroundStyle(DS.Palette.textPrimary)
                    .focused($isEmptyAddressFocused)
                    .onSubmit {
                        submitEmptyAddress()
                    }

                Button {
                    submitEmptyAddress()
                } label: {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(
                            emptyStateInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? DS.Palette.textTertiary
                                : Color.white
                        )
                        .frame(width: 24, height: 24)
                        .background(
                            Circle().fill(
                                emptyStateInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? DS.Palette.surface
                                    : DS.Palette.accent
                            )
                        )
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(emptyStateInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .frame(maxWidth: 380)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(DS.Palette.surfaceSecondary)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isEmptyAddressFocused ? DS.Palette.accent.opacity(0.55) : DS.Palette.border,
                        lineWidth: 1
                    )
            )

            if let errorMessage = activeTab.errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.error)
                    .lineLimit(1)
            }

            HStack(spacing: 6) {
                ForEach(webPreview.listeningLocalPorts, id: \.self) { port in
                    LocalPortQuickPill(port: port) {
                        onFocusPane()
                        emptyStateInput = ""
                        webPreview.navigate(to: ":\(port)")
                    }
                }

                Button {
                    webPreview.refreshListeningPorts()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle().fill(DS.Palette.surfaceSecondary)
                        )
                        .overlay(
                            Circle().strokeBorder(DS.Palette.border.opacity(0.8), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(webPreview.isProbingPorts)
                .help("探测本机活跃端口")
            }

            Spacer(minLength: 24)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DS.Palette.surface)
    }

    private func submitEmptyAddress() {
        let raw = emptyStateInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        onFocusPane()
        webPreview.navigate(to: raw)
        if activeTab.resolvedURL != nil {
            emptyStateInput = ""
        }
    }
}

// MARK: - Browser Sub-Tab Chip & Small Controls

private struct WebBrowserSubTabChip: View {
    let tab: WebBrowserTab
    let isActive: Bool
    let canClose: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var hovering = false
    @State private var closeHovering = false

    var body: some View {
        HStack(spacing: 6) {
            if tab.isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.62)
                    .frame(width: 11, height: 11)
            } else {
                Image(systemName: tab.resolvedURL == nil ? "plus.square.on.square" : "globe")
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(isActive ? DS.Palette.textSecondary : DS.Palette.textTertiary)
            }

            Text(tab.displayTitle)
                .interfaceFont(size: 11.5, weight: isActive ? .medium : .regular)
                .foregroundStyle(isActive ? DS.Palette.textPrimary : (hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 140, alignment: .leading)

            if canClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(closeHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                        .frame(width: 15, height: 15)
                        .background(
                            Circle()
                                .fill(closeHovering ? Color.primary.opacity(0.10) : Color.clear)
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .opacity(isActive || hovering ? 1 : 0)
                .onHover { closeHovering = $0 }
                .help("关闭子标签")
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, canClose ? 5 : 8)
        .frame(height: 25)
        .background(
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .fill(isActive ? DS.Palette.selection : (hovering ? DS.Palette.hover : Color.clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .strokeBorder(isActive ? DS.Palette.border : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { inside in
            hovering = inside
            if !inside { closeHovering = false }
        }
        .help(tab.urlString.isEmpty ? tab.displayTitle : "\(tab.displayTitle)\n\(tab.urlString)")
    }
}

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

private struct LocalPortQuickPill: View {
    let port: Int
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(DS.Palette.success)
                    .frame(width: 5.5, height: 5.5)
                Text(":\(port)")
                    .font(DS.Font.mono(11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(
                Capsule()
                    .fill(hovering ? DS.Palette.hover : DS.Palette.surfaceSecondary)
            )
            .overlay(
                Capsule()
                    .strokeBorder(hovering ? DS.Palette.accent.opacity(0.38) : DS.Palette.border, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help("打开 http://localhost:\(port)")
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
