import AppKit
import SwiftUI

/// Configures a native full-size transparent titlebar window on macOS 26/27:
/// - Does NOT attach an empty `NSToolbar` (an empty `NSToolbar` overlays an AppKit
///   toolbar view across the top of the window and swallows/covers custom SwiftUI
///   header buttons on the left side!).
/// - Vertically centers the native traffic-light buttons cleanly inside our 44pt
///   header height while preserving macOS 27's modern Liquid Glass button styling
///   (enabled by linking against SDK 26.5 + `minos 26.0`).
struct FullSizeContentConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowBackingView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? WindowBackingView)?.configure()
    }

    static func configure(_ window: NSWindow) {
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
        if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
        if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
        // Ensure no empty NSToolbar intercepts hit-testing or hides our left header buttons.
        if window.toolbar != nil { window.toolbar = nil }
        // The header starts native window dragging explicitly. Background dragging makes AppKit
        // traverse the animated SwiftUI content to rebuild drag regions every frame.
        if window.isMovableByWindowBackground { window.isMovableByWindowBackground = false }

        // macOS owns fullscreen chrome (and its reveal animation). Restore our header
        // geometry once the window returns to its regular content surface.
        guard !window.styleMask.contains(.fullScreen) else { return }
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
        guard let container = buttons.first?.superview, let parent = container.superview,
              buttons.allSatisfy({ $0.superview === container }) else { return }

        let height = DS.Metric.contentHeaderHeight
        for view in [parent, container] {
            guard let superview = view.superview else { continue }
            if abs(view.frame.height - height) > 0.01 {
                var frame = view.frame
                if !superview.isFlipped { frame.origin.y += frame.height - height }
                frame.size.height = height
                view.frame = frame
            }
        }
        let windowCenter = NSPoint(x: 0, y: window.frame.height - height / 2)
        let center = container.convert(windowCenter, from: nil).y
        for button in buttons where abs(button.frame.midY - center) > 0.01 {
            var frame = button.frame
            frame.origin.y = center - frame.height / 2
            button.frame = frame
        }
    }
}

/// Only the empty header starts a drag, without making animated content draggable.
struct WindowDragRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize {
        CGSize(width: max(0, proposal.width ?? 0), height: max(0, proposal.height ?? 0))
    }

    private final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

private final class WindowBackingView: NSView {
    private var observers: [NSObjectProtocol] = []
    private var configuring = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeObservers()
        if let window {
            for name in [NSWindow.didUpdateNotification, NSWindow.didResizeNotification,
                         NSWindow.didEndLiveResizeNotification, NSWindow.didBecomeKeyNotification,
                         NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
                         NSWindow.didChangeBackingPropertiesNotification] {
                observers.append(NotificationCenter.default.addObserver(
                    forName: name, object: window, queue: .main
                ) { [weak self] _ in self?.configure() })
            }
        }
        configure()
    }

    override func layout() {
        super.layout()
        configure()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        configure()
    }

    func configure() {
        guard !configuring, let window else { return }
        configuring = true
        defer { configuring = false }
        FullSizeContentConfigurator.configure(window)
    }

    private func removeObservers() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    deinit { removeObservers() }
}
