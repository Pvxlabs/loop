import AppKit
import SwiftUI

/// Central design-token layer.
///
/// Values are read from the Figma source of truth: `LOOP Monitor UI/UX Redesign`
/// (Figma Make, file `gjtQIi4778Yoh5cvRv5gwS`) — `src/index.css` (`:root` / `[data-theme='dark']`)
/// and the "Design Tokens" page of that file. Nothing here is a per-view magic number.
///
/// Typography note: the Figma file lists `Inter` with an `SF Pro` fallback for UI text and
/// `SF Mono` for technical identifiers. This app ships no web fonts, so the UI uses the
/// macOS system font (SF Pro) and every identifier/code/timestamp uses SF Mono via
/// `.monospaced` — the same substitution the design's own font stack requests on macOS.
enum DS {

    // MARK: - Color

    enum Palette {
        /// `--bg` / `--surface`
        static let surface = dynamic(0xFCFCFC, 0x0F1011)
        /// `--canvas`, also the window chrome behind the panes
        static let canvas = dynamic(0xF4F4F5, 0x08090A)
        /// `--sidebar`
        static let sidebar = dynamic(0xF4F4F5, 0x08090A)
        /// `--surface-2`
        static let surfaceSecondary = dynamic(0xF4F4F5, 0x17181A)
        /// `--border`
        static let border = dynamic(0xE4E4E7, 0x23252A)
        /// `--divider`
        static let divider = dynamic(0xEFEFF1, 0x1B1C1F)
        /// `--text-1` (headings & primary UI labels)
        static let textPrimary = dynamic(0x1B1B1F, 0xF7F8F8)
        /// Editorial body prose & list items — lower contrast than headings to eliminate glare
        static let textBody = dynamic(0x42454E, 0xABB0BA)
        /// Inline bold emphasis inside body prose — lifted above body without competing with titles
        static let textBodyStrong = dynamic(0x22242A, 0xD5D9E1)
        /// Quiet code & log blocks — small muted tone matching Thought / execution metadata
        static let codeLogText = dynamic(0x6E727D, 0x7E848F)
        /// `--text-2`
        static let textSecondary = dynamic(0x62626B, 0x8A8F98)
        /// `--text-3`
        static let textTertiary = dynamic(0x8F8F98, 0x62666D)
        /// `--selection`
        static let selection = dynamic(0xECECEF, 0x1C1D21)
        /// `--selection-strong` / `--focus`
        static let accent = dynamic(0x5E6AD2, 0x7C84E8)
        /// `--hover`
        static let hover = dynamic(0xF1F1F3, 0x16171A)
        /// `--synthetic`
        static let synthetic = dynamic(0x9B59D0, 0xB07BE3)
        /// Recessed container surface for the unfocused pane in split-pane mode (structural focus, zero overlay mask)
        static let inactivePaneSurface = dynamic(0xF1F2F5, 0x090A0C)

        // Status colors
        static let running = dynamic(0x5E6AD2, 0x7C84E8)
        static let success = dynamic(0x3D9A64, 0x4CB782)
        static let warning = dynamic(0xD27B1E, 0xF2994A)
        static let error = dynamic(0xD4483E, 0xEB5757)
        static let stale = dynamic(0xB8962A, 0xD8B443)
        static let unknown = dynamic(0x9A9AA3, 0x6B6F76)
    }

    // MARK: - Metrics

    enum Metric {
        /// Figma: "Single 52px unified toolbar".
        static let toolbarHeight: CGFloat = 52
        /// Compact single-line 36px task row.
        static let rowHeight: CGFloat = 36
        static let listHeaderHeight: CGFloat = 40
        static let listGroupHeaderHeight: CGFloat = 32
        static let paginationHeight: CGFloat = 26
        static let inspectorTabsHeight: CGFloat = 34
        static let sidebarItemHeight: CGFloat = 28
        static let sidebarRailWidth: CGFloat = 52
        static let sidebarWidth: CGFloat = 208
        static let listWidthWide: CGFloat = 264
        static let listWidthMedium: CGFloat = 250
        static let listWidthNarrow: CGFloat = 228
        static let windowRadius: CGFloat = 0
        static let panelRadius: CGFloat = 10
        static let blockerRadius: CGFloat = 8
        static let controlRadius: CGFloat = 5
        static let windowMinWidth: CGFloat = 900
        static let windowMinHeight: CGFloat = 600
        static let inspectorMinWidth: CGFloat = 320
        static let inspectorStackThreshold: CGFloat = 760

        /// Figma: the list/inspector panels sit 40pt above the MonitorWindow bottom in
        /// every layout — desktop, Dark Mode, and Compact Window alike.
        static let contentBottomInset: CGFloat = 40
        /// Figma: the read-only RuntimeStatus docks inside that 40pt band, bottom-right.
        static let runtimeStatusBottomInset: CGFloat = 8
        static let runtimeStatusTrailingInset: CGFloat = 12

        /// Unified window header height for macOS 26/27 native traffic-light vertical centering.
        static let contentHeaderHeight: CGFloat = 44

        // MARK: Workspace shell (Linear-style sidebar + tabs + split panes)

        /// One merged Linear-style sidebar replaces the former 52pt rail + 208pt list.
        static let workspaceSidebarWidth: CGFloat = 232
        /// Sidebar top bar (node status, search, new chat) directly under the window header.
        static let sidebarHeaderHeight: CGFloat = 36
        /// Fixed sidebar row geometry: selection never changes height or text metrics.
        static let sidebarRowHeight: CGFloat = 28
        /// Per-pane compact header.
        static let paneHeaderHeight: CGFloat = 36
        /// Floating workspace card.
        static let workspaceCanvasRadius: CGFloat = 10
        static let workspaceCanvasInset: CGFloat = 6
        /// At or above this window width a split keeps all three columns visible.
        static let splitAutoCollapseWidth: CGFloat = 1160
        static let splitHandleHitWidth: CGFloat = 8
        static let splitFractionMin: CGFloat = 0.28
        static let splitFractionMax: CGFloat = 0.72

        /// Figma `Text:align`: the sidebar count's right edge sits 18pt inside the
        /// SidebarItem's right edge, identically for every view and every state.
        static let sidebarCountTrailingInset: CGFloat = 18
    }

    // MARK: - Unified Translucent Glass Surface (Runtime module source of truth)

    /// Shared Liquid Glass & elevation parameters anchored to the task pane's top
    /// Runtime module (`ManagedJobsPanelView`), reused across all modals, popovers,
    /// floating drawers, and toast surfaces throughout Loop.
    enum Glass {
        static let cornerRadius: CGFloat = 16
        // Persistent floating chrome (RUNTIME bar & floating summary/split pills)
        static let compactShadowOpacity: Double = 0.05
        static let compactShadowRadius: CGFloat = 6
        static let compactShadowY: CGFloat = 2
        static let elevatedShadowOpacity: Double = 0.14
        static let elevatedShadowRadius: CGFloat = 14
        static let elevatedShadowY: CGFloat = 6
        // Transient popovers & settings edit modals (softer shadow + higher translucency
        // with a light-gray frosted tint in Light Mode to separate from #FCFCFC white)
        static let popoverShadowOpacity: Double = 0.07
        static let popoverShadowRadius: CGFloat = 10
        static let popoverShadowY: CGFloat = 3
        /// Inner padding reserved around borderless floating glass panels so the
        /// exterior shadow is never clipped by the panel frame.
        static let popoverShadowPadding: CGFloat = 20
        static let popoverMaterial: NSVisualEffectView.Material = .hudWindow
        static let popoverTint = dynamicAlpha(0xD6DAE2, 0.22, 0x1A1C22, 0.20)
        static let popoverBorder = dynamicAlpha(0x000000, 0.08, 0xFFFFFF, 0.11)
    }

    // MARK: - Typography

    enum Font {
        static let inspectorTitle = InterfaceFont(size: 18, weight: .semibold)
        static let rowTitle = InterfaceFont(size: 13, weight: .medium)
        static let body = InterfaceFont(size: 12)
        static let bodyEmphasis = InterfaceFont(size: 12, weight: .medium)
        static let meta = InterfaceFont(size: 11)
        static let metaEmphasis = InterfaceFont(size: 11, weight: .medium)
        static let micro = InterfaceFont(size: 10.5)
        static let microSemibold = InterfaceFont(size: 10.5, weight: .semibold)
        static let sectionLabel = InterfaceFont(size: 10.5, weight: .semibold)
        static let blockerTitle = InterfaceFont(size: 13.5, weight: .semibold)
        static let statValue = InterfaceFont(size: 12.5, weight: .medium)

        static func mono(_ size: CGFloat, weight: SwiftUI.Font.Weight = .regular) -> InterfaceFont {
            InterfaceFont(size: size, weight: weight, design: .monospaced)
        }

        static let monoID = mono(11)
        static let monoRowMeta = mono(10.5)
        static let monoMicro = mono(9, weight: .semibold)

        /// Figma: TaskRow trailing metadata ("2m ago", "Blocked 6m ago") — one step below
        /// `meta`, so the right-hand column stays quieter than the row's own subject.
        static let rowTrailingSize: CGFloat = 9
        static let rowTrailing = InterfaceFont(size: rowTrailingSize)
    }
}

// MARK: - Dynamic color helper

private func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return NSColor(srgbHex: isDark ? dark : light)
    })
}

private func dynamicAlpha(_ light: UInt32, _ lightAlpha: CGFloat, _ dark: UInt32, _ darkAlpha: CGFloat) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return NSColor(srgbHex: isDark ? dark : light).withAlphaComponent(isDark ? darkAlpha : lightAlpha)
    })
}

private extension NSColor {
    convenience init(srgbHex hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: 1)
    }
}

// MARK: - Split-pane structural focus environment

private struct WorkspacePaneDimmedKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

struct WorkspacePaneActivator: Equatable {
    let paneID: UUID
    let isFocused: Bool
    let action: () -> Void

    init(paneID: UUID = UUID(), isFocused: Bool = true, action: @escaping () -> Void = {}) {
        self.paneID = paneID
        self.isFocused = isFocused
        self.action = action
    }

    func callAsFunction() {
        action()
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.paneID == rhs.paneID && lhs.isFocused == rhs.isFocused
    }
}

private struct ActivateWorkspacePaneKey: EnvironmentKey {
    static let defaultValue = WorkspacePaneActivator()
}

extension EnvironmentValues {
    var isWorkspacePaneDimmed: Bool {
        get { self[WorkspacePaneDimmedKey.self] }
        set { self[WorkspacePaneDimmedKey.self] = newValue }
    }

    var activateWorkspacePane: WorkspacePaneActivator {
        get { self[ActivateWorkspacePaneKey.self] }
        set { self[ActivateWorkspacePaneKey.self] = newValue }
    }
}

// MARK: - Unified Liquid Glass Surface Modifier & Native Floating Popover

extension View {
    /// Applies Loop's unified translucent frosted-glass surface matching the task pane's
    /// top Runtime module (`ManagedJobsPanelView`).
    ///
    /// `.glassEffect(.regular, in: shape)` is applied directly to `self` so macOS 26 hosts
    /// the view's content inside `NSGlassEffectView` (never occluded by a sibling layer).
    /// The outer elevation shadow is rendered strictly outside `shape` in `.background` via
    /// an inverted cutout mask so child controls inside modals stay completely flat with zero
    /// shadow propagation and live backdrop blur remains untouched.
    func loopGlassSurface(
        cornerRadius: CGFloat = DS.Glass.cornerRadius,
        elevated: Bool = true
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let shadowOpacity = elevated ? DS.Glass.elevatedShadowOpacity : DS.Glass.compactShadowOpacity
        let shadowRadius = elevated ? DS.Glass.elevatedShadowRadius : DS.Glass.compactShadowRadius
        let shadowY = elevated ? DS.Glass.elevatedShadowY : DS.Glass.compactShadowY
        let shadowBleed = shadowRadius * 2 + shadowY + 8
        return self
            .clipShape(shape)
            .glassEffect(.regular, in: shape)
            .background {
                shape
                    .fill(Color.black)
                    .shadow(
                        color: Color.black.opacity(shadowOpacity),
                        radius: shadowRadius,
                        x: 0,
                        y: shadowY
                    )
                    .mask {
                        Rectangle()
                            .padding(-shadowBleed)
                            .overlay {
                                shape.blendMode(.destinationOut)
                            }
                            .compositingGroup()
                    }
                    .allowsHitTesting(false)
            }
    }

    /// Applies Loop's unified transient popover / modal frosted-glass surface:
    /// identical `NSVisualEffectView(.hudWindow)` + light-gray translucent tint + hairline
    /// border + softened exterior-only drop shadow as `NativeFloatingPopover`, so Settings
    /// edit modals and all floating popovers share the exact same background appearance.
    func loopPopoverGlassSurface(
        cornerRadius: CGFloat = DS.Glass.cornerRadius
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let shadowOpacity = DS.Glass.popoverShadowOpacity
        let shadowRadius = DS.Glass.popoverShadowRadius
        let shadowY = DS.Glass.popoverShadowY
        let shadowBleed = shadowRadius * 2 + shadowY + 8
        return self
            .background {
                ZStack {
                    PopoverVisualEffectBackdrop(material: DS.Glass.popoverMaterial, blendingMode: .withinWindow)
                    DS.Glass.popoverTint
                }
                .allowsHitTesting(false)
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(DS.Glass.popoverBorder, lineWidth: 1))
            .background {
                shape
                    .fill(Color.black)
                    .shadow(
                        color: Color.black.opacity(shadowOpacity),
                        radius: shadowRadius,
                        x: 0,
                        y: shadowY
                    )
                    .mask {
                        Rectangle()
                            .padding(-shadowBleed)
                            .overlay {
                                shape.blendMode(.destinationOut)
                            }
                            .compositingGroup()
                    }
                    .allowsHitTesting(false)
            }
    }
}

private struct PopoverVisualEffectBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        if view.material != material { view.material = material }
        if view.blendingMode != blendingMode { view.blendingMode = blendingMode }
        if view.state != .active { view.state = .active }
    }
}

/// Borderless, arrowless floating frosted-glass popover backed by an AppKit `NSPanel`
/// hosting an `NSVisualEffectView` (`.hudWindow`, `.behindWindow`) with an Auto Layout
/// pinned `NSHostingView` inside it.
///
/// Renders as a clean rounded rectangle without `NSPopover`'s triangular arrow, with
/// higher translucency, Light Mode light-gray frosted tint, and a softened exterior-only
/// shadow. Because `NSHostingView` is pinned directly inside `NSVisualEffectView`,
/// background and foreground stay locked 1-to-1 across all dynamic resizes.
struct NativeFloatingPopover<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    var preferredEdge: NSRectEdge = .maxY
    @ViewBuilder var content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.presentation = $isPresented
        coordinator.anchor = view
        coordinator.preferredEdge = preferredEdge

        if isPresented, let hostWindow = view.window {
            let wrapped = AnyView(
                content()
                    .onExitCommand { coordinator.dismiss() }
                    .background(DS.Glass.popoverTint)
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Glass.cornerRadius, style: .continuous)
                            .strokeBorder(DS.Glass.popoverBorder, lineWidth: 1)
                    )
            )
            coordinator.show(content: wrapped, relativeTo: view, in: hostWindow)
        } else {
            coordinator.closePanel(notifyBinding: false)
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.presentation = nil
        coordinator.closePanel(notifyBinding: false)
    }

    private final class FloatingGlassPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    /// Renders a soft exterior-only drop shadow around a rounded rectangle, masking out
    /// the interior via even-odd fill rule so zero shadow darkens the translucent glass.
    private final class ExteriorShadowView: NSView {
        var cornerRadius: CGFloat = DS.Glass.cornerRadius
        var shadowOpacity: CGFloat = CGFloat(DS.Glass.popoverShadowOpacity)
        var shadowBlurRadius: CGFloat = DS.Glass.popoverShadowRadius
        var shadowVerticalOffset: CGFloat = DS.Glass.popoverShadowY

        private let shadowLayer = CALayer()
        private let maskLayer = CAShapeLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = false
            shadowLayer.masksToBounds = false
            layer?.addSublayer(shadowLayer)
            maskLayer.fillRule = .evenOdd
            layer?.mask = maskLayer
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            let rect = bounds
            guard rect.width > 0, rect.height > 0 else { return }

            let insetPath = CGPath(
                roundedRect: rect,
                cornerWidth: cornerRadius,
                cornerHeight: cornerRadius,
                transform: nil
            )
            shadowLayer.frame = rect
            shadowLayer.shadowColor = NSColor.black.withAlphaComponent(shadowOpacity).cgColor
            shadowLayer.shadowOpacity = 1
            shadowLayer.shadowRadius = shadowBlurRadius
            shadowLayer.shadowOffset = CGSize(width: 0, height: -shadowVerticalOffset)
            shadowLayer.shadowPath = insetPath

            let bleed = shadowBlurRadius * 2 + shadowVerticalOffset + 12
            let outerRect = rect.insetBy(dx: -bleed, dy: -bleed)
            let cutout = CGMutablePath()
            cutout.addRect(outerRect)
            cutout.addPath(insetPath)
            maskLayer.frame = rect
            maskLayer.path = cutout
        }
    }

    private final class PopoverHostingView: NSHostingView<AnyView> {
        var onLayoutSizeChanged: (() -> Void)?

        override func layout() {
            super.layout()
            onLayoutSizeChanged?()
        }
    }

    @MainActor final class Coordinator: NSObject {
        var presentation: Binding<Bool>?
        weak var anchor: NSView?
        var preferredEdge: NSRectEdge = .maxY

        private var panel: FloatingGlassPanel?
        private weak var parentWindow: NSWindow?
        private var hostingView: PopoverHostingView?
        private var localMouseMonitor: Any?
        private var globalMouseMonitor: Any?
        private var localKeyMonitor: Any?
        private var windowCloseObserver: NSObjectProtocol?
        private var lastPanelFrame: NSRect = .zero

        func show(content: AnyView, relativeTo anchorView: NSView, in hostWindow: NSWindow) {
            if let existing = panel, let host = hostingView {
                existing.appearance = hostWindow.effectiveAppearance
                host.rootView = content
                reposition(relativeTo: anchorView, in: hostWindow)
                if !existing.isVisible {
                    attachAndOrderFront(existing, to: hostWindow)
                }
                return
            }

            let pad = DS.Glass.popoverShadowPadding
            let rootContainer = NSView(frame: .zero)
            rootContainer.wantsLayer = true
            rootContainer.layer?.backgroundColor = NSColor.clear.cgColor
            rootContainer.layer?.masksToBounds = false

            let shadowView = ExteriorShadowView(frame: .zero)
            shadowView.translatesAutoresizingMaskIntoConstraints = false
            rootContainer.addSubview(shadowView)

            let glassView = NSVisualEffectView(frame: .zero)
            glassView.translatesAutoresizingMaskIntoConstraints = false
            glassView.blendingMode = .behindWindow
            glassView.material = DS.Glass.popoverMaterial
            glassView.state = .active
            glassView.wantsLayer = true
            glassView.layer?.cornerRadius = DS.Glass.cornerRadius
            glassView.layer?.cornerCurve = .continuous
            glassView.layer?.masksToBounds = true
            rootContainer.addSubview(glassView)

            let host = PopoverHostingView(rootView: content)
            host.translatesAutoresizingMaskIntoConstraints = false
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            host.onLayoutSizeChanged = { [weak self] in
                guard let self, let anchor = self.anchor, let hostWin = anchor.window else { return }
                self.reposition(relativeTo: anchor, in: hostWin)
            }
            glassView.addSubview(host)

            NSLayoutConstraint.activate([
                shadowView.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: pad),
                shadowView.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor, constant: -pad),
                shadowView.topAnchor.constraint(equalTo: rootContainer.topAnchor, constant: pad),
                shadowView.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor, constant: -pad),

                glassView.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor, constant: pad),
                glassView.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor, constant: -pad),
                glassView.topAnchor.constraint(equalTo: rootContainer.topAnchor, constant: pad),
                glassView.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor, constant: -pad),

                host.leadingAnchor.constraint(equalTo: glassView.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: glassView.trailingAnchor),
                host.topAnchor.constraint(equalTo: glassView.topAnchor),
                host.bottomAnchor.constraint(equalTo: glassView.bottomAnchor),
            ])

            let newPanel = FloatingGlassPanel(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            newPanel.isOpaque = false
            newPanel.backgroundColor = .clear
            newPanel.hasShadow = false
            newPanel.isMovable = false
            newPanel.isReleasedWhenClosed = false
            newPanel.level = hostWindow.level
            newPanel.collectionBehavior = [.moveToActiveSpace, .transient, .ignoresCycle]
            newPanel.appearance = hostWindow.effectiveAppearance
            newPanel.contentView = rootContainer

            self.panel = newPanel
            self.hostingView = host
            self.lastPanelFrame = .zero

            reposition(relativeTo: anchorView, in: hostWindow)
            attachAndOrderFront(newPanel, to: hostWindow)
            installMonitors(for: hostWindow)
        }

        private func attachAndOrderFront(_ panel: FloatingGlassPanel, to hostWindow: NSWindow) {
            if parentWindow !== hostWindow {
                if let oldParent = parentWindow {
                    oldParent.removeChildWindow(panel)
                }
                hostWindow.addChildWindow(panel, ordered: .above)
                parentWindow = hostWindow
            }
            panel.orderFront(nil)
        }

        private func reposition(relativeTo anchorView: NSView, in hostWindow: NSWindow) {
            guard let panel, let host = hostingView else { return }
            host.layoutSubtreeIfNeeded()
            let fitting = host.fittingSize
            guard fitting.width > 1, fitting.height > 1 else { return }

            let pad = DS.Glass.popoverShadowPadding
            let gap: CGFloat = 8
            let margin: CGFloat = 8
            let cardWidth = ceil(fitting.width)
            let cardHeight = ceil(fitting.height)

            let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
            let anchorScreen = hostWindow.convertToScreen(anchorInWindow)
            let visible = (hostWindow.screen ?? NSScreen.main)?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

            // Align trailing edge with anchor when anchor sits near the right side of the
            // host window (e.g., top-right summary button); otherwise center horizontally.
            var cardX: CGFloat
            if anchorScreen.midX > hostWindow.frame.midX + 80 {
                cardX = anchorScreen.maxX - cardWidth
            } else {
                cardX = anchorScreen.midX - cardWidth / 2
            }
            let minCardX = visible.minX + margin
            let maxCardX = max(minCardX, visible.maxX - margin - cardWidth)
            cardX = min(max(cardX, minCardX), maxCardX)

            let openAboveY = anchorScreen.maxY + gap
            let openBelowY = anchorScreen.minY - gap - cardHeight
            var cardY: CGFloat
            if preferredEdge == .maxY {
                cardY = (openAboveY + cardHeight <= visible.maxY - margin) ? openAboveY : openBelowY
            } else {
                cardY = (openBelowY >= visible.minY + margin) ? openBelowY : openAboveY
            }
            let minCardY = visible.minY + margin
            let maxCardY = max(minCardY, visible.maxY - margin - cardHeight)
            cardY = min(max(cardY, minCardY), maxCardY)

            let targetFrame = NSRect(
                x: round(cardX - pad),
                y: round(cardY - pad),
                width: cardWidth + pad * 2,
                height: cardHeight + pad * 2
            )
            if abs(lastPanelFrame.origin.x - targetFrame.origin.x) > 0.5 ||
               abs(lastPanelFrame.origin.y - targetFrame.origin.y) > 0.5 ||
               abs(lastPanelFrame.width - targetFrame.width) > 0.5 ||
               abs(lastPanelFrame.height - targetFrame.height) > 0.5 {
                lastPanelFrame = targetFrame
                panel.setFrame(targetFrame, display: true)
            }
        }

        private func installMonitors(for hostWindow: NSWindow) {
            removeMonitors()

            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self, let panel = self.panel, panel.isVisible else { return event }
                if event.window === panel {
                    return event
                }
                if let anchor = self.anchor, event.window === anchor.window {
                    let pt = anchor.convert(event.locationInWindow, from: nil)
                    if anchor.bounds.contains(pt) {
                        return event
                    }
                }
                self.dismiss()
                return event
            }

            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor in
                    self?.dismiss()
                }
            }

            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let panel = self.panel, panel.isVisible else { return event }
                if event.keyCode == 53 {
                    self.dismiss()
                    return nil
                }
                return event
            }

            windowCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: hostWindow,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.dismiss()
                }
            }
        }

        private func removeMonitors() {
            if let m = localMouseMonitor { NSEvent.removeMonitor(m); localMouseMonitor = nil }
            if let m = globalMouseMonitor { NSEvent.removeMonitor(m); globalMouseMonitor = nil }
            if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
            if let obs = windowCloseObserver { NotificationCenter.default.removeObserver(obs); windowCloseObserver = nil }
        }

        func dismiss() {
            closePanel(notifyBinding: true)
        }

        func closePanel(notifyBinding: Bool) {
            removeMonitors()
            if let panel {
                if let parent = parentWindow {
                    parent.removeChildWindow(panel)
                }
                panel.orderOut(nil)
                panel.contentView = nil
            }
            parentWindow = nil
            hostingView = nil
            panel = nil
            lastPanelFrame = .zero

            if notifyBinding, let binding = presentation, binding.wrappedValue {
                Task { @MainActor in
                    binding.wrappedValue = false
                }
            }
        }
    }
}

extension View {
    /// Presents content inside a borderless, arrowless frosted-glass popover (`DS.Glass`).
    /// Note: in AppKit unflipped coordinates, `.maxY` opens above the anchor and `.minY` opens below.
    func nativeFloatingPopover<Content: View>(
        isPresented: Binding<Bool>,
        preferredEdge: NSRectEdge = .maxY,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        background {
            NativeFloatingPopover(
                isPresented: isPresented,
                preferredEdge: preferredEdge,
                content: content
            )
            .allowsHitTesting(false)
        }
    }
}

